//! SDL events built in Zig through `input.translate`: no window and no SDL calls.

const std = @import("std");
const ymui = @import("ymui");
const c = @import("sdl");
const input = @import("input.zig");

const gpa = std.testing.allocator;
const EventList = ymui.EventList;

fn blank(kind: u32) c.SDL_Event {
    var sdl_event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    sdl_event.type = kind;
    return sdl_event;
}

fn key(code: c.SDL_Keycode, mod: c.SDL_Keymod) c.SDL_Event {
    var sdl_event = blank(c.SDL_EVENT_KEY_DOWN);
    sdl_event.key.key = code;
    sdl_event.key.mod = mod;
    sdl_event.key.down = true;
    return sdl_event;
}

fn text(bytes: [*:0]const u8) c.SDL_Event {
    var sdl_event = blank(c.SDL_EVENT_TEXT_INPUT);
    sdl_event.text.text = bytes;
    return sdl_event;
}

fn feed(list: *EventList, sdl_event: c.SDL_Event, options: input.Options) !input.Outcome {
    return input.translate(list, gpa, &sdl_event, options);
}

test "gui input: Shift+A and its text are one key with the text" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try std.testing.expectEqual(.none, try feed(&list, key('a', c.SDL_KMOD_LSHIFT), .{}));
    try std.testing.expectEqual(.none, try feed(&list, text("A"), .{}));
    try std.testing.expectEqual(1, list.events.items.len);
    const got = list.events.items[0].data.key;
    try std.testing.expectEqual(.codepoint, got.code);
    try std.testing.expectEqual('a', got.codepoint);
    try std.testing.expect(got.mods.eql(.{ .shift = true }));
    try std.testing.expectEqualStrings("A", list.text(got.text));
}

test "gui input: text with no key before it (an IME commit) is a key of its own" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, key(c.SDLK_RETURN, c.SDL_KMOD_NONE), .{});
    _ = try feed(&list, text("日本"), .{});
    try std.testing.expectEqual(2, list.events.items.len);
    try std.testing.expectEqual(.enter, list.events.items[0].data.key.code);
    const typed = list.events.items[1].data.key;
    try std.testing.expectEqual('日', typed.codepoint);
    try std.testing.expectEqualStrings("日本", list.text(typed.text));
}

fn editing(bytes: [*:0]const u8, start: i32) c.SDL_Event {
    var sdl_event = blank(c.SDL_EVENT_TEXT_EDITING);
    sdl_event.edit.text = bytes;
    sdl_event.edit.start = start;
    sdl_event.edit.length = 0;
    return sdl_event;
}

test "gui input: the IME's text editing is a compose with its cursor in bytes" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    // SDL's start counts codepoints: 1 is after "に", 3 bytes.
    try std.testing.expectEqual(.none, try feed(&list, editing("にほ", 1), .{}));
    // No start: the cursor is at the end.
    _ = try feed(&list, editing("にほん", -1), .{});
    // An empty text ends the composition.
    _ = try feed(&list, editing("", 0), .{});
    try std.testing.expectEqual(3, list.events.items.len);
    const first = list.events.items[0].data.compose;
    try std.testing.expectEqualStrings("にほ", list.text(first.text));
    try std.testing.expectEqual(3, first.cursor);
    const second = list.events.items[1].data.compose;
    try std.testing.expectEqual(9, second.cursor);
    const last = list.events.items[2].data.compose;
    try std.testing.expectEqual(0, last.text.len);
    try std.testing.expectEqual(0, last.cursor);
}

test "gui input: a codepoint index past the text is its end" {
    try std.testing.expectEqual(0, input.byte_of_codepoint("", 2));
    try std.testing.expectEqual(3, input.byte_of_codepoint("aé日", 2));
    try std.testing.expectEqual(6, input.byte_of_codepoint("aé日", 9));
}

