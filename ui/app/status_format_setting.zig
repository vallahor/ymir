//! The GUI's default status format and its one-line editor.
const std = @import("std");
const ymui = @import("ymui");
const format = @import("status_format.zig");
const state = @import("state.zig");
const Setting = @This();

const INITIAL: [format.BYTES_MAX]u8 = seed: {
    var text: [format.BYTES_MAX]u8 = @splat(0);
    @memcpy(text[0..format.DEFAULT.len], format.DEFAULT);
    break :seed text;
};

bytes: [format.BYTES_MAX]u8 = INITIAL,
len: u32 = format.DEFAULT.len,

/// Load a saved value. The editor starts with the built-in text if there is no override.
pub fn restore(setting: *Setting, text: []const u8) void {
    if (text.len == 0 or !state.status_format_ok(text)) {
        setting.* = .{};
        return;
    }
    std.debug.assert(text.len <= setting.bytes.len);
    @memcpy(setting.bytes[0..text.len], text);
    setting.len = @intCast(text.len);
}

/// The empty value selects the built-in layout, even if its template is in the editor.
pub fn value(setting: *const Setting) []const u8 {
    std.debug.assert(setting.len <= setting.bytes.len);
    const text = setting.bytes[0..setting.len];
    return if (std.mem.eql(u8, text, format.DEFAULT)) "" else text;
}

pub fn draw(setting: *Setting, ctx: *ymui.Context) ymui.context.Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .md,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    _ = try ymui.label(ctx, @src(), "Default", .{ .wrap = .none });
    var next = setting.bytes;
    var buffer: ymui.text_input.TextBuffer = .{ .bytes = &next, .len = setting.len };
    const edited = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "settings_status_format",
        .accessible_label = "Default status format",
    });
    if (edited.changed) {
        if (state.status_format_ok(buffer.text())) {
            setting.bytes = next;
            setting.len = buffer.len;
        }
        ctx.refresh(@src());
    } else if (!edited.focused and setting.len == 0) {
        setting.* = .{};
        ctx.refresh(@src());
    }
}
