//! The event list: the one input contract from a renderer to the ui layer. A renderer appends
//! the events of a frame in time order; elements read the list and mark what they take with
//! `handled`, and the app's key map reads what is left. Text (key text, paste) lives in one
//! byte array of the list, so an event is a fixed-size value with no pointer.

const std = @import("std");
const assert = std.debug.assert;

/// The modifier keys held with a key or a pointer event.
pub const Modifiers = bitpack struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _padding: u4 = 0,

    pub const none: Modifiers = .{};

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }

    pub fn is_none(mods: Modifiers) bool {
        return mods.eql(.none);
    }

    /// The modifier of the edit shortcuts (copy, cut, select all) alone: Ctrl, or Super (the
    /// Command key of macOS, which a window gets; a terminal sends Ctrl).
    pub fn is_command(mods: Modifiers) bool {
        return mods.eql(.{ .ctrl = true }) or mods.eql(.{ .super = true });
    }
};

/// What a key is. `codepoint` keys carry their codepoint in `Key.codepoint`.
pub const KeyCode = enum(u8) {
    codepoint,
    enter,
    tab,
    backspace,
    escape,
    insert,
    delete,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const KeyAction = enum(u8) { press, repeat };

/// A part of the list's text bytes.
pub const Span = struct {
    start: u32,
    len: u32,

    pub const empty: Span = .{ .start = 0, .len = 0 };
};

pub const Key = struct {
    code: KeyCode,
    /// The key's codepoint when `code` is `.codepoint`, else 0. A letter is the unshifted one:
    /// Shift+A is 'a' with `mods.shift`, and its text is "A".
    codepoint: u21 = 0,
    mods: Modifiers = .none,
    action: KeyAction = .press,
    /// The UTF-8 that the key types; empty for a key that types nothing (Ctrl+A, an arrow).
    text: Span = .empty,
};

pub const MouseButton = enum(u8) { left, middle, right, back, forward };

pub const ButtonAction = enum(u8) { press, release };

/// A position in the renderer's unit: cells in the TUI (0-based), logical pixels in the GUI.
pub const Point = struct { x: f32, y: f32 };

pub const Mouse = struct {
    button: MouseButton,
    action: ButtonAction,
    position: Point,
    mods: Modifiers = .none,
    /// 1, 2 or 3: the presses of the same button at the same place, each within the click
    /// interval of the one before. A release has the count of its press.
    clicks: u8 = 1,
};

pub const Motion = struct {
    position: Point,
    mods: Modifiers = .none,
    /// The button held down during the motion (a drag), or null.
    button: ?MouseButton = null,
};

pub const Wheel = struct {
    position: Point,
    mods: Modifiers = .none,
    /// In lines: y > 0 scrolls down, x > 0 scrolls right.
    delta: Point,
};

/// A trackpad pinch/magnify gesture update at the pointer position.
/// `scale` is a multiplicative factor relative to the previous update (> 1 zooms in, < 1 out).
pub const Pinch = struct {
    position: Point,
    mods: Modifiers = .none,
    scale: f32,
};
pub const Paste = struct {
    text: Span,
    /// The paste was longer than the renderer's limit; `text` is its start.
    truncated: bool = false,
};

/// The text an input method composes and has not committed yet (the marked text of an IME).
/// Each one takes the place of the one before; an empty text ends the composition. The
/// committed text comes after it as a key with its text.
pub const Compose = struct {
    text: Span,
    /// The IME's cursor in `text`, in bytes.
    cursor: u32 = 0,
};

/// A file dropped or picked, or bytes from an image on the clipboard.
pub const Drop = struct {
    path: Span,
    position: Point,
    source: Source = .pointer,

    pub const Source = enum(u8) { pointer, file_picker, clipboard_image, clipboard_file };
};

/// A size in the renderer's unit.
pub const Size = struct { width: f32, height: f32 };

pub const Data = union(enum) {
    key: Key,
    mouse: Mouse,
    motion: Motion,
    wheel: Wheel,
    pinch: Pinch,
    paste: Paste,
    compose: Compose,
    drop: Drop,
    resize: Size,
    focus_gained,
    focus_lost,
    /// A handle other than the input device is ready: its index in the renderer's wait call
    /// (the server socket, a timer, another thread).
    wake: u32,
};

pub const Event = struct {
    data: Data,
    handled: bool = false,
};

comptime {
    assert(@sizeOf(Key) <= 20);
    assert(@sizeOf(Event) <= 28);
}

pub const Error = error{ OutOfMemory, EventListFull, EventTextFull };

/// The events of one frame, in time order, and their text bytes.
pub const EventList = struct {
    events: std.ArrayList(Event) = .empty,
    bytes: std.ArrayList(u8) = .empty,

    /// More events than this in one frame are an error: no input device sends them that fast.
    pub const events_max = 4096;
    /// The text of one frame: a paste fits (the TUI keeps 8 MiB of a paste).
    pub const bytes_max = 16 << 20;

    pub const empty: EventList = .{};

    pub fn deinit(list: *EventList, gpa: std.mem.Allocator) void {
        list.events.deinit(gpa);
        list.bytes.deinit(gpa);
        list.* = undefined;
    }

    /// Empty the list for the next frame and keep its memory.
    pub fn clear(list: *EventList) void {
        list.events.clearRetainingCapacity();
        list.bytes.clearRetainingCapacity();
    }

    pub fn append(list: *EventList, gpa: std.mem.Allocator, data: Data) Error!void {
        if (list.events.items.len >= events_max) return error.EventListFull;
        try list.events.append(gpa, .{ .data = data });
    }

    /// A motion takes the place of a motion at the end of the list with its button and keys:
    /// a frame reads where the pointer is, not each place it crossed.
    pub fn append_motion(list: *EventList, gpa: std.mem.Allocator, motion: Motion) Error!void {
        if (list.events.items.len > 0) {
            const last = &list.events.items[list.events.items.len - 1].data;
            if (last.* == .motion and last.motion.button == motion.button and
                last.motion.mods.eql(motion.mods))
            {
                last.motion.position = motion.position;
                return;
            }
        }
        try list.append(gpa, .{ .motion = motion });
    }

    /// Consecutive wheel events with the same modifiers coalesce into one summed delta,
    /// keeping the latest pointer position.
    pub fn append_wheel(list: *EventList, gpa: std.mem.Allocator, wheel: Wheel) Error!void {
        if (list.events.items.len > 0) {
            const last = &list.events.items[list.events.items.len - 1].data;
            if (last.* == .wheel and last.wheel.mods.eql(wheel.mods)) {
                last.wheel.delta.x += wheel.delta.x;
                last.wheel.delta.y += wheel.delta.y;
                last.wheel.position = wheel.position;
                return;
            }
        }
        try list.append(gpa, .{ .wheel = wheel });
    }

    /// Consecutive pinch events with the same modifiers coalesce by multiplying their scales,
    /// keeping the latest pointer position. Invalid scales are ignored.
    pub fn append_pinch(list: *EventList, gpa: std.mem.Allocator, pinch: Pinch) Error!void {
        if (!std.math.isFinite(pinch.scale) or pinch.scale <= 0) return;
        if (list.events.items.len > 0) {
            const last = &list.events.items[list.events.items.len - 1].data;
            if (last.* == .pinch and last.pinch.mods.eql(pinch.mods)) {
                const combined = last.pinch.scale * pinch.scale;
                if (std.math.isFinite(combined) and combined > 0) {
                    last.pinch.scale = combined;
                }
                last.pinch.position = pinch.position;
                return;
            }
        }
        try list.append(gpa, .{ .pinch = pinch });
    }
    /// Copy text into the list; the span names it in later events.
    pub fn append_text(
        list: *EventList,
        gpa: std.mem.Allocator,
        text_bytes: []const u8,
    ) Error!Span {
        if (text_bytes.len > bytes_max - list.bytes.items.len) return error.EventTextFull;
        const start: u32 = @intCast(list.bytes.items.len);
        try list.bytes.appendSlice(gpa, text_bytes);
        return .{ .start = start, .len = @intCast(text_bytes.len) };
    }

    pub fn text(list: *const EventList, span: Span) []const u8 {
        assert(span.start + span.len <= list.bytes.items.len);
        return list.bytes.items[span.start..][0..span.len];
    }

    /// One line for a person (the event inspector, test goldens), for example `key ctrl+a`,
    /// `key 'é'`, `mouse left press 3,4 x2` or `paste "abc"`.
    pub fn describe(
        list: *const EventList,
        index: u32,
        w: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const item = list.events.items[index];
        switch (item.data) {
            .key => |key| {
                try w.writeAll("key ");
                try write_mods(w, key.mods);
                switch (key.code) {
                    .codepoint => try w.print("'{u}'", .{key.codepoint}),
                    else => try w.writeAll(@tagName(key.code)),
                }
                if (key.action == .repeat) try w.writeAll(" repeat");
                if (key.text.len > 0) {
                    try w.print(" text={f}", .{std.json.fmt(list.text(key.text), .{})});
                }
            },
            .mouse => |mouse| {
                try w.writeAll("mouse ");
                try write_mods(w, mouse.mods);
                try w.print("{t} {t} {d},{d}", .{
                    mouse.button,
                    mouse.action,
                    mouse.position.x,
                    mouse.position.y,
                });
                if (mouse.clicks > 1) try w.print(" x{d}", .{mouse.clicks});
            },
            .motion => |motion| {
                try w.writeAll("motion ");
                try write_mods(w, motion.mods);
                try w.print("{d},{d}", .{ motion.position.x, motion.position.y });
                if (motion.button) |button| try w.print(" {t}", .{button});
            },
            .wheel => |wheel| {
                try w.writeAll("wheel ");
                try write_mods(w, wheel.mods);
                try w.print("{d},{d} by {d},{d}", .{
                    wheel.position.x,
                    wheel.position.y,
                    wheel.delta.x,
                    wheel.delta.y,
                });
            },
            .pinch => |pinch| {
                try w.writeAll("pinch ");
                try write_mods(w, pinch.mods);
                try w.print("{d:.3} at {d},{d}", .{
                    pinch.scale,
                    pinch.position.x,
                    pinch.position.y,
                });
            },
            .paste => |paste| {
                try w.print("paste {f}", .{std.json.fmt(list.text(paste.text), .{})});
                if (paste.truncated) try w.writeAll(" truncated");
            },
            .compose => |compose| try w.print(
                "compose {f} at {d}",
                .{ std.json.fmt(list.text(compose.text), .{}), compose.cursor },
            ),
            .drop => |drop| switch (drop.source) {
                .pointer, .file_picker, .clipboard_file => try w.print("drop {f} at {d},{d}", .{
                    std.json.fmt(list.text(drop.path), .{}), drop.position.x, drop.position.y,
                }),
                .clipboard_image => try w.print("paste image ({d} bytes)", .{drop.path.len}),
            },
            .resize => |size| try w.print("resize {d}x{d}", .{ size.width, size.height }),
            .focus_gained => try w.writeAll("focus_gained"),
            .focus_lost => try w.writeAll("focus_lost"),
            .wake => |handle| try w.print("wake {d}", .{handle}),
        }
    }
};

fn write_mods(w: *std.Io.Writer, mods: Modifiers) std.Io.Writer.Error!void {
    if (mods.ctrl) try w.writeAll("ctrl+");
    if (mods.alt) try w.writeAll("alt+");
    if (mods.shift) try w.writeAll("shift+");
    if (mods.super) try w.writeAll("super+");
}

const testing = std.testing;

test "the event list keeps text by span and describes each event" {
    const gpa = testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);

    const text_span = try list.append_text(gpa, "A");
    try list.append(gpa, .{ .key = .{
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .shift = true },
        .text = text_span,
    } });
    try list.append(gpa, .{ .key = .{ .code = .up, .mods = .{ .ctrl = true } } });
    try list.append(gpa, .{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = 3, .y = 4 },
        .clicks = 2,
    } });
    const paste_span = try list.append_text(gpa, "a\nb");
    try list.append(gpa, .{ .paste = .{ .text = paste_span } });
    try list.append(gpa, .focus_lost);
    const drop_span = try list.append_text(gpa, "a.png");
    try list.append(gpa, .{ .drop = .{ .path = drop_span, .position = .{ .x = 5, .y = 6 } } });

    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    for (0..list.events.items.len) |index| {
        try list.describe(@intCast(index), &w);
        try w.writeByte('|');
    }
    try testing.expectEqualStrings(
        "key shift+'a' text=\"A\"|key ctrl+up|mouse left press 3,4 x2|" ++
            "paste \"a\\nb\"|focus_lost|drop \"a.png\" at 5,6|",
        w.buffered(),
    );

    list.clear();
    try testing.expectEqual(0, list.events.items.len);
    try testing.expectEqual(0, list.bytes.items.len);
}

