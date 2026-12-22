//! The unified title bar on macOS: the content goes under a transparent title bar without its
//! title, and the window buttons float over the top strip of the app. A press on an empty part of
//! the strip drags the window: the frame names those parts (`Extras.drag`) and SDL's hit test
//! (`Renderer`) answers "draggable" there. Elsewhere the system's frame stays.
//!
//! The buttons are moved to the strip's middle. AppKit lays the title bar out again on each frame
//! change (live resize too) and puts them back, so an SDL event watch moves them again on each
//! window event; the watch runs inside the Cocoa resize callback, before anything is drawn.
//! Behavior: src/platform/gui/titlebar_darwin.odin and src/gui/app_titlebar.odin (a0301b53d).

const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");

/// The title bar can be unified on this target.
pub const supported = builtin.os.tag == .macos;

/// Points of free space right of the zoom button.
pub const LIGHTS_MARGIN = 12;
/// The close button's left edge, in points.
const LIGHTS_X = 14;
/// The middle of the app's title strip from the window's top, in points: the frame gap (2) and
/// half the strip (30), `ui/app/layouts/shell/frame_layout.zig` Sizes.PIXELS at the ui scale 1.
const STRIP_MIDDLE_Y = 2 + 30 / 2;

/// NSWindowStyleMaskFullSizeContentView.
const FULL_SIZE_CONTENT_VIEW: c_ulong = 1 << 15;
/// NSWindowTitleHidden.
const TITLE_HIDDEN: c_long = 1;
/// NSWindowZoomButton: the right of the three buttons.
const ZOOM_BUTTON: c_ulong = 2;

const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };

const Id = *anyopaque;
const Sel = *anyopaque;