test "gui input: a Japanese composition, then its commit, never splits a codepoint" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    // The romaji turns to kana as typed; the cursor follows each kana (3 bytes each).
    _ = try feed(&list, editing("に", 1), .{});
    _ = try feed(&list, editing("にほんご", 4), .{});
    // The conversion selects the whole kanji clause with the cursor at its start.
    var converted = editing("日本語", 0);
    converted.edit.length = 3;
    _ = try feed(&list, converted, .{});
    // The commit: SDL ends the preedit, then sends the text.
    _ = try feed(&list, editing("", 0), .{});
    _ = try feed(&list, text("日本語"), .{});
    const items = list.events.items;
    try std.testing.expectEqual(5, items.len);
    try std.testing.expectEqual(3, items[0].data.compose.cursor);
    try std.testing.expectEqualStrings("にほんご", list.text(items[1].data.compose.text));
    try std.testing.expectEqual(12, items[1].data.compose.cursor);
    try std.testing.expectEqualStrings("日本語", list.text(items[2].data.compose.text));
    try std.testing.expectEqual(0, items[2].data.compose.cursor);
    try std.testing.expectEqual(0, items[3].data.compose.text.len);
    const committed = items[4].data.key;
    try std.testing.expectEqual('日', committed.codepoint);
    try std.testing.expectEqualStrings("日本語", list.text(committed.text));
}

test "gui input: a Pinyin composition is ASCII until its commit as Chinese" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, editing("zhong", 5), .{});
    _ = try feed(&list, editing("zhongwen", -1), .{});
    _ = try feed(&list, editing("", 0), .{});
    _ = try feed(&list, text("中文"), .{});
    const items = list.events.items;
    try std.testing.expectEqual(4, items.len);
    try std.testing.expectEqual(5, items[0].data.compose.cursor);
    try std.testing.expectEqualStrings("zhongwen", list.text(items[1].data.compose.text));
    try std.testing.expectEqual(8, items[1].data.compose.cursor);
    try std.testing.expectEqual(0, items[2].data.compose.text.len);
    try std.testing.expectEqual('中', items[3].data.key.codepoint);
    try std.testing.expectEqualStrings("中文", list.text(items[3].data.key.text));
}

test "gui input: a cancelled preedit ends with an empty compose and types nothing" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, editing("にほ", 2), .{});
    _ = try feed(&list, editing("", 0), .{});
    const items = list.events.items;
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqual(0, items[1].data.compose.text.len);
    try std.testing.expectEqual(0, items[1].data.compose.cursor);
    for (items) |item| try std.testing.expect(item.data != .key);
}

test "gui input: the preedit's cursor and selection are bytes on codepoint edges" {
    const text_jp = "にほんご";
    try std.testing.expectEqual(input.PreeditRange{ .start = 3, .end = 9 }, input.preedit_range(
        text_jp,
        1,
        2,
    ));
    try std.testing.expectEqual(input.PreeditRange{ .start = 12, .end = 12 }, input.preedit_range(
        text_jp,
        -1,
        3,
    ));
    // Past the end: both ends stop at the end.
    try std.testing.expectEqual(input.PreeditRange{ .start = 9, .end = 12 }, input.preedit_range(
        text_jp,
        3,
        8,
    ));
    try std.testing.expectEqual(input.PreeditRange{ .start = 4, .end = 4 }, input.preedit_range(
        "a中文",
        2,
        0,
    ));
    // Mixed widths: 1, 2, 3 and 4 bytes.
    const mixed = "aé日😀";
    const range = input.preedit_range(mixed, 1, 3);
    try std.testing.expectEqual(1, range.start);
    try std.testing.expectEqual(mixed.len, range.end);
    try std.testing.expect(std.unicode.utf8ValidateSlice(mixed[range.start..range.end]));
}