test "the event list keeps the last of the motions in a row with one button and keys" {
    const gpa = testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try list.append_motion(gpa, .{ .position = .{ .x = 1, .y = 1 } });
    try list.append_motion(gpa, .{ .position = .{ .x = 2, .y = 2 } });
    try list.append_motion(gpa, .{ .position = .{ .x = 3, .y = 3 }, .button = .left });
    try list.append_motion(gpa, .{ .position = .{ .x = 4, .y = 4 }, .button = .left });
    try list.append_motion(gpa, .{ .position = .{ .x = 5, .y = 5 }, .mods = .{ .shift = true } });
    try list.append(gpa, .focus_lost);
    try list.append_motion(gpa, .{ .position = .{ .x = 6, .y = 6 } });
    const items = list.events.items;
    try testing.expectEqual(5, items.len);
    try testing.expectEqual(Point{ .x = 2, .y = 2 }, items[0].data.motion.position);
    try testing.expectEqual(Point{ .x = 4, .y = 4 }, items[1].data.motion.position);
    try testing.expectEqual(MouseButton.left, items[1].data.motion.button.?);
    try testing.expectEqual(Point{ .x = 5, .y = 5 }, items[2].data.motion.position);
    try testing.expectEqual(Point{ .x = 6, .y = 6 }, items[4].data.motion.position);
}

