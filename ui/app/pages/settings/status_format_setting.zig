//! The GUI's default status format and its one-line editor.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const format = @import("../../layouts/status/status_format.zig");
const state = @import("../../state/state.zig");
const controls = @import("settings_controls.zig");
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

/// The fields a format can name, with what each shows (src/i18n/i18n.odin:2275, sfmt_help).
const FIELDS = [_][2][]const u8{
    .{ "{ctx}", "context meter" },
    .{ "{ctx%}", "context used, as text" },
    .{ "{cost}", "session cost (tokens on hover)" },
    .{ "{tokens}", "↑ input ↓ output tokens" },
    .{ "{cache}", "cache read / write tokens" },
    .{ "{usage}", "subscription usage meters" },
    .{ "{usage:5h}", "one usage window by its label" },
    .{ "{model}", "current model" },
    .{ "{thinking}", "thinking level" },
    .{ "{branch}", "git branch and changes" },
    .{ "{skills}", "the Skills button" },
    .{ "{status}", "extension status items" },
    .{ "{status:key}", "one extension status item" },
    .{ "{notice}", "extension notices" },
    .{ "{error}", "build notes (else a banner; errors are toasts)" },
    .{ "{fill}", "flexible space" },
    .{ "{fill:2}", "flexible space, twice the share" },
    .{ "{more}", "the … button: Skills, plugins" },
};

/// Settings → Status bar: the note, the default format field, the fields list and the inherit
/// note (src/gui/app_statusrow.odin:527-584, texts src/i18n/i18n.odin:2264-2271).
pub fn draw(setting: *Setting, ctx: *titan.Context) titan.context.Error!void {
    try controls.note(
        ctx,
        @src(),
        "What the line above the composer shows. {field} shows a piece (click one below to " ++
            "insert it at the caret); {fill} takes the free width, so what follows goes right " ++
            "(several fills share it, {fill:2} takes twice as much; | is short for {fill}). " ++
            "A field with nothing to show disappears with one · next to it. \\| and \\{ write " ++
            "the characters themselves. Other text is shown as typed.",
        .{ .tag = "sfmt_note", .gap_bottom = 10 },
    );
    try setting.draw_field(ctx);
    try controls.note(ctx, @src(), "Fields", .{ .color = .text, .gap_bottom = 2 });
    {
        var tree = elements.open(ctx);
        defer tree.close();
        for (0..FIELDS.len / 2) |pair| {
            var row = div().key(pair).w(.grow).gap(.md);
            for (FIELDS[pair * 2 ..][0..2], 0..) |field, side| {
                row = row.child(div().key(pair * 2 + side).w(.grow).gap(.sm)
                    .child(elements.text(field[0]).text_role(.small).whitespace_nowrap())
                    .child(elements.text(field[1]).text_role(.small).text_color(.muted)
                    .whitespace_nowrap()));
            }
            try tree.lower(ctx, row);
        }
    }
    try controls.note(
        ctx,
        @src(),
        "Empty = inherit: a project's format wins over a model's, which wins over the default.",
        .{ .gap_bottom = 2 },
    );
}

fn draw_field(setting: *Setting, ctx: *titan.Context) titan.context.Error!void {
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow).gap(.md)
        .items_center().child(elements.text("Default").whitespace_nowrap()));
    defer row.end(ctx);
    var next = setting.bytes;
    var buffer: titan.TextField.TextBuffer = .{ .bytes = &next, .len = setting.len };
    const edited = try titan.TextField.new(.none).value(&buffer)
        .tag("settings_status_format")
        .label("Default status format")
        .show(ctx, @src());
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