test "gui input: the IME area is the caret box, clamped into the window" {
    const window: ymui.metrics.Size = .{ .width = 800, .height = 600 };
    const inside = input.ime_area(.{ .x = 120.4, .y = 540.6, .width = 2, .height = 18 }, window);
    try std.testing.expectEqual(input.ImeArea{ .x = 120, .y = 541, .w = 2, .h = 18 }, inside);
    // A caret at the bottom right edge keeps a 1-pixel area in the window.
    const edge = input.ime_area(.{ .x = 900, .y = 700, .width = 2, .height = 18 }, window);
    try std.testing.expectEqual(input.ImeArea{ .x = 799, .y = 599, .w = 1, .h = 1 }, edge);
    // Above and left of the window: at its origin; a zero box is at least 1x1.
    const before = input.ime_area(.{ .x = -40, .y = -10, .width = 0, .height = 0 }, window);
    try std.testing.expectEqual(input.ImeArea{ .x = 0, .y = 0, .w = 1, .h = 1 }, before);
    // A tall caret near the bottom is cut at the window's edge.
    const tall = input.ime_area(.{ .x = 10, .y = 590, .width = 2, .height = 40 }, window);
    try std.testing.expectEqual(10, tall.h);
}

test "gui input: the IME area goes to the OS only when it changes" {
    var tracker: input.ImeAreaTracker = .empty;
    const first: input.ImeArea = .{ .x = 10, .y = 20, .w = 2, .h = 18 };
    try std.testing.expect(tracker.update(first));
    try std.testing.expect(!tracker.update(first));
    try std.testing.expect(!tracker.update(first));
    const moved: input.ImeArea = .{ .x = 22, .y = 20, .w = 2, .h = 18 };
    try std.testing.expect(tracker.update(moved));
    try std.testing.expect(!tracker.update(moved));
    // A stop and a start send the same area again.
    tracker.reset();
    try std.testing.expect(tracker.update(moved));
}

test "gui input: a Ctrl key keeps no text, and a repeat is a repeat" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, key('w', c.SDL_KMOD_LCTRL), .{});
    _ = try feed(&list, text("w"), .{});
    try std.testing.expectEqual(2, list.events.items.len);
    try std.testing.expectEqual(0, list.events.items[0].data.key.text.len);
    var repeated = key(c.SDLK_DOWN, c.SDL_KMOD_NONE);
    repeated.key.repeat = true;
    _ = try feed(&list, repeated, .{});
    try std.testing.expectEqual(.down, list.events.items[2].data.key.code);
    try std.testing.expectEqual(.repeat, list.events.items[2].data.key.action);
}

test "shell exclusion: SDL sends F6 without text in the Mac composer" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, key(c.SDLK_F6, c.SDL_KMOD_NONE), .{
        .emacs_keys = true,
        .paste_with_super = true,
    });
    try std.testing.expectEqual(1, list.events.items.len);
    const got = list.events.items[0].data.key;
    try std.testing.expectEqual(.f6, got.code);
    try std.testing.expectEqual(0, got.text.len);
}

test "gui input: with the emacs keys, Ctrl and a letter is the key it stands for" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const emacs: input.Options = .{ .emacs_keys = true };
    const letters = "aebfnpdh";
    const codes = [_]ymui.event.KeyCode{
        .home,
        .end,
        .left,
        .right,
        .down,
        .up,
        .delete,
        .backspace,
    };
    for (letters, codes, 0..) |letter, code, index| {
        _ = try feed(&list, key(letter, c.SDL_KMOD_LCTRL), emacs);
        const got = list.events.items[index].data.key;
        try std.testing.expectEqual(code, got.code);
        try std.testing.expect(got.mods.is_none());
    }
    // Ctrl+K, Ctrl with Shift, and the keys without the option stay Ctrl keys.
    _ = try feed(&list, key('k', c.SDL_KMOD_LCTRL), emacs);
    _ = try feed(&list, key('a', c.SDL_KMOD_LCTRL | c.SDL_KMOD_LSHIFT), emacs);
    _ = try feed(&list, key('a', c.SDL_KMOD_LCTRL), .{ .emacs_keys = false });
    for (list.events.items[letters.len..]) |item| {
        try std.testing.expectEqual(.codepoint, item.data.key.code);
        try std.testing.expect(item.data.key.mods.ctrl);
    }
}

