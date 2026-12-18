//! SDL3 events as ymui events, in the order they came. A key press and the text it types come
//! from SDL as two events (a key, then the text): the text joins its key, so the ui layer gets
//! one key with its text, as from the terminal. Text with no key before it (an IME commit) is a
//! key of its own. The IME's text that is not committed yet comes as a compose event. Pointer
//! positions are in SDL window coordinates, which are the logical pixels of the layout.

const std = @import("std");
const ymui = @import("ymui");
const c = @import("sdl");
const paint = @import("paint.zig");

const assert = std.debug.assert;
const event = ymui.event;
const EventList = ymui.EventList;
const Modifiers = event.Modifiers;
const KeyCode = event.KeyCode;

pub const clipboard: ymui.context.Clipboard = .{ .platform = .{
    .has_text = has_clipboard_text,
    .read = read_clipboard,
} };

fn has_clipboard_text() bool {
    return c.SDL_HasClipboardText();
}

fn read_clipboard(scratch: []u8) ?[]const u8 {
    const raw = c.SDL_GetClipboardText();
    if (raw == null) return null;
    defer c.SDL_free(raw);
    for (0..scratch.len + 1) |end| {
        if (raw[end] != 0) continue;
        if (end == 0 or !std.unicode.utf8ValidateSlice(raw[0..end])) return null;
        @memcpy(scratch[0..end], raw[0..end]);
        return scratch[0..end];
    }
    return null;
}

/// The longest text of one SDL text event that the list takes; SDL's own is far shorter.
pub const TEXT_BYTES_MAX = 1024;

/// What an SDL event asks of the window, beyond the events it appended.
pub const Outcome = enum(u8) {
    /// Nothing more, or an event went to the list.
    none,
    /// The window size or its scale changed: the window takes its scales again and appends a
    /// resize.
    resize,
    /// The window needs its pixels again, not a new layout.
    expose,
    /// The paste key: the window reads the clipboard and appends a paste.
    paste,
    /// The host watch woke the loop.
    wake,
    /// The window's close button.
    window_close,
    /// The app quit (Cmd+Q).
    app_quit,
};

/// The quit that a window asks of its loop.
pub const Quit = enum(u8) { window_close, app_quit };

/// Hover-rect filter applied to mouse motion events before enqueueing `.motion`.
pub const MotionFilter = struct {
    hover_rects: []const ymui.metrics.Rect = &.{},
    track_rects: []const ymui.metrics.Rect = &.{},
    motion_all: bool = true,
    mods: Modifiers = .none,
    drag_active: bool = false,
};

/// True when moving from `prev` to `next` enters or leaves any hoverable rectangle.
pub fn hover_boundary_crossed(
    hover_rects: []const ymui.metrics.Rect,
    prev: ymui.metrics.Point,
    next: ymui.metrics.Point,
) bool {
    for (hover_rects) |rect| {
        if (rect.contains(prev) != rect.contains(next)) return true;
    }
    return false;
}

/// True when a mouse motion from `prev` to `next` should enqueue `.motion` and wake the frame loop.
pub fn motion_should_enqueue(
    filter: MotionFilter,
    prev: ymui.metrics.Point,
    next: ymui.metrics.Point,
    button: ?event.MouseButton,
    mods: Modifiers,
) bool {
    if (button != null or filter.drag_active or filter.motion_all) return true;
    if (!mods.eql(filter.mods)) return true;
    if (hover_boundary_crossed(filter.hover_rects, prev, next)) return true;
    for (filter.track_rects) |rect| {
        if (rect.contains(prev) or rect.contains(next)) return true;
    }
    return false;
}

pub const Options = struct {
    /// The modifier state at the event, for the pointer events (SDL gives it to keys only).
    pointer_mods: Modifiers = .none,
    /// The SDL event type that the host watch pushes; 0: none.
    wake_type: u32 = 0,
    /// The paste key is Cmd+V (macOS), else Ctrl+V.
    paste_with_super: bool = @import("builtin").os.tag == .macos,
    /// Ctrl+A, E, B, F, N, P, D and H are the keys they stand for in a macOS text field.
    emacs_keys: bool = @import("builtin").os.tag == .macos,
    /// Optional hover-rect motion filter; when set, `pointer` is updated on every pointer move
    /// and `.motion` is enqueued only when `motion_should_enqueue` returns true.
    motion_filter: ?MotionFilter = null,
    /// Latest pointer coordinates in logical window units.
    pointer: ?*ymui.metrics.Point = null,
};
pub fn modifiers(mod: c.SDL_Keymod) Modifiers {
    return .{
        .shift = mod & c.SDL_KMOD_SHIFT != 0,
        .ctrl = mod & c.SDL_KMOD_CTRL != 0,
        .alt = mod & c.SDL_KMOD_ALT != 0,
        .super = mod & c.SDL_KMOD_GUI != 0,
    };
}

