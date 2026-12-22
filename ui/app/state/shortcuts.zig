//! The shortcuts of the app: one table for the keys (`App.take_keys`) and for the text that the
//! settings page shows. Keys of one pane (the arrows of the timeline) stay with that pane.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");

const keymap = titan.base.keymap;

pub const Action = enum(u8) {
    open_folder,
    settings,
    usage,
    close_tab,
    show_files,
    rebuild,
    reload,
    debug_overlay,
    layout_cache,
    chat_width,
    quick_open,
    palette,
    new_session,
    side_chat,
    reopen_side_chat,
    next_tab,
    previous_tab,
    toggle_left,
    toggle_right,
    dictate,
};

pub const Place = enum(u8) {
    /// The queue editor owns the keys: the shortcuts that act on the session are off.
    queue_editor,
    /// A terminal has the focus and reads the function keys.
    terminal,
    /// A window, not a terminal client.
    window,
};

const Map = keymap.Keymap(Action, Place);
pub const Places = Map.Places;
pub const TEXT_BYTES_MAX = keymap.CHORD_TEXT_BYTES_MAX;

const EDITOR: Places = .initOne(.queue_editor);
const WINDOW: Places = .initOne(.window);
const TERMINAL: Places = .initOne(.terminal);

const BINDINGS = [_]Map.Binding{
    .{ .action = .open_folder, .chord = command('o'), .when = WINDOW },
    .{ .action = .settings, .chord = native(','), .unless = EDITOR },
    .{ .action = .usage, .chord = command_shift('u'), .when = WINDOW, .unless = EDITOR },
    .{ .action = .close_tab, .chord = command('w'), .unless = EDITOR },
    .{ .action = .show_files, .chord = command_shift('e'), .unless = EDITOR },
    .{ .action = .rebuild, .chord = command_shift('r') },
    .{ .action = .reload, .chord = .{ .code = .f5 }, .unless = TERMINAL },
    .{ .action = .reload, .chord = command('r') },
    .{ .action = .debug_overlay, .chord = .{ .code = .f1 }, .unless = TERMINAL },
    .{ .action = .layout_cache, .chord = .{ .code = .f2 }, .unless = TERMINAL },
    .{ .action = .chat_width, .chord = command('\\') },
    .{ .action = .quick_open, .chord = native('p') },
    .{ .action = .palette, .chord = native('k') },
    .{ .action = .new_session, .chord = command_shift('n'), .unless = EDITOR },
    .{ .action = .side_chat, .chord = command('n'), .unless = EDITOR },
    .{ .action = .reopen_side_chat, .chord = command_shift('t'), .unless = EDITOR },
    .{
        .action = .next_tab,
        .chord = .{ .code = .tab, .command = .ctrl },
        .unless = EDITOR,
        .repeats = true,
    },
    .{
        .action = .previous_tab,
        .chord = .{ .code = .tab, .command = .ctrl, .shift = true },
        .unless = EDITOR,
        .repeats = true,
    },
    .{ .action = .toggle_left, .chord = command('b'), .unless = EDITOR },
    .{ .action = .toggle_right, .chord = command('d'), .unless = EDITOR },
    // A held key must not type: the repeats are taken too.
    .{ .action = .dictate, .chord = command_shift('d'), .repeats = true },
};

fn command(codepoint: u21) keymap.Chord {
    return .{ .codepoint = codepoint, .command = .any };
}

fn command_shift(codepoint: u21) keymap.Chord {
    return .{ .codepoint = codepoint, .command = .any, .shift = true };
}

fn native(codepoint: u21) keymap.Chord {
    return .{ .codepoint = codepoint, .command = .native };
}

pub fn find(key: titan.event.Key, places: Places) ?Action {
    return Map.find(&BINDINGS, key, places, builtin.os.tag == .macos);
}

/// The chord of `action` in the glyphs of macOS; empty when it has none.
pub fn text(buffer: *[TEXT_BYTES_MAX]u8, action: Action) []const u8 {
    const chord = Map.chord_of(&BINDINGS, action) orelse return "";
    var writer: std.Io.Writer = .fixed(buffer);
    chord.write(&writer) catch |err| switch (err) {
        error.WriteFailed => return "",
    };
    return writer.buffered();
}

test "app shortcuts: each action has a chord, and no two actions share one in one place" {
    for (std.enums.values(Action)) |action| {
        var buffer: [TEXT_BYTES_MAX]u8 = undefined;
        try std.testing.expect(text(&buffer, action).len > 0);
    }
    for (BINDINGS, 0..) |a, index| {
        for (BINDINGS[index + 1 ..]) |b| {
            const same = std.meta.eql(a.chord, b.chord);
            try std.testing.expect(!same or a.action == b.action);
        }
    }
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("⌘⇧N", text(&buffer, .new_session));
    try std.testing.expectEqualStrings("⌘R", text(&buffer, .reload));
}