test "gui input: named keys, and a key with no name is dropped" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    _ = try feed(&list, key(c.SDLK_F5, c.SDL_KMOD_NONE), .{});
    _ = try feed(&list, key(c.SDLK_PAGEDOWN, c.SDL_KMOD_NONE), .{});
    _ = try feed(&list, key(c.SDLK_ESCAPE, c.SDL_KMOD_NONE), .{});
    try std.testing.expectEqual(.none, try feed(&list, key(c.SDLK_CAPSLOCK, c.SDL_KMOD_NONE), .{}));
    try std.testing.expectEqual(3, list.events.items.len);
    try std.testing.expectEqual(.f5, list.events.items[0].data.key.code);
    try std.testing.expectEqual(.page_down, list.events.items[1].data.key.code);
    try std.testing.expectEqual(.escape, list.events.items[2].data.key.code);
}

test "gui input: the paste key asks for the clipboard and appends nothing" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try std.testing.expectEqual(
        .paste,
        try feed(&list, key('v', c.SDL_KMOD_LGUI), .{ .paste_with_super = true }),
    );
    try std.testing.expectEqual(
        .paste,
        try feed(&list, key('v', c.SDL_KMOD_LCTRL), .{ .paste_with_super = false }),
    );
    try std.testing.expectEqual(
        .paste,
        try feed(&list, key(c.SDLK_INSERT, c.SDL_KMOD_LSHIFT), .{}),
    );
    // Ctrl+V on macOS is a key like any other.
    try std.testing.expectEqual(
        .none,
        try feed(&list, key('v', c.SDL_KMOD_LCTRL), .{ .paste_with_super = true }),
    );
    try std.testing.expectEqual(1, list.events.items.len);
}

test "gui input: the wheel is positive down and keeps its fraction" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    var up = blank(c.SDL_EVENT_MOUSE_WHEEL);
    up.wheel.y = 0.25;
    up.wheel.x = -1.5;
    up.wheel.mouse_x = 10;
    up.wheel.mouse_y = 20;
    _ = try feed(&list, up, .{});
    var flipped = up;
    flipped.wheel.direction = c.SDL_MOUSEWHEEL_FLIPPED;
    _ = try feed(&list, flipped, .{ .pointer_mods = .{ .shift = true } });
    const normal = list.events.items[0].data.wheel;
    try std.testing.expectEqual(-0.25, normal.delta.y);
    try std.testing.expectEqual(-1.5, normal.delta.x);
    try std.testing.expectEqual(10, normal.position.x);
    try std.testing.expectEqual(20, normal.position.y);
    const natural = list.events.items[1].data.wheel;
    try std.testing.expectEqual(0.25, natural.delta.y);
    try std.testing.expectEqual(1.5, natural.delta.x);
    try std.testing.expect(natural.mods.eql(.{ .shift = true }));
}