extern fn sel_registerName([*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn objc_msgSend_stret() void;
extern fn object_getClass(Id) ?*anyopaque;
extern fn class_replaceMethod(*anyopaque, Sel, *const anyopaque, [*:0]const u8) ?*anyopaque;

/// `objc_msgSend` with the types of one method: the C ABI of the call is the method's.
fn send(comptime Fn: type) *const Fn {
    return @ptrCast(&objc_msgSend);
}

fn send_id(target: Id, name: [*:0]const u8) ?Id {
    return send(fn (Id, Sel) callconv(.c) ?Id)(target, sel_registerName(name));
}

fn send_bool(target: Id, name: [*:0]const u8) bool {
    return send(fn (Id, Sel) callconv(.c) u8)(target, sel_registerName(name)) != 0;
}

fn button(window: Id, index: c_ulong) ?Id {
    const sel = sel_registerName("standardWindowButton:");
    return send(fn (Id, Sel, c_ulong) callconv(.c) ?Id)(window, sel, index);
}

fn frame_of(view: Id) Rect {
    const sel = sel_registerName("frame");
    // x86_64 returns a struct of 32 bytes through memory; aarch64 in registers.
    if (builtin.cpu.arch == .x86_64) {
        var rect: Rect = undefined;
        @as(*const fn (*Rect, Id, Sel) callconv(.c) void, @ptrCast(&objc_msgSend_stret))(
            &rect,
            view,
            sel,
        );
        return rect;
    }
    return send(fn (Id, Sel) callconv(.c) Rect)(view, sel);
}

fn ns_window(window: *c.SDL_Window) ?Id {
    const props = c.SDL_GetWindowProperties(window);
    return c.SDL_GetPointerProperty(props, c.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null);
}

/// Puts the content under a transparent title bar and the buttons over the strip. False: not a
/// Cocoa window or no buttons; the window keeps its normal title bar.
pub fn unify(window: *c.SDL_Window) bool {
    if (!supported) return false;
    const native = ns_window(window) orelse return false;
    const view = send_id(native, "contentView") orelse return false;
    if (button(native, ZOOM_BUTTON) == null) return false;
    apply(native);
    // SDL's view answers YES to mouseDownCanMoveWindow and keeps movableByWindowBackground NO
    // outside its drag areas. Under a full-size title bar AppKit would then drag the window
    // from the whole title bar band, the strip's buttons too. The answer follows SDL's hit test.
    const class = object_getClass(view) orelse return false;
    _ = class_replaceMethod(class, sel_registerName("mouseDownCanMoveWindow"), &can_move, "B@:");
    c.SDL_RemoveEventWatch(watch, null);
    if (!c.SDL_AddEventWatch(watch, null)) return false;
    return true;
}

/// Ends the event watch of `unify`.
pub fn stop() void {
    if (supported) c.SDL_RemoveEventWatch(watch, null);
}

/// The right edge of the zoom button in window points; 0 without the buttons.
pub fn lights_end(window: *c.SDL_Window) f32 {
    if (!supported) return 0;
    const native = ns_window(window) orelse return 0;
    const zoom = button(native, ZOOM_BUTTON) orelse return 0;
    // The title bar view starts at the window's left edge.
    const frame = frame_of(zoom);
    return @floatCast(frame.origin.x + frame.size.width);
}

/// The content under a transparent title bar without its title. Again after fullscreen: SDL
/// sets its own style mask then.
fn apply(native: Id) void {
    const view = send_id(native, "contentView") orelse return;
    // setStyleMask: can reset the view's next responder; SDL restores it the same way.
    const next = send_id(view, "nextResponder");
    const style = send(fn (Id, Sel) callconv(.c) c_ulong)(native, sel_registerName("styleMask"));
    if (style & FULL_SIZE_CONTENT_VIEW == 0) {
        const set_style = send(fn (Id, Sel, c_ulong) callconv(.c) void);
        set_style(native, sel_registerName("setStyleMask:"), style | FULL_SIZE_CONTENT_VIEW);
    }
    if (send_id(view, "nextResponder") != next) {
        const set_next = send(fn (Id, Sel, ?Id) callconv(.c) void);
        set_next(view, sel_registerName("setNextResponder:"), next);
    }
    const set_flag = send(fn (Id, Sel, u8) callconv(.c) void);
    set_flag(native, sel_registerName("setTitlebarAppearsTransparent:"), 1);
    const set_long = send(fn (Id, Sel, c_long) callconv(.c) void);
    set_long(native, sel_registerName("setTitleVisibility:"), TITLE_HIDDEN);
    place(native);
}

/// The three buttons in the middle of the strip, LIGHTS_X from the left, their step kept.
fn place(native: Id) void {
    const first = button(native, 0) orelse return;
    const second = button(native, 1) orelse return;
    const step = frame_of(second).origin.x - frame_of(first).origin.x;
    const set_origin = send(fn (Id, Sel, Point) callconv(.c) void);
    for (0..3) |index| {
        const item = button(native, @intCast(index)) orelse continue;
        const bar = send_id(item, "superview") orelse continue;
        const frame = frame_of(item);
        var y = STRIP_MIDDLE_Y - frame.size.height / 2;
        if (!send_bool(bar, "isFlipped")) y = frame_of(bar).size.height - y - frame.size.height;
        const origin: Point = .{ .x = LIGHTS_X + @as(f64, @floatFromInt(index)) * step, .y = y };
        if (origin.x != frame.origin.x or origin.y != frame.origin.y) {
            set_origin(item, sel_registerName("setFrameOrigin:"), origin);
        }
    }
}

/// Each window event can follow a title bar layout that put the buttons back. The Cocoa backend
/// pushes window events on the main thread, so only they touch AppKit. It keeps no state.
fn watch(_: ?*anyopaque, event: [*c]c.SDL_Event) callconv(.c) bool {
    const kind = event.*.type;
    if (kind < c.SDL_EVENT_WINDOW_FIRST or kind > c.SDL_EVENT_WINDOW_LAST) return true;
    const window = c.SDL_GetWindowFromID(event.*.window.windowID) orelse return true;
    // In fullscreen AppKit shows its own title bar on hover.
    if (c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_FULLSCREEN != 0) return true;
    const native = ns_window(window) orelse return true;
    if (kind == c.SDL_EVENT_WINDOW_LEAVE_FULLSCREEN) apply(native) else place(native);
    return true;
}

/// mouseDownCanMoveWindow: YES only while SDL's hit test has made the window movable (the
/// pointer is over a drag rectangle).
fn can_move(self: Id, _: Sel) callconv(.c) u8 {
    const native = send_id(self, "window") orelse return 0;
    return @intFromBool(send_bool(native, "isMovableByWindowBackground"));
}
