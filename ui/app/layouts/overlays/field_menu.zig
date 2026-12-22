//! Edit commands for the prompt under the pointer. Keep the selection in the text input.
const std = @import("std");
const titan = @import("titan");
const TextField = titan.TextField;
const EditMenu = titan.components.EditMenu;

/// The menu's rows in drawn order; a row's index in a menu is its backing value, because the
/// rows only the prompt has come last.
pub const Row = enum(u8) {
    cut,
    copy,
    paste,
    select_all,
    attach,
    mention,
    dictate,
    clear,

    fn label(row: Row) []const u8 {
        return switch (row) {
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .select_all => "Select All",
            .attach => "Attach files…",
            .mention => "Insert file",
            .dictate => "Dictate",
            .clear => "Clear prompt",
        };
    }

    /// The rows only the prompt has; another field's menu has the edit rows alone.
    fn prompt_only(row: Row) bool {
        return switch (row) {
            .cut, .copy, .paste, .select_all => false,
            .attach, .mention, .dictate, .clear => true,
        };
    }

    fn tag(row: Row) []const u8 {
        return switch (row) {
            inline else => |value| "field_" ++ @tagName(value),
        };
    }

    comptime {
        for (std.enums.values(Row)[0..EDIT_ROWS]) |row| std.debug.assert(!row.prompt_only());
        for (std.enums.values(Row)[EDIT_ROWS..]) |row| std.debug.assert(row.prompt_only());
    }
};

/// Cut, Copy, Paste and Select All: the rows of every edit menu.
const EDIT_ROWS = 4;
const ROW_COUNT = std.enums.values(Row).len;

/// The rows of a menu; the prompt's rows only when `prompt`.
pub fn menu_rows(
    prompt: bool,
    enabled: std.enums.EnumSet(Row),
    out: *[ROW_COUNT]EditMenu.Row,
) []const EditMenu.Row {
    const count: usize = if (prompt) ROW_COUNT else EDIT_ROWS;
    for (std.enums.values(Row)[0..count], out[0..count]) |row, *slot| slot.* = .{
        .label = row.label(),
        .tag = row.tag(),
        .enabled = enabled.contains(row),
    };
    return out[0..count];
}

/// Draws the open menu; returns the picked row.
pub fn draw_menu(
    menu: *EditMenu,
    ctx: *titan.Context,
    tag: []const u8,
    prompt: bool,
    enabled: std.enums.EnumSet(Row),
) titan.context.Error!?Row {
    var rows: [ROW_COUNT]EditMenu.Row = undefined;
    const index = try menu.draw(ctx, @src(), tag, menu_rows(prompt, enabled, &rows)) orelse
        return null;
    return @fromBackingInt(@as(u8, @intCast(index)));
}

pub const Menu = struct {
    field: titan.Id = .none,
    edit: EditMenu = .{},
    /// The prompt's menu; false: a plain field's (Cut, Copy, Paste, Select All).
    prompt: bool = true,

    /// Run before pane shortcuts so dismissal cannot send a command to the page underneath.
    pub fn take_input(menu: *Menu, ctx: *titan.Context, available: bool) bool {
        if (!available) {
            menu.edit.close();
            return false;
        }
        if (menu.edit.open) return menu.edit.take_input(ctx);
        if (menu.field == .none) return false;
        const target = ctx.target_of(menu.field) orelse return false;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .mouse) continue;
            const mouse = event.data.mouse;
            if (mouse.action != .press or mouse.button != .right) continue;
            if (ctx.match(event, target, @src()) != .yes) continue;
            ctx.focus = menu.field;
            menu.edit.open_at(mouse.position);
            ctx.handle(event, @src());
            ctx.refresh(@src());
            // The rest of the frame belongs to the open menu.
            return menu.edit.take_input(ctx);
        }
        return false;
    }

    pub const Action = enum(u8) { none, attach, dictate };

    pub const Options = struct {
        can_find_files: bool = false,
        can_attach: bool = false,
        can_dictate: bool = false,
    };

    pub const EditorResult = struct {
        field: TextField.Result,
        action: Action = .none,
    };

    pub fn draw(
        menu: *Menu,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        field: TextField,
        can_find_files: bool,
    ) titan.context.Error!TextField.Result {
        const buffer = field.target orelse unreachable; // `value` sets the target.
        const result = try field.show(ctx, src);
        const out = try menu.finish(ctx, buffer, field.look, result, .{
            .can_find_files = can_find_files,
        });
        return out.field;
    }

    pub fn draw_editor(
        menu: *Menu,
        ctx: *titan.Context,
        src: std.lang.SourceLocation,
        editor: titan.Editor,
        options: Options,
    ) titan.context.Error!EditorResult {
        const buffer = editor.target orelse unreachable; // `value` sets the target.
        const result = try editor.show(ctx, src);
        return menu.finish(ctx, buffer, editor.look, result, options);
    }

    fn finish(
        menu: *Menu,
        ctx: *titan.Context,
        buffer: *TextField.TextBuffer,
        look: TextField.FieldOptions,
        initial: TextField.Result,
        options: Options,
    ) titan.context.Error!EditorResult {
        var result = initial;
        var action: Action = .none;
        menu.field = result.id;
        if (!result.focused) menu.edit.close();
        if (!menu.edit.open) return .{ .field = result };
        const start = @min(result.anchor, result.caret);
        const end = @max(result.anchor, result.caret);
        const enabled: std.enums.EnumSet(Row) = .init(.{
            .cut = start != end,
            .copy = start != end,
            .paste = ctx.clipboard.available(),
            .select_all = buffer.len > 0,
            .attach = options.can_attach,
            .clear = buffer.len > 0,
            .mention = options.can_find_files,
            .dictate = options.can_dictate,
        });
        if (try draw_menu(&menu.edit, ctx, "field_menu", menu.prompt, enabled)) |row| {
            switch (row) {
                .cut, .copy => {
                    try ctx.copy(buffer.text()[start..end]);
                    if (row == .cut) try result.apply(ctx, buffer, look, .{
                        .replace_selection = "",
                    });
                },
                .paste => try paste(ctx, buffer, look, &result),
                .select_all => try result.apply(ctx, buffer, look, .select_all),
                .clear => try result.apply(ctx, buffer, look, .clear),
                .mention => try result.apply(ctx, buffer, look, .{
                    .replace_selection = mention_prefix(buffer.text(), start),
                }),
                .attach => action = .attach,
                .dictate => action = .dictate,
            }
            ctx.focus = result.id;
        }
        return .{ .field = result, .action = action };
    }
};

fn mention_prefix(text: []const u8, at: u32) []const u8 {
    if (at == 0) return "@";
    const edit = titan.text_edit;
    const before = edit.code_point_at(text, edit.previous_boundary(text, at));
    return if (edit.is_space(before)) "@" else " @";
}

fn paste(
    ctx: *titan.Context,
    buffer: *TextField.TextBuffer,
    look: TextField.FieldOptions,
    result: *TextField.Result,
) titan.context.Error!void {
    var scratch: [@import("../../pages/chat/composer/composer.zig").TEXT_BYTES_MAX]u8 = undefined;
    const raw = ctx.clipboard.read(&scratch) orelse return;
    if (raw.len == 0) return;
    const chip = if (look.paste_hook) |hook| hook.function(hook.context, raw) else null;
    try result.apply(ctx, buffer, look, .{ .replace_selection = chip orelse raw });
}

test {
    _ = @import("field_menu_test.zig");
}