test "gui input: buttons, clicks and the held button of a motion" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    var press = blank(c.SDL_EVENT_MOUSE_BUTTON_DOWN);
    press.button.button = c.SDL_BUTTON_LEFT;
    press.button.down = true;
    press.button.clicks = 2;
    press.button.x = 3.5;
    press.button.y = 4;
    _ = try feed(&list, press, .{});
    var back = blank(c.SDL_EVENT_MOUSE_BUTTON_UP);
    back.button.button = c.SDL_BUTTON_X1;
    back.button.clicks = 7;
    _ = try feed(&list, back, .{});
    var motion = blank(c.SDL_EVENT_MOUSE_MOTION);
    motion.motion.state = c.SDL_BUTTON_LMASK;
    motion.motion.x = 9;
    _ = try feed(&list, motion, .{});
    var hover = blank(c.SDL_EVENT_MOUSE_MOTION);
    hover.motion.x = 1;
    _ = try feed(&list, hover, .{});
    try std.testing.expectEqual(4, list.events.items.len);
    const first = list.events.items[0].data.mouse;
    try std.testing.expectEqual(.left, first.button);
    try std.testing.expectEqual(.press, first.action);
    try std.testing.expectEqual(2, first.clicks);
    try std.testing.expectEqual(3.5, first.position.x);
    const second = list.events.items[1].data.mouse;
    try std.testing.expectEqual(.back, second.button);
    try std.testing.expectEqual(.release, second.action);
    // SDL counts clicks with no end; ymui knows single, double and triple.
    try std.testing.expectEqual(3, second.clicks);
    try std.testing.expectEqual(.left, list.events.items[2].data.motion.button.?);
    try std.testing.expectEqual(null, list.events.items[3].data.motion.button);
}

test "gui input: the window events tell the window what to do and append nothing" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    try std.testing.expectEqual(.app_quit, try feed(&list, blank(c.SDL_EVENT_QUIT), .{}));
    try std.testing.expectEqual(
        .window_close,
        try feed(&list, blank(c.SDL_EVENT_WINDOW_CLOSE_REQUESTED), .{}),
    );
    try std.testing.expectEqual(
        .resize,
        try feed(&list, blank(c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED), .{}),
    );
    try std.testing.expectEqual(
        .resize,
        try feed(&list, blank(c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED), .{}),
    );
    try std.testing.expectEqual(
        .resize,
        try feed(&list, blank(c.SDL_EVENT_WINDOW_DISPLAY_CHANGED), .{}),
    );
    try std.testing.expectEqual(
        .wake,
        try feed(&list, blank(c.SDL_EVENT_USER + 3), .{ .wake_type = c.SDL_EVENT_USER + 3 }),
    );
    // With no wake type a user event is nothing.
    try std.testing.expectEqual(.none, try feed(&list, blank(c.SDL_EVENT_USER), .{}));
    try std.testing.expectEqual(0, list.events.items.len);
    _ = try feed(&list, blank(c.SDL_EVENT_WINDOW_FOCUS_LOST), .{});
    try std.testing.expectEqual(.focus_lost, list.events.items[0].data);
}

test "gui input: consecutive wheel events coalesce with matching modifiers and split otherwise" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    var first = blank(c.SDL_EVENT_MOUSE_WHEEL);
    first.wheel.x = 0.5;
    first.wheel.y = -1.25;
    first.wheel.mouse_x = 10;
    first.wheel.mouse_y = 20;
    _ = try feed(&list, first, .{});

    var second = blank(c.SDL_EVENT_MOUSE_WHEEL);
    second.wheel.x = -0.25;
    second.wheel.y = -2.75;
    second.wheel.mouse_x = 14;
    second.wheel.mouse_y = 24;
    _ = try feed(&list, second, .{});

    var shifted = blank(c.SDL_EVENT_MOUSE_WHEEL);
    shifted.wheel.x = 1.0;
    shifted.wheel.y = 3.0;
    shifted.wheel.mouse_x = 18;
    shifted.wheel.mouse_y = 28;
    _ = try feed(&list, shifted, .{ .pointer_mods = .{ .shift = true } });

    try std.testing.expectEqual(2, list.events.items.len);
    const merged = list.events.items[0].data.wheel;
    try std.testing.expectEqual(@as(f32, 0.25), merged.delta.x);
    try std.testing.expectEqual(@as(f32, 4.0), merged.delta.y);
    try std.testing.expectEqual(@as(f32, 14), merged.position.x);
    try std.testing.expectEqual(@as(f32, 24), merged.position.y);

    const other = list.events.items[1].data.wheel;
    try std.testing.expectEqual(@as(f32, 1.0), other.delta.x);
    try std.testing.expectEqual(@as(f32, -3.0), other.delta.y);
    try std.testing.expect(other.mods.eql(.{ .shift = true }));
}