test "the event list coalesces consecutive wheel events with matching modifiers" {
    const gpa = testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try list.append_wheel(gpa, .{
        .position = .{ .x = 1, .y = 2 },
        .delta = .{ .x = 0.5, .y = 1.5 },
    });
    try list.append_wheel(gpa, .{
        .position = .{ .x = 3, .y = 4 },
        .delta = .{ .x = -0.25, .y = 2.0 },
    });
    try list.append_wheel(gpa, .{
        .position = .{ .x = 5, .y = 6 },
        .mods = .{ .shift = true },
        .delta = .{ .x = 1.0, .y = -3.0 },
    });
    try list.append_wheel(gpa, .{
        .position = .{ .x = 7, .y = 8 },
        .mods = .{ .shift = true },
        .delta = .{ .x = 2.0, .y = -1.0 },
    });
    try list.append(gpa, .focus_lost);
    try list.append_wheel(gpa, .{ .position = .{ .x = 9, .y = 10 }, .delta = .{ .x = 0, .y = 4 } });
    const items = list.events.items;
    try testing.expectEqual(4, items.len);
    try testing.expectEqual(Point{ .x = 0.25, .y = 3.5 }, items[0].data.wheel.delta);
    try testing.expectEqual(Point{ .x = 3, .y = 4 }, items[0].data.wheel.position);
    try testing.expectEqual(Point{ .x = 3.0, .y = -4.0 }, items[1].data.wheel.delta);
    try testing.expectEqual(Point{ .x = 7, .y = 8 }, items[1].data.wheel.position);
    try testing.expect(items[1].data.wheel.mods.eql(.{ .shift = true }));
    try testing.expectEqual(Point{ .x = 0, .y = 4 }, items[3].data.wheel.delta);
}

