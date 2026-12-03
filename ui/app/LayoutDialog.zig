//! Modal dialog for saving the current dock tree under a user-chosen name.
//! Uses the existing modal tokens from `QuitDialog.zig` (`ymui.Dialog`, `.compact_height`
//! padding, `metrics.line / 20` width scaling, `.strong` title, `.warning` inline validation,
//! and `ymui.text_input.text_input` from `palette.zig`).

const std = @import("std");
const ymui = @import("ymui");
const dock = @import("dock.zig");
const state = @import("state.zig");

const Context = ymui.Context;

const DIALOG_W: f32 = 400;

pub const LayoutDialog = @This();

pub const ErrorKind = enum(u8) {
    none,
    empty,
    duplicate,
    full,

    pub fn text(kind: ErrorKind) []const u8 {
        return switch (kind) {
            .none => "",
            .empty => "Enter a layout name",
            .duplicate => "A layout with that name already exists",
            .full => "All layout slots are full",
        };
    }
};

open: bool = false,
focus_input: bool = false,
name_bytes: [dock.LAYOUT_NAME_BYTES_MAX]u8 = @splat(0),
name_len: u8 = 0,
error_kind: ErrorKind = .none,
saved_bytes: [dock.LAYOUT_NAME_BYTES_MAX]u8 = @splat(0),
saved_len: u8 = 0,
has_saved: bool = false,

pub fn begin(dialog: *LayoutDialog) void {
    dialog.open = true;
    dialog.focus_input = true;
    dialog.name_len = 0;
    dialog.error_kind = .none;
    dialog.saved_len = 0;
    dialog.has_saved = false;
}

pub fn close(dialog: *LayoutDialog, ctx: *Context) void {
    dialog.open = false;
    dialog.focus_input = false;
    dialog.error_kind = .none;
    ctx.refresh(@src());
}

pub fn take_saved(dialog: *LayoutDialog) ?[]const u8 {
    if (!dialog.has_saved) return null;
    dialog.has_saved = false;
    return dialog.saved_bytes[0..dialog.saved_len];
}

pub fn draw(
    dialog: *LayoutDialog,
    ctx: *Context,
    docks: *const state.Docks,
) ymui.context.Error!void {
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(
        if (pixel) DIALOG_W * metrics.line / 20 else DIALOG_W / 10,
        width_max,
    ));
    const inner: ymui.element.Sizing = .{
        .fixed = @max(1, width - 2 * metrics.gap(.compact_height)),
    };
    const modal = ymui.Dialog.new()
        .tag("layout_save_dialog")
        .close_on_outside_press(false)
        .width(width)
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &dialog.open);
    if (result.card == null) return;
    defer modal.end(ctx);

    {
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = inner,
            .align_y = .center,
            .gap = .md,
        });
        defer ymui.row_end(ctx);
        _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        _ = try ymui.label(ctx, @src(), "Save layout", .{
            .role = .bold,
            .color = .strong,
            .tag = "layout_save_title",
        });
        ymui.column_end(ctx);
        if (try ymui.IconButton.button(ctx, @src(), .close, .{
            .size = .medium,
            .tag = "layout_save_close",
            .tooltip_text = "Close (Esc)",
            .accessible_label = "Close",
        })) return dialog.close(ctx);
    }

    var text_buffer: ymui.text_input.TextBuffer = .{
        .bytes = &dialog.name_bytes,
        .len = dialog.name_len,
        .caret_to = if (dialog.focus_input) dialog.name_len else null,
    };
    var submitted = false;
    {
        _ = try ymui.column_begin(ctx, @src(), .{
            .width = inner,
            .gap = .sm,
            .padding_top = .toolbar_pad,
        });
        defer ymui.column_end(ctx);
        const input = try ymui.text_input.text_input(ctx, @src(), &text_buffer, .{
            .tag = "layout_name_input",
            .accessible_label = "Layout name",
            .placeholder = "Layout name",
            .placeholder_focused = true,
            .focus = if (dialog.focus_input) true else null,
            .enter = .submit,
        });
        dialog.focus_input = false;
        dialog.name_len = @intCast(text_buffer.len);
        if (input.changed) dialog.error_kind = .none;
        if (input.submitted) submitted = true;
        if (dialog.error_kind != .none) {
            _ = try ymui.label(ctx, @src(), dialog.error_kind.text(), .{
                .role = .small,
                .color = .warning,
                .tag = "layout_name_error",
            });
        }
    }

    {
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = inner,
            .align_y = .center,
            .gap = .sm,
            .padding_top = .md,
        });
        defer ymui.row_end(ctx);
        try ymui.spacer(ctx, @src(), .none);
        if (try ymui.Button.wide(ctx, @src(), "Cancel", .{
            .tag = "layout_save_cancel",
            .variant = .subtle,
        })) return dialog.close(ctx);
        if (try ymui.Button.wide(ctx, @src(), "Save", .{
            .tag = "layout_save_submit",
            .variant = .secondary,
        })) submitted = true;
    }

    if (submitted) dialog.try_save(ctx, docks);
}

fn try_save(dialog: *LayoutDialog, ctx: *Context, docks: *const state.Docks) void {
    const trimmed = std.mem.trim(u8, dialog.name_bytes[0..dialog.name_len], " \t\r\n");
    if (trimmed.len == 0) {
        dialog.error_kind = .empty;
        ctx.refresh(@src());
        return;
    }
    var has_free = false;
    for (docks.saved, 0..) |saved, slot| {
        if (saved == null) {
            has_free = true;
        } else if (std.mem.eql(u8, docks.name_of(slot), trimmed)) {
            dialog.error_kind = .duplicate;
            ctx.refresh(@src());
            return;
        }
    }
    if (!has_free) {
        dialog.error_kind = .full;
        ctx.refresh(@src());
        return;
    }
    @memcpy(dialog.saved_bytes[0..trimmed.len], trimmed);
    dialog.saved_len = @intCast(trimmed.len);
    dialog.has_saved = true;
    dialog.open = false;
    dialog.error_kind = .none;
    ctx.refresh(@src());
}
