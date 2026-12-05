//! Window options that SDL reads from hints at init.
const std = @import("std");
const gui = @import("gui");
const sdl = @import("sdl");

const testing = std.testing;
const Renderer = gui.window.Renderer;

test "window: the first click on an inactive window reaches the app" {
    // A tiling window manager with focus that follows the mouse (OmniWM) often leaves the
    // window inactive at the click; macOS then only activates it unless the view accepts
    // the first mouse, which SDL answers from this hint.
    var r: Renderer = undefined;
    try r.init(testing.allocator, testing.io, .{ .target = .offscreen, .width = 64, .height = 32 });
    defer r.deinit();
    const value = sdl.SDL_GetHint(sdl.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1", std.mem.span(value));
}
