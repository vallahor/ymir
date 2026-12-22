//! Settings → Keyboard: every shortcut, by group (read only).
//! reference: src/gui/app_settings_nav.odin:464 (settings_keyboard), :490 (keycap); the EN
//! strings of src/i18n/i18n.odin.
const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const shortcuts = @import("../../state/shortcuts.zig");
const controls = @import("settings_controls.zig");
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;

const Context = titan.Context;
const Error = titan.context.Error;

pub const KEY_TEXT_BYTES_MAX = 64;

pub const SendKey = enum(u8) { enter, cmd_enter };
pub const WordEditMode = titan.text_edit.WordEditMode;

/// The text comes from the shortcut table, or from `keys` for the keys of one pane.
const Shortcut = struct {
    label: []const u8,
    keys: []const u8 = "",
    action: ?shortcuts.Action = null,
};
const Group = struct { title: []const u8, keys: []const Shortcut };

/// The send keys of the default Send with (Enter); the client has no Send with setting yet.
const GROUPS = [_]Group{
    .{ .title = "General", .keys = &.{
        .{ .label = "Commands", .action = .palette },
        .{ .label = "Go to session or file", .action = .quick_open },
        .{ .label = "Open folder…", .action = .open_folder },
        .{ .label = "Settings", .action = .settings },
        .{ .label = "Usage", .action = .usage },
        .{ .label = "Files", .action = .show_files },
        .{ .label = "Toggle left panel", .action = .toggle_left },
        .{ .label = "Toggle right panel", .action = .toggle_right },
        .{ .label = "Expand / restore the right panel", .keys = "⇧Esc" },
        .{ .label = "Cycle chat width", .action = .chat_width },
        .{ .label = "Find in the chat", .keys = "⌘F" },
        .{ .label = "Reload ymir", .action = .reload },
        .{ .label = "Rebuild & reload", .action = .rebuild },
    } },
    .{ .title = "Sessions & tabs", .keys = &.{
        .{ .label = "New session", .action = .new_session },
        .{ .label = "Side chat (/btw)", .action = .side_chat },
        .{ .label = "Reopen the last side chat", .action = .reopen_side_chat },
        .{ .label = "Close tab", .action = .close_tab },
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
        .{ .label = "Dictate (hold to talk)", .action = .dictate },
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
            const key: titan.id.Key = .{ .number = section * 100 + @as(u32, @intCast(index)) };
            const label = if (group_index == 3 and word_edit_mode == .default) switch (index) {
                0 => "Previous / next word",
                1 => "Delete word",
                else => shortcut.label,
            } else shortcut.label;
            _ = try SettingsRow.new(label).key(key).begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var chord_buffer: [shortcuts.TEXT_BYTES_MAX]u8 = undefined;
            const raw = if (shortcut.action) |action|
                shortcuts.text(&chord_buffer, action)
            else switch (group_index) {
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

fn keycap(ctx: *Context, key: titan.id.Key, keys: []const u8) Error!void {
    var tree = titan.elements.open(ctx);
    defer tree.close();
    try tree.lower(
        ctx,
        titan.components.KeyHint.new(keys).key(key.number).tag("settings_keycap"),
    );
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
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1200 }, 1));
    defer t.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const Harness = struct {
        send: SendKey,
        pub fn run(h: *@This(), c: *Context) Error!void {
            _ = try titan.column_begin(c, @src(), .{ .width = .grow, .height = .grow });
            defer titan.column_end(c);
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
            var tree = titan.elements.open(c);
            const box = try tree.begin_free(c, titan.elements.div().flex_col().size_full());
            defer box.end(c);
            try draw_with_options(c, .enter, h.mode);
        }
    };
    {
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1600 }, 1));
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
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1600 }, 1));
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