test "gui input: hover-rect motion filter drops static background moves and passes crossings" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    const rects = [_]ymui.metrics.Rect{.{ .x = 100, .y = 100, .width = 50, .height = 30 }};
    var pointer: ymui.metrics.Point = .{ .x = 10, .y = 10 };
    const filter: input.MotionFilter = .{
        .hover_rects = &rects,
        .motion_all = false,
    };

    // Moving inside static background updates pointer coords but enqueues nothing.
    var bg = blank(c.SDL_EVENT_MOUSE_MOTION);
    bg.motion.x = 40;
    bg.motion.y = 50;
    _ = try feed(&list, bg, .{ .motion_filter = filter, .pointer = &pointer });
    try std.testing.expectEqual(0, list.events.items.len);
    try std.testing.expectEqual(ymui.metrics.Point{ .x = 40, .y = 50 }, pointer);

    // Crossing into a hover rect enqueues `.motion`.
    var enter = blank(c.SDL_EVENT_MOUSE_MOTION);
    enter.motion.x = 120;
    enter.motion.y = 115;
    _ = try feed(&list, enter, .{ .motion_filter = filter, .pointer = &pointer });
    try std.testing.expectEqual(1, list.events.items.len);
    try std.testing.expectEqual(ymui.metrics.Point{ .x = 120, .y = 115 }, pointer);

    // Moving inside the same hover rect does not enqueue again.
    list.clear();
    var inside = blank(c.SDL_EVENT_MOUSE_MOTION);
    inside.motion.x = 130;
    inside.motion.y = 120;
    _ = try feed(&list, inside, .{ .motion_filter = filter, .pointer = &pointer });
    try std.testing.expectEqual(0, list.events.items.len);
    try std.testing.expectEqual(ymui.metrics.Point{ .x = 130, .y = 120 }, pointer);

    // Crossing out of the hover rect enqueues `.motion`.
    var leave = blank(c.SDL_EVENT_MOUSE_MOTION);
    leave.motion.x = 200;
    leave.motion.y = 200;
    _ = try feed(&list, leave, .{ .motion_filter = filter, .pointer = &pointer });
    try std.testing.expectEqual(1, list.events.items.len);

    // Holding a mouse button or having `motion_all` (drag/menu) always enqueues even in background.
    list.clear();
    var drag = blank(c.SDL_EVENT_MOUSE_MOTION);
    drag.motion.x = 210;
    drag.motion.y = 210;
    drag.motion.state = c.SDL_BUTTON_LMASK;
    _ = try feed(&list, drag, .{ .motion_filter = filter, .pointer = &pointer });
    try std.testing.expectEqual(1, list.events.items.len);

    list.clear();
    var menu_move = blank(c.SDL_EVENT_MOUSE_MOTION);
    menu_move.motion.x = 220;
    menu_move.motion.y = 220;
    var menu_filter = filter;
    menu_filter.motion_all = true;
    _ = try feed(&list, menu_move, .{ .motion_filter = menu_filter, .pointer = &pointer });
    try std.testing.expectEqual(1, list.events.items.len);
}
// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// the reference repo shows one window only (no floating windows).
test "gui input: each event goes to the window of its window id" {
    const MAIN: c.SDL_WindowID = 3;
    const floats = [_]c.SDL_WindowID{ 0, 9, 0, 12 };
    var press = key(c.SDLK_A, c.SDL_KMOD_NONE);
    press.key.windowID = 12;
    try std.testing.expectEqual(input.Route{ .float = 3 }, input.route(&press, MAIN, &floats));
    press.key.windowID = MAIN;
    try std.testing.expectEqual(input.Route.main, input.route(&press, MAIN, &floats));
    var typed = blank(c.SDL_EVENT_TEXT_INPUT);
    typed.text.windowID = 9;
    try std.testing.expectEqual(input.Route{ .float = 1 }, input.route(&typed, MAIN, &floats));
    var click = blank(c.SDL_EVENT_MOUSE_BUTTON_DOWN);
    click.button.windowID = 9;
    try std.testing.expectEqual(input.Route{ .float = 1 }, input.route(&click, MAIN, &floats));
    var motion = blank(c.SDL_EVENT_MOUSE_MOTION);
    motion.motion.windowID = MAIN;
    try std.testing.expectEqual(input.Route.main, input.route(&motion, MAIN, &floats));
    var wheel = blank(c.SDL_EVENT_MOUSE_WHEEL);
    wheel.wheel.windowID = 12;
    try std.testing.expectEqual(input.Route{ .float = 3 }, input.route(&wheel, MAIN, &floats));
    var pinch = blank(c.SDL_EVENT_PINCH_UPDATE);
    pinch.pinch.windowID = 9;
    try std.testing.expectEqual(input.Route{ .float = 1 }, input.route(&pinch, MAIN, &floats));
    var focus = blank(c.SDL_EVENT_WINDOW_FOCUS_GAINED);
    focus.window.windowID = 9;
    try std.testing.expectEqual(input.Route{ .float = 1 }, input.route(&focus, MAIN, &floats));
    var close = blank(c.SDL_EVENT_WINDOW_CLOSE_REQUESTED);
    close.window.windowID = 12;
    try std.testing.expectEqual(input.Route{ .float = 3 }, input.route(&close, MAIN, &floats));
    var dropped = blank(c.SDL_EVENT_DROP_FILE);
    dropped.drop.windowID = 9;
    try std.testing.expectEqual(input.Route{ .float = 1 }, input.route(&dropped, MAIN, &floats));
    // An event of no window (quit, a wake) is the main window's.
    const quit = blank(c.SDL_EVENT_QUIT);
    try std.testing.expectEqual(input.Route.main, input.route(&quit, MAIN, &floats));
    // A window that closed already: its late events go nowhere.
    var late = blank(c.SDL_EVENT_MOUSE_MOTION);
    late.motion.windowID = 40;
    try std.testing.expectEqual(input.Route.none, input.route(&late, MAIN, &floats));
}

