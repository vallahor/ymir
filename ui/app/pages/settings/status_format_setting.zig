//! The GUI's default status format and its one-line editor.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const format = @import("../../layouts/status/status_format.zig");
const zones = @import("../../layouts/status/status_zones.zig");
const StatusCustomizer = @import("../../layouts/status/StatusCustomizer.zig");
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

/// The place in `FIELDS` of a clicked field; the next frame inserts it at the caret.
insert: ?u8 = null,
/// The format field of the last frame, which takes the focus back after such a click.
field: titan.Id = .none,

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

/// Takes the zones that the user chose, as the template that draws them.
pub fn set_zones(setting: *Setting, layout: *const zones.ZoneLayout) void {
    var buffer: [zones.TEMPLATE_BYTES_MAX]u8 = undefined;
    setting.restore(layout.write(&buffer));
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
    .{ "{mode}", "permission mode" },
    .{ "{host}", "host link" },
    .{ "{plan}", "active plan" },
    .{ "{workflow}", "active workflow" },
};

/// Settings → Status bar: the note, the default format field, the fields list and the inherit
/// note (src/gui/app_statusrow.odin:527-584, texts src/i18n/i18n.odin:2264-2271).
pub fn draw(setting: *Setting, ctx: *titan.Context) titan.context.Error!void {
    try controls.note(ctx, @src(), "Zones", .{ .color = .text, .gap_bottom = 2 });
    {
        // The lines take their keys from here: the field list below counts from 0 too.
        const lines = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("sfmt_zones").flex_col().w(.grow));
        defer lines.end(ctx);
        if (try StatusCustomizer.draw_zones(ctx, .parse(setting.value()))) |layout| {
            setting.set_zones(&layout);
        }
    }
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
            const row = div().key(pair).w(.grow).gap(.md);
            var line = try tree.begin(ctx, row);
            defer line.end(ctx);
            for (FIELDS[pair * 2 ..][0..2], pair * 2..) |field, at| {
                const cell = try line.begin(ctx, div().key(at).w(.grow).gap(.sm).items_center());
                defer cell.end(ctx);
                var tag_buf: [24]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), field[0], .{
                    .key = .{ .number = at },
                    .tag = std.mem.print(&tag_buf, "sfmt_field_{d}", .{at}) catch unreachable,
                    .variant = .subtle,
                    .size = .medium,
                    .role = .small,
                })) {
                    setting.insert = @intCast(at);
                    ctx.focus = setting.field;
                    ctx.refresh(@src());
                }
                _ = try titan.label(ctx, @src(), field[1], .{
                    .key = .{ .number = at },
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
            }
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
    const field = titan.TextField.new(.none).value(&buffer)
        .tag("settings_status_format")
        .label("Default status format");
    var edited = try field.show(ctx, @src());
    setting.field = edited.id;
    if (setting.insert) |at| {
        setting.insert = null;
        if (edited.focused) {
            try edited.apply(ctx, &buffer, field.look, .{ .replace_selection = FIELDS[at][0] });
        }
    }
    if (edited.changed) {
        if (state.status_format_ok(buffer.text())) {
            setting.bytes = next;
            setting.len = buffer.len;
        }
        ctx.refresh(@src());
    } else if (ctx.focus == .none and setting.len == 0) {
        setting.* = .{};
        ctx.refresh(@src());
    }
}
