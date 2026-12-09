//! Settings → Keyboard: every shortcut, by group (read only).
//! reference: src/gui/app_settings_nav.odin:464 (settings_keyboard), :490 (keycap); the EN
//! strings of src/i18n/i18n.odin.
const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;

const Context = ymui.Context;
const Error = ymui.context.Error;

pub const KEY_TEXT_BYTES_MAX = 64;

pub const SendKey = enum(u8) { enter, cmd_enter };
pub const WordEditMode = ymui.text_edit.WordEditMode;

const Shortcut = struct { label: []const u8, keys: []const u8 };
const Group = struct { title: []const u8, keys: []const Shortcut };

/// The send keys of the default Send with (Enter); the client has no Send with setting yet.
const GROUPS = [_]Group{
    .{ .title = "General", .keys = &.{
        .{ .label = "Go to session", .keys = "⌘K" },
        .{ .label = "Open folder…", .keys = "⌘O" },
        .{ .label = "Settings", .keys = "⌘," },
        .{ .label = "Toggle left panel", .keys = "⌘B" },
        .{ .label = "Toggle right panel", .keys = "⌘D" },
        .{ .label = "Expand / restore the right panel", .keys = "⇧Esc" },
        .{ .label = "Cycle chat width", .keys = "⌘\\" },
        .{ .label = "Find in the chat", .keys = "⌘F" },
        .{ .label = "Reload ymir", .keys = "⌘R" },
        .{ .label = "Rebuild & reload", .keys = "⌘⇧R" },
    } },
    .{ .title = "Sessions & tabs", .keys = &.{
        .{ .label = "New session", .keys = "⌘⇧N" },
        .{ .label = "Side chat (/btw)", .keys = "⌘N" },
        .{ .label = "Reopen the last side chat", .keys = "⌘⇧T" },
        .{ .label = "Close tab", .keys = "⌘W" },
        .{ .label = "Jump to session 1–9", .keys = "⌘1 … ⌘9" },
        .{ .label = "Previous session", .keys = "⌘⇧[" },
        .{ .label = "Next session", .keys = "⌘⇧]" },
        .{ .label = "Next / previous tab", .keys = "⌃⇥  ⌃⇧⇥" },
    } },
    .{ .title = "Composer", .keys = &.{
        .{ .label = "Send (queues while working)", .keys = "↩" },
        .{ .label = "Steer while working", .keys = "⌘↩" },
        .{ .label = "New line", .keys = "⇧↩" },
        .{ .label = "Earlier prompts", .keys = "↑  ↓" },
        .{ .label = "Dictate (hold to talk)", .keys = "⌘⇧D" },
        .{ .label = "Close a menu, cancel an edit", .keys = "Esc" },
    } },
    .{ .title = "Editing", .keys = &.{
        .{ .label = "Previous / next sub-word", .keys = "⌥←  ⌥→" },
        .{ .label = "Delete sub-word", .keys = "⌥⌫  ⌥⌦" },
        .{ .label = "Line start / end", .keys = "⌘←  ⌘→" },
        .{ .label = "Delete to line start / end", .keys = "⌘⌫  ⌘⌦" },
    } },
};

pub fn draw(ctx: *Context) Error!void {
    return draw_with_options(ctx, .enter, .granular);
}

/// Draws every shortcut group, adapting Send / Steer / New line to `send_key`.
/// reference: src/gui/app_settings_nav.odin:464 (settings_keyboard).
pub fn draw_with_send(ctx: *Context, send_key: SendKey) Error!void {
    return draw_with_options(ctx, send_key, .granular);
}

/// Draws every shortcut group, adapting Send / Steer / New line to `send_key` and word/line
/// editing shortcuts to `word_edit_mode`.
pub fn draw_with_options(
    ctx: *Context,
    send_key: SendKey,
    word_edit_mode: WordEditMode,
) Error!void {
    for (GROUPS, 0..) |group, group_index| {
        const section: u32 = @intCast(group_index);
        try SectionHeader.new(group.title).key(.{ .number = section }).show(ctx, @src());
        for (group.keys, 0..) |shortcut, index| {
            const key: ymui.id.Key = .{ .number = section * 100 + @as(u32, @intCast(index)) };
            const label = if (group_index == 3 and word_edit_mode == .default) switch (index) {
                0 => "Previous / next word",
                1 => "Delete word",
                else => shortcut.label,
            } else shortcut.label;
            _ = try SettingsRow.new(label).key(key).begin(ctx, @src());
            defer SettingsRow.end(ctx);
            const raw = switch (group_index) {
                2 => switch (index) {
                    0 => if (send_key == .cmd_enter) "⌘↩" else "↩",
                    1 => if (send_key == .cmd_enter) "⌘⇧↩" else "⌘↩",
                    2 => if (send_key == .cmd_enter) "↩" else "⇧↩",
                    else => shortcut.keys,
                },
                else => shortcut.keys,
            };
            var buffer: [KEY_TEXT_BYTES_MAX]u8 = undefined;
            try keycap(ctx, key, key_text(&buffer, raw));
        }
    }
}