test "gui input: SDL3 pinch updates forward, coalesce, and ignore invalid scales" {
    var list: EventList = .empty;
    defer list.deinit(gpa);
    var pointer: ymui.metrics.Point = .{ .x = 120, .y = 80 };

    const begin = blank(c.SDL_EVENT_PINCH_BEGIN);
    _ = try feed(&list, begin, .{ .pointer = &pointer });
    try std.testing.expectEqual(0, list.events.items.len);

    var first = blank(c.SDL_EVENT_PINCH_UPDATE);
    first.pinch.scale = 1.25;
    _ = try feed(&list, first, .{ .pointer = &pointer });

    pointer = .{ .x = 130, .y = 90 };
    var second = blank(c.SDL_EVENT_PINCH_UPDATE);
    second.pinch.scale = 1.2;
    _ = try feed(&list, second, .{ .pointer = &pointer });

    var invalid = blank(c.SDL_EVENT_PINCH_UPDATE);
    invalid.pinch.scale = 0;
    _ = try feed(&list, invalid, .{ .pointer = &pointer });

    const end = blank(c.SDL_EVENT_PINCH_END);
    _ = try feed(&list, end, .{ .pointer = &pointer });

    try std.testing.expectEqual(1, list.events.items.len);
    const merged = list.events.items[0].data.pinch;
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), merged.scale, 0.001);
    try std.testing.expectEqual(ymui.metrics.Point{ .x = 130, .y = 90 }, merged.position);
}