/// The key of an SDL keycode that is not a codepoint; null: a codepoint key, or a key the ui
/// layer has no name for.
pub fn key_code(key: c.SDL_Keycode) ?KeyCode {
    return switch (key) {
        c.SDLK_RETURN, c.SDLK_KP_ENTER => .enter,
        c.SDLK_TAB => .tab,
        c.SDLK_BACKSPACE => .backspace,
        c.SDLK_ESCAPE => .escape,
        c.SDLK_INSERT => .insert,
        c.SDLK_DELETE => .delete,
        c.SDLK_HOME => .home,
        c.SDLK_END => .end,
        c.SDLK_PAGEUP => .page_up,
        c.SDLK_PAGEDOWN => .page_down,
        c.SDLK_UP => .up,
        c.SDLK_DOWN => .down,
        c.SDLK_LEFT => .left,
        c.SDLK_RIGHT => .right,
        c.SDLK_F1 => .f1,
        c.SDLK_F2 => .f2,
        c.SDLK_F3 => .f3,
        c.SDLK_F4 => .f4,
        c.SDLK_F5 => .f5,
        c.SDLK_F6 => .f6,
        c.SDLK_F7 => .f7,
        c.SDLK_F8 => .f8,
        c.SDLK_F9 => .f9,
        c.SDLK_F10 => .f10,
        c.SDLK_F11 => .f11,
        c.SDLK_F12 => .f12,
        else => null,
    };
}

/// The codepoint of a printable keycode, with an upper-case letter as its lower case: Shift+A
/// is 'a' with Shift. Null: not a codepoint key (SDL marks those with the scancode mask).
pub fn key_codepoint(key: c.SDL_Keycode) ?u21 {
    if (key & c.SDLK_SCANCODE_MASK != 0) return null;
    if (key < 0x20 or key == 0x7f or key > 0x10ffff) return null;
    const codepoint: u21 = @intCast(key);
    if (codepoint >= 'A' and codepoint <= 'Z') return codepoint + ('a' - 'A');
    return codepoint;
}

/// The key that Ctrl and a letter stands for in a macOS text field; Ctrl+K stays a key of its
/// own (it kills to the line end).
fn emacs_key(codepoint: u21) ?KeyCode {
    return switch (codepoint) {
        'a' => .home,
        'e' => .end,
        'b' => .left,
        'f' => .right,
        'n' => .down,
        'p' => .up,
        'd' => .delete,
        'h' => .backspace,
        else => null,
    };
}

fn is_paste(key: event.Key, options: Options) bool {
    if (key.code == .insert) return key.mods.eql(.{ .shift = true });
    if (key.code != .codepoint or key.codepoint != 'v') return false;
    const wanted: Modifiers = if (options.paste_with_super)
        .{ .super = true }
    else
        .{ .ctrl = true };
    return key.mods.eql(wanted);
}

const BUTTON_LEFT_MASK: u32 = 1 << (c.SDL_BUTTON_LEFT - 1);
const BUTTON_MIDDLE_MASK: u32 = 1 << (c.SDL_BUTTON_MIDDLE - 1);
const BUTTON_RIGHT_MASK: u32 = 1 << (c.SDL_BUTTON_RIGHT - 1);

fn mouse_button(button: u8) ?event.MouseButton {
    return switch (button) {
        c.SDL_BUTTON_LEFT => .left,
        c.SDL_BUTTON_MIDDLE => .middle,
        c.SDL_BUTTON_RIGHT => .right,
        c.SDL_BUTTON_X1 => .back,
        c.SDL_BUTTON_X2 => .forward,
        else => null,
    };
}

/// The button held in a motion: the left first.
fn held_button(state: c.SDL_MouseButtonFlags) ?event.MouseButton {
    if (state & BUTTON_LEFT_MASK != 0) return .left;
    if (state & BUTTON_RIGHT_MASK != 0) return .right;
    if (state & BUTTON_MIDDLE_MASK != 0) return .middle;
    return null;
}