test "the event list coalesces consecutive pinch events with matching modifiers" {
    const gpa = testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try list.append_pinch(gpa, .{ .position = .{ .x = 10, .y = 20 }, .scale = 1.25 });
    try list.append_pinch(gpa, .{ .position = .{ .x = 12, .y = 24 }, .scale = 1.2 });
    try list.append_pinch(gpa, .{
        .position = .{ .x = 15, .y = 30 },
        .mods = .{ .ctrl = true },
        .scale = 0.8,
    });
    // Non-positive or non-finite pinch scales are ignored.
    try list.append_pinch(gpa, .{ .position = .{ .x = 15, .y = 30 }, .scale = 0 });
    try list.append_pinch(gpa, .{ .position = .{ .x = 15, .y = 30 }, .scale = -1.0 });
    try list.append_pinch(gpa, .{
        .position = .{ .x = 15, .y = 30 },
        .scale = std.math.nan(f32),
    });
    const items = list.events.items;
    try testing.expectEqual(2, items.len);
    try testing.expectApproxEqAbs(@as(f32, 1.5), items[0].data.pinch.scale, 0.001);
    try testing.expectEqual(Point{ .x = 12, .y = 24 }, items[0].data.pinch.position);
    try testing.expectApproxEqAbs(@as(f32, 0.8), items[1].data.pinch.scale, 0.001);
    try testing.expect(items[1].data.pinch.mods.eql(.{ .ctrl = true }));

    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try list.describe(0, &w);
    try testing.expectEqualStrings("pinch 1.500 at 12,24", w.buffered());
}

test "the event list refuses events past its limit" {
    const gpa = testing.allocator;
    var list: EventList = .empty;
    defer list.deinit(gpa);
    for (0..EventList.events_max) |_| try list.append(gpa, .focus_gained);
    try testing.expectError(error.EventListFull, list.append(gpa, .focus_gained));
}
