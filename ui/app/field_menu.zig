//! Edit commands for the prompt under the pointer. Keep the selection in the text input.
const std = @import("std");
const ymui = @import("ymui");
const input = ymui.text_input;

const Row = enum(u8) {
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
};

pub const Menu = struct {
    field: ymui.Id = .none,
    card: ymui.Id = .none,
    open: bool = false,
    /// The prompt's menu; false: a plain field's (Cut, Copy, Paste, Select All).
    prompt: bool = true,

    /// Run before pane shortcuts so dismissal cannot send a command to the page underneath.
    pub fn take_input(menu: *Menu, ctx: *ymui.Context, available: bool) bool {
        if (!available) {
            menu.open = false;
            return false;
        }
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .mouse => |mouse| {
                    if (mouse.action != .press) continue;
                    if (menu.open) {
                        if (ctx.box_of(menu.card)) |box| {
                            if (box.contains(mouse.position)) continue;
                        }
                        menu.open = false;
                        ctx.drop_presses(@src());
                    } else {
                        if (mouse.button != .right or menu.field == .none) continue;
                        const target = ctx.target_of(menu.field) orelse continue;
                        if (ctx.match(event, target, @src()) != .yes) continue;
                        ctx.focus = menu.field;
                        menu.open = true;
                        ctx.handle(event, @src());
                    }
                    ctx.refresh(@src());
                },
                .key, .paste, .compose => {
                    if (!menu.open) continue;
                    if (event.data == .key and event.data.key.code == .escape) {
                        menu.open = false;
                        ctx.refresh(@src());
                    }
                    ctx.handle(event, @src());
                },
                .focus_lost => menu.open = false,
                else => {},
            }
        }
        return menu.open;
    }

    pub fn draw(
        menu: *Menu,
        ctx: *ymui.Context,
        src: std.lang.SourceLocation,
        buffer: *input.TextBuffer,
        can_find_files: bool,
        options: input.InputOptions,
    ) ymui.context.Error!input.InputResult {
        var result = try input.text_input(ctx, src, buffer, options);
        menu.field = result.id;
        if (!result.focused) menu.open = false;
        if (!menu.open) return result;
        var widest: f32 = 0;
        for (std.enums.values(Row)) |row| {
            if (!menu.prompt and row.prompt_only()) continue;
            widest = @max(widest, ctx.text_size(.ui, row.label()).width);
        }
        const width = widest + 2 * ctx.metrics.line;
        menu.card = try ymui.Overlay.new()
            .placement(.above)
            .card(.{
                .tag = "field_menu",
                .direction = .column,
                .width = .{ .fixed = width },
                .padding = .sm,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            })
            .begin(ctx, @src());
        defer ymui.Overlay.end(ctx);
        const start = @min(result.anchor, result.caret);
        const end = @max(result.anchor, result.caret);
        var picked: ?Row = null;
        inline for (comptime std.enums.values(Row)) |row| {
            const shown = menu.prompt or !row.prompt_only();
            const enabled = switch (row) {
                .cut, .copy => start != end,
                .paste => ctx.clipboard.available(),
                .select_all, .clear => buffer.len > 0,
                .mention => can_find_files,
                .attach, .dictate => false,
            };
            if (shown and try ymui.list_item(ctx, @src(), row.label(), .{
                .key = .{ .number = @backingInt(row) },
                .tag = "field_" ++ @tagName(row),
                .disabled = !enabled,
            })) picked = row;
        }
        if (picked) |row| {
            switch (row) {
                .cut, .copy => {
                    try ctx.copy(buffer.text()[start..end]);
                    if (row == .cut) try result.apply(ctx, buffer, options, .{
                        .replace_selection = "",
                    });
                },
                .paste => try paste(ctx, buffer, options, &result),
                .select_all => try result.apply(ctx, buffer, options, .select_all),
                .clear => try result.apply(ctx, buffer, options, .clear),
                .mention => try result.apply(ctx, buffer, options, .{
                    .replace_selection = mention_prefix(buffer.text(), start),
                }),
                .attach, .dictate => unreachable, // Disabled until a service can do the work.
            }
            ctx.focus = result.id;
            menu.open = false;
            ctx.refresh(@src());
        }
        return result;
    }
};

fn mention_prefix(text: []const u8, at: u32) []const u8 {
    if (at == 0) return "@";
    const edit = ymui.text_edit;
    const before = edit.code_point_at(text, edit.previous_boundary(text, at));
    return if (edit.is_space(before)) "@" else " @";
}

fn paste(
    ctx: *ymui.Context,
    buffer: *input.TextBuffer,
    options: input.InputOptions,
    result: *input.InputResult,
) ymui.context.Error!void {
    var scratch: [@import("composer.zig").TEXT_BYTES_MAX]u8 = undefined;
    const raw = ctx.clipboard.read(&scratch) orelse return;
    if (raw.len == 0) return;
    const chip = if (options.paste_hook) |hook| hook.function(hook.context, raw) else null;
    try result.apply(ctx, buffer, options, .{ .replace_selection = chip orelse raw });
}

test {
    _ = @import("field_menu_test.zig");
}