/// Appends what `sdl_event` means to `list`, or tells the window what to do.
/// The window that takes an SDL event: the main window, a floating window by its slot, or
/// none (a window that closed already).
pub const Route = union(enum) { main, float: u32, none };

/// The window of `sdl_event` among the main window's id `main` and the floating windows'
/// ids `floats` by slot (0 is a free slot). An event of no window is the main window's.
pub fn route(
    sdl_event: *const c.SDL_Event,
    main: c.SDL_WindowID,
    floats: []const c.SDL_WindowID,
) Route {
    const id = window_of(sdl_event);
    if (id == 0 or id == main) return .main;
    for (floats, 0..) |float, slot| {
        if (float == id) return .{ .float = @intCast(slot) };
    }
    return .none;
}

/// The window id of an event of one window, else 0.
fn window_of(sdl_event: *const c.SDL_Event) c.SDL_WindowID {
    const kind = sdl_event.type;
    if (kind >= c.SDL_EVENT_WINDOW_FIRST and kind <= c.SDL_EVENT_WINDOW_LAST)
        return sdl_event.window.windowID;
    return switch (kind) {
        c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => sdl_event.key.windowID,
        c.SDL_EVENT_TEXT_EDITING => sdl_event.edit.windowID,
        c.SDL_EVENT_TEXT_EDITING_CANDIDATES => sdl_event.edit_candidates.windowID,
        c.SDL_EVENT_TEXT_INPUT => sdl_event.text.windowID,
        c.SDL_EVENT_MOUSE_MOTION => sdl_event.motion.windowID,
        c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => sdl_event.button.windowID,
        c.SDL_EVENT_MOUSE_WHEEL => sdl_event.wheel.windowID,
        c.SDL_EVENT_PINCH_BEGIN,
        c.SDL_EVENT_PINCH_UPDATE,
        c.SDL_EVENT_PINCH_END,
        => sdl_event.pinch.windowID,
        c.SDL_EVENT_DROP_BEGIN,
        c.SDL_EVENT_DROP_FILE,
        c.SDL_EVENT_DROP_TEXT,
        c.SDL_EVENT_DROP_COMPLETE,
        c.SDL_EVENT_DROP_POSITION,
        => sdl_event.drop.windowID,
        else => 0,
    };
}

pub fn translate(
    list: *EventList,
    gpa: std.mem.Allocator,
    sdl_event: *const c.SDL_Event,
    options: Options,
) event.Error!Outcome {
    const kind = sdl_event.type;
    if (options.wake_type != 0 and kind == options.wake_type) return .wake;
    switch (kind) {
        c.SDL_EVENT_QUIT => return .app_quit,
        c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => return .window_close,
        c.SDL_EVENT_WINDOW_EXPOSED => return .expose,
        c.SDL_EVENT_WINDOW_RESIZED,
        c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
        c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
        c.SDL_EVENT_WINDOW_DISPLAY_CHANGED,
        => return .resize,
        c.SDL_EVENT_WINDOW_FOCUS_GAINED => try list.append(gpa, .focus_gained),
        c.SDL_EVENT_WINDOW_FOCUS_LOST => try list.append(gpa, .focus_lost),
        c.SDL_EVENT_KEY_DOWN => return key_down(list, gpa, &sdl_event.key, options),
        c.SDL_EVENT_TEXT_INPUT => try text_input(list, gpa, std.mem.span(sdl_event.text.text)),
        c.SDL_EVENT_TEXT_EDITING => try compose(list, gpa, &sdl_event.edit),
        c.SDL_EVENT_DROP_FILE => try drop_file(list, gpa, &sdl_event.drop),
        c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => {
            const button_event = &sdl_event.button;
            const pos: ymui.metrics.Point = .{ .x = button_event.x, .y = button_event.y };
            if (options.pointer) |p| p.* = pos;
            const button = mouse_button(button_event.button) orelse return .none;
            try list.append(gpa, .{ .mouse = .{
                .button = button,
                .action = if (button_event.down) .press else .release,
                .position = pos,
                .mods = options.pointer_mods,
                .clicks = std.math.clamp(button_event.clicks, 1, 3),
            } });
        },
        c.SDL_EVENT_MOUSE_MOTION => {
            const motion = &sdl_event.motion;
            const next: ymui.metrics.Point = .{ .x = motion.x, .y = motion.y };
            const button = held_button(motion.state);
            if (options.motion_filter) |filter| {
                const prev = if (options.pointer) |p| p.* else next;
                if (options.pointer) |p| p.* = next;
                if (!motion_should_enqueue(filter, prev, next, button, options.pointer_mods)) {
                    return .none;
                }
            } else if (options.pointer) |p| {
                p.* = next;
            }
            try list.append_motion(gpa, .{
                .position = next,
                .mods = options.pointer_mods,
                .button = button,
            });
        },
        c.SDL_EVENT_MOUSE_WHEEL => {
            const item = wheel(&sdl_event.wheel, options.pointer_mods);
            if (options.pointer) |p| p.* = item.position;
            try list.append_wheel(gpa, item);
        },
        c.SDL_EVENT_PINCH_UPDATE => {
            const scale = sdl_event.pinch.scale;
            if (!std.math.isFinite(scale) or scale <= 0) return .none;
            const pos: ymui.metrics.Point = if (options.pointer) |p| p.* else .{ .x = 0, .y = 0 };
            try list.append_pinch(gpa, .{
                .position = pos,
                .mods = options.pointer_mods,
                .scale = scale,
            });
        },
        c.SDL_EVENT_PINCH_BEGIN, c.SDL_EVENT_PINCH_END => {},
        else => {},
    }
    return .none;
}
/// SDL's wheel is positive away from the user; ymui's is positive down. A trackpad gives
/// fractions of a line, and the scroll area keeps the rest of a row (ymui `scroll`).
fn wheel(sdl_wheel: *const c.SDL_MouseWheelEvent, mods: Modifiers) event.Wheel {
    const flip: f32 = if (sdl_wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED) -1 else 1;
    return .{
        .position = .{ .x = sdl_wheel.mouse_x, .y = sdl_wheel.mouse_y },
        .mods = mods,
        .delta = .{ .x = sdl_wheel.x * flip, .y = -sdl_wheel.y * flip },
    };
}

