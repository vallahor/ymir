//! A keymap: a table of chords, each with an action and the places where it holds. One table
//! answers what a key does and what text a menu or a settings page shows for the action. A later
//! binding wins over an earlier one, so a table of changes can follow the defaults.

const std = @import("std");
const event = @import("ymui").event;

pub const CHORD_TEXT_BYTES_MAX = 32;

/// The command key of a chord.
pub const Command = enum(u8) {
    none,
    /// Ctrl or Super: a terminal sends Ctrl for the Command key.
    any,
    /// Super on macOS, Ctrl on the other systems.
    native,
    /// Ctrl on each system.
    ctrl,
};

pub const Chord = struct {
    code: event.KeyCode = .codepoint,
    /// The unshifted letter for `.codepoint`.
    codepoint: u21 = 0,
    command: Command = .none,
    shift: bool = false,

    pub fn matches(chord: Chord, key: event.Key, macos: bool) bool {
        if (key.code != chord.code or key.mods.shift != chord.shift or key.mods.alt) return false;
        if (chord.code == .codepoint and fold(key.codepoint) != fold(chord.codepoint)) return false;
        const ctrl = key.mods.ctrl;
        const super = key.mods.super;
        return switch (chord.command) {
            .none => !ctrl and !super,
            .any => ctrl != super,
            .native => super == macos and ctrl != macos,
            .ctrl => ctrl and !super,
        };
    }

    /// The chord in the glyphs of macOS ("⌘⇧N").
    pub fn write(chord: Chord, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (chord.command) {
            .none => {},
            .any, .native => try writer.writeAll("⌘"),
            .ctrl => try writer.writeAll("⌃"),
        }
        if (chord.shift) try writer.writeAll("⇧");
        switch (chord.code) {
            .codepoint => try writer.print("{u}", .{std.ascii.toUpper(@intCast(chord.codepoint))}),
            .tab => try writer.writeAll("⇥"),
            .enter => try writer.writeAll("↩"),
            .escape => try writer.writeAll("Esc"),
            .up => try writer.writeAll("↑"),
            .down => try writer.writeAll("↓"),
            .left => try writer.writeAll("←"),
            .right => try writer.writeAll("→"),
            .backspace => try writer.writeAll("⌫"),
            .delete => try writer.writeAll("⌦"),
            else => |code| {
                const name = @tagName(code);
                try writer.writeByte(std.ascii.toUpper(name[0]));
                try writer.writeAll(name[1..]);
            },
        }
    }
};

fn fold(codepoint: u21) u21 {
    return if (codepoint < 0x80) std.ascii.toLower(@intCast(codepoint)) else codepoint;
}

/// `Action` and `Place` are enums of the app. A place is a fact about the frame: a pane that has
/// the focus, an editor that owns the keys.
pub fn Keymap(comptime Action: type, comptime Place: type) type {
    return struct {
        pub const Places = std.EnumSet(Place);

        pub const Binding = struct {
            /// Null turns the chord off where the binding holds.
            action: ?Action,
            chord: Chord,
            /// All of these must hold.
            when: Places = .empty,
            /// None of these may hold.
            unless: Places = .empty,
            /// A held key gives its repeats too; without it they stay for other readers.
            repeats: bool = false,
        };

        /// The action of `key`; the last binding that holds answers.
        pub fn find(
            bindings: []const Binding,
            key: event.Key,
            places: Places,
            macos: bool,
        ) ?Action {
            var at = bindings.len;
            while (at > 0) {
                at -= 1;
                const binding = bindings[at];
                if (key.action == .repeat and !binding.repeats) continue;
                if (!binding.when.subsetOf(places)) continue;
                if (binding.unless.intersectWith(places).count() > 0) continue;
                if (binding.chord.matches(key, macos)) return binding.action;
            }
            return null;
        }

        /// The chord to show for `action`, or null when it has none.
        pub fn chord_of(bindings: []const Binding, action: Action) ?Chord {
            var at = bindings.len;
            while (at > 0) {
                at -= 1;
                if (bindings[at].action == action) return bindings[at].chord;
            }
            return null;
        }
    };
}

const TestMap = Keymap(enum { save, open, next }, enum { editor, modal });

test "titan keymap: places, repeats and a later binding decide the action" {
    const bindings = [_]TestMap.Binding{
        .{ .action = .save, .chord = .{ .codepoint = 's', .command = .any } },
        .{
            .action = .open,
            .chord = .{ .codepoint = 'o', .command = .native },
            .unless = .initOne(.modal),
        },
        .{ .action = .next, .chord = .{ .code = .tab, .command = .ctrl }, .repeats = true },
        .{
            .action = null,
            .chord = .{ .codepoint = 's', .command = .any },
            .when = .initOne(.editor),
        },
    };
    const save: event.Key = .{ .code = .codepoint, .codepoint = 's', .mods = .{ .ctrl = true } };
    try std.testing.expectEqual(.save, TestMap.find(&bindings, save, .empty, true).?);
    try std.testing.expectEqual(null, TestMap.find(&bindings, save, .initOne(.editor), true));
    var held = save;
    held.action = .repeat;
    try std.testing.expectEqual(null, TestMap.find(&bindings, held, .empty, true));

    const open: event.Key = .{ .code = .codepoint, .codepoint = 'o', .mods = .{ .super = true } };
    try std.testing.expectEqual(.open, TestMap.find(&bindings, open, .empty, true).?);
    try std.testing.expectEqual(null, TestMap.find(&bindings, open, .empty, false));
    try std.testing.expectEqual(null, TestMap.find(&bindings, open, .initOne(.modal), true));

    const tab: event.Key = .{ .code = .tab, .mods = .{ .ctrl = true }, .action = .repeat };
    try std.testing.expectEqual(.next, TestMap.find(&bindings, tab, .empty, true).?);
}

test "titan keymap: a chord writes its glyphs" {
    var buffer: [CHORD_TEXT_BYTES_MAX]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try (Chord{ .codepoint = 'n', .command = .any, .shift = true }).write(&writer);
    try writer.writeByte(' ');
    try (Chord{ .code = .tab, .command = .ctrl }).write(&writer);
    try writer.writeByte(' ');
    try (Chord{ .code = .f5 }).write(&writer);
    try std.testing.expectEqualStrings("⌘⇧N ⌃⇥ F5", writer.buffered());
}