fn keycap(ctx: *Context, key: ymui.id.Key, keys: []const u8) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    var tree = ymui.elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, ymui.elements.div().key(key.number).tag("settings_keycap")
        .h(if (pixel) .{ .fixed = ctx.metrics.control_height(.compact) } else .fit).px(.sm)
        .justify_center().items_center().bg(.input).rounded(.chip).border(.hairline)
        .child(ymui.elements.text(keys).text_role(.mono).whitespace_nowrap()));
}

/// A shortcut as this system writes it: macOS keeps the glyphs.
pub fn key_text(buffer: *[KEY_TEXT_BYTES_MAX]u8, keys: []const u8) []const u8 {
    if (builtin.os.tag == .macos) return keys;
    return key_text_other(buffer, keys);
}

/// reference: src/platform/keys_other.odin:9 (key_text): a shortcut written the macOS way
/// ("⌘⇧N", "⌃⇥", "⌘ click", "⌘↩") as Linux and Windows write it
/// ("Ctrl+Shift+N", "Ctrl+Tab", "Ctrl+click", "Ctrl+Enter").
/// Text longer than the buffer stays as it is.
pub fn key_text_other(buffer: *[KEY_TEXT_BYTES_MAX]u8, keys: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    write_keys(&writer, keys) catch |err| switch (err) {
        error.WriteFailed => return keys,
    };
    return writer.buffered();
}

fn write_keys(writer: *std.Io.Writer, keys: []const u8) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < keys.len) {
        const length = std.unicode.utf8ByteSequenceLength(keys[at]) catch 1;
        const end = @min(at + length, keys.len);
        const code: u21 = std.unicode.utf8Decode(keys[at..end]) catch keys[at];
        const modifier = switch (code) {
            '⌘', '⇧', '⌥', '⌃' => true,
            else => false,
        };
        try writer.writeAll(switch (code) {
            '⌘', '⌃' => "Ctrl+",
            '⇧' => "Shift+",
            '⌥' => "Alt+",
            '↩' => "Enter",
            '⇥' => "Tab",
            else => keys[at..end],
        });
        // "⌘ click": the modifier's own space goes ("Ctrl+click").
        at = if (modifier and end < keys.len and keys[end] == ' ') end + 1 else end;
    }
}

// reference: src/gui/app_settings_nav.odin:464
test "settings keyboard: cmd_enter mode flips send, steer, and newline keycaps" {
    const gpa = std.testing.allocator;
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1200 }, 1));
    defer t.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const Harness = struct {
        send: SendKey,
        pub fn run(h: *@This(), c: *Context) Error!void {
            _ = try ymui.column_begin(c, @src(), .{ .width = .grow, .height = .grow });
            defer ymui.column_end(c);
            try draw_with_send(c, h.send);
        }
    };
    var h: Harness = .{ .send = .cmd_enter };
    _ = try t.settle(ctx, &h);
    const rec = t.recorded();
    try std.testing.expect(std.mem.find(u8, rec, "⌘⇧↩") != null);
    try std.testing.expect(std.mem.find(u8, rec, "Send (queues while working)") != null);
}

test "settings keyboard: word edit mode adapts Editing labels and keycaps" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const Harness = struct {
        mode: WordEditMode,
        pub fn run(h: *@This(), c: *Context) Error!void {
            var tree = ymui.elements.open(c);
            const box = try tree.begin_free(c, ymui.elements.div().flex_col().size_full());
            defer box.end(c);
            try draw_with_options(c, .enter, h.mode);
        }
    };
    {
        var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1600 }, 1));
        defer t.deinit();
        var h: Harness = .{ .mode = .granular };
        _ = try t.settle(ctx, &h);
        const rec = t.recorded();
        var buf: [KEY_TEXT_BYTES_MAX]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, rec, "Previous / next sub-word") != null);
        try std.testing.expect(std.mem.find(u8, rec, "Delete sub-word") != null);
        try std.testing.expect(std.mem.find(u8, rec, key_text(&buf, "⌥←  ⌥→")) != null);
        try std.testing.expect(std.mem.find(u8, rec, key_text(&buf, "⌘←  ⌘→")) != null);
    }
    {
        var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1600 }, 1));
        defer t.deinit();
        var h: Harness = .{ .mode = .default };
        _ = try t.settle(ctx, &h);
        const rec = t.recorded();
        var buf: [KEY_TEXT_BYTES_MAX]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, rec, "Previous / next word") != null);
        try std.testing.expect(std.mem.find(u8, rec, "Delete word") != null);
        try std.testing.expect(std.mem.find(u8, rec, key_text(&buf, "⌥←  ⌥→")) != null);
        try std.testing.expect(std.mem.find(u8, rec, key_text(&buf, "⌘←  ⌘→")) != null);
    }
}