fn key_down(
    list: *EventList,
    gpa: std.mem.Allocator,
    key_event: *const c.SDL_KeyboardEvent,
    options: Options,
) event.Error!Outcome {
    const mods = modifiers(key_event.mod);
    var key: event.Key = .{
        .code = .codepoint,
        .mods = mods,
        .action = if (key_event.repeat) .repeat else .press,
    };
    if (key_code(key_event.key)) |code| {
        key.code = code;
    } else if (key_codepoint(key_event.key)) |codepoint| {
        key.codepoint = codepoint;
    } else return .none;
    if (options.emacs_keys and key.code == .codepoint and mods.eql(.{ .ctrl = true })) {
        if (emacs_key(key.codepoint)) |code| key = .{ .code = code, .action = key.action };
    }
    if (is_paste(key, options)) return .paste;
    try list.append(gpa, .{ .key = key });
    return .none;
}

/// The text joins the key just before it when that key types and has no text yet; else it is
/// a key of its own, with its first codepoint.
fn text_input(list: *EventList, gpa: std.mem.Allocator, text: []const u8) event.Error!void {
    const kept = paint.utf8_prefix(text, TEXT_BYTES_MAX);
    if (kept.len == 0) return;
    const span = try list.append_text(gpa, kept);
    const items = list.events.items;
    if (items.len > 0) {
        const last = &items[items.len - 1];
        if (last.data == .key) {
            const key = &last.data.key;
            const plain = !key.mods.ctrl and !key.mods.super;
            if (key.code == .codepoint and key.text.len == 0 and plain) {
                key.text = span;
                return;
            }
        }
    }
    try list.append(
        gpa,
        .{ .key = .{ .code = .codepoint, .codepoint = first_codepoint(kept), .text = span } },
    );
}

/// Never shorten a drop: a prefix could name a different file.
fn drop_file(
    list: *EventList,
    gpa: std.mem.Allocator,
    drop: *const c.SDL_DropEvent,
) event.Error!void {
    if (drop.data == null) return;
    var len: u32 = 0;
    while (len <= TEXT_BYTES_MAX and drop.data[len] != 0) len += 1;
    if (len == 0 or len > TEXT_BYTES_MAX) return;
    const span = try list.append_text(gpa, drop.data[0..len]);
    const position: ymui.metrics.Point = .{ .x = drop.x, .y = drop.y };
    try list.append(gpa, .{ .drop = .{ .path = span, .position = position } });
}

