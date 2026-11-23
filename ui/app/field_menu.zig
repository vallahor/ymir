//! Edit commands for the prompt under the pointer. Keep the selection in the text input.
const std = @import("std");
const ymui = @import("ymui");
const input = ymui.text_input;

pub const Menu = struct {
    field: ymui.Id = .none,
    card: ymui.Id = .none,
    open: bool = false,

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
                        if (ctx.match(event, target) != .yes) continue;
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
        options: input.InputOptions,
    ) ymui.context.Error!input.InputResult {
        const result = try input.text_input(ctx, src, buffer, options);
        menu.field = result.id;
        if (!result.focused) menu.open = false;
        if (!menu.open) return result;
        const width = ctx.text_size(.ui, "Copy selection").width + 2 * ctx.metrics.line;
        menu.card = try ymui.layer_begin(ctx, @src(), .{
            .placement = .above,
            .card = .{
                .tag = "field_menu",
                .direction = .column,
                .width = .{ .fixed = width },
                .padding = .sm,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            },
        });
        defer ymui.layer_end(ctx);
        if (try ymui.list_item(ctx, @src(), "Copy selection", .{
            .tag = "field_copy",
            .disabled = result.anchor == result.caret,
        })) {
            const start = @min(result.anchor, result.caret);
            const end = @max(result.anchor, result.caret);
            try ctx.copy(buffer.text()[start..end]);
            ctx.focus = result.id;
            menu.open = false;
            ctx.refresh(@src());
        }
        return result;
    }
};

test {
    _ = @import("field_menu_test.zig");
}