/// The IME's composition: its text, with the cursor at SDL's start (in codepoints) as a byte
/// offset. An empty text ends the composition (a cancel); the commit is a text input after it.
fn compose(
    list: *EventList,
    gpa: std.mem.Allocator,
    edit: *const c.SDL_TextEditingEvent,
) event.Error!void {
    const text: []const u8 = if (edit.text == null) "" else std.mem.span(edit.text);
    const kept = paint.utf8_prefix(text, TEXT_BYTES_MAX);
    const span = try list.append_text(gpa, kept);
    const range = preedit_range(kept, edit.start, edit.length);
    try list.append(gpa, .{ .compose = .{ .text = span, .cursor = range.start } });
}

/// The cursor (`start`) and the selected part (`start..end`) of a preedit, in bytes on
/// codepoint edges.
pub const PreeditRange = struct { start: u32, end: u32 };

/// SDL counts the preedit's cursor and selection in codepoints (macOS marked text, Windows
/// TSF/IMM, Wayland text-input-v3 and X11 XIM alike). A negative start puts the cursor at the
/// end; a length of zero or less selects nothing. Neither ever cuts a multi-byte codepoint.
pub fn preedit_range(text: []const u8, start: i32, length: i32) PreeditRange {
    assert(text.len <= TEXT_BYTES_MAX);
    const len: u32 = @intCast(text.len);
    if (start < 0) return .{ .start = len, .end = len };
    const first: u32 = @intCast(byte_of_codepoint(text, @intCast(start)));
    if (length <= 0) return .{ .start = first, .end = first };
    const rest: u32 = @intCast(byte_of_codepoint(text[first..], @intCast(length)));
    assert(first + rest <= len);
    return .{ .start = first, .end = first + rest };
}

/// Where the OS input method opens its candidate window (`SDL_SetTextInputArea`): the caret
/// box in SDL window coordinates (logical pixels), kept inside the window, and the cursor's
/// offset from the box's left edge. The box is the caret itself, so the offset is 0.
pub const ImeArea = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    cursor: i32 = 0,
};

/// The IME area of a caret box in a window of `window` logical pixels: at least 1x1, and
/// clamped so the candidate window never opens off the window.
pub fn ime_area(caret: ymui.metrics.Rect, window: ymui.metrics.Size) ImeArea {
    const box = paint.pixel_rect(caret, 1);
    const width = @max(paint.to_pixel(window.width, 1), 1);
    const height = @max(paint.to_pixel(window.height, 1), 1);
    const x = std.math.clamp(box.x, 0, width - 1);
    const y = std.math.clamp(box.y, 0, height - 1);
    const area: ImeArea = .{
        .x = x,
        .y = y,
        .w = std.math.clamp(box.width, 1, width - x),
        .h = std.math.clamp(box.height, 1, height - y),
    };
    assert(area.x + area.w <= width);
    assert(area.y + area.h <= height);
    return area;
}

/// The last IME area sent to the OS. A new one goes out only when it differs: a still caret
/// does not make the input method move its candidate window again each frame.
pub const ImeAreaTracker = struct {
    last: ?ImeArea = null,

    pub const empty: ImeAreaTracker = .{};

    /// True when `area` differs from the last one sent; it becomes the last one.
    pub fn update(tracker: *ImeAreaTracker, area: ImeArea) bool {
        if (tracker.last) |last| {
            if (std.meta.eql(last, area)) return false;
        }
        tracker.last = area;
        return true;
    }

    /// Text input stopped: the next start sends its area again.
    pub fn reset(tracker: *ImeAreaTracker) void {
        tracker.last = null;
    }
};

/// The byte offset of codepoint `index` of `text`; the end when the text is shorter.
pub fn byte_of_codepoint(text: []const u8, index: u32) usize {
    var at: usize = 0;
    var count: u32 = 0;
    // Each step passes at least one byte.
    while (count < index and at < text.len) : (count += 1) {
        const length = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        at = @min(text.len, at + length);
    }
    return at;
}

/// The first codepoint of non-empty `text`; U+FFFD when it is not UTF-8.
fn first_codepoint(text: []const u8) u21 {
    assert(text.len > 0);
    const length = std.unicode.utf8ByteSequenceLength(
        text[0],
    ) catch return std.unicode.replacement_character;
    if (length > text.len) return std.unicode.replacement_character;
    return std.unicode.utf8Decode(text[0..length]) catch std.unicode.replacement_character;
}
