//! Resolve the selected composer image on the window thread.
const std = @import("std");
const App = @import("ymir_app").App;
const Renderer = @import("gui").window.Renderer;

pub fn open(app: *App, renderer: *Renderer) bool {
    const preview = &app.composer.image_preview;
    const attachment = preview.request orelse return false;
    preview.request = null;
    preview.active = attachment;
    const pixels = &preview.pixels[@backingInt(attachment)];
    if (pixels.* == null) {
        if (renderer.register_image(app.composer.images.content(attachment))) |source| {
            if (renderer.image_size(source)) |size| pixels.* = .{ .source = source, .size = size };
        } else |err| {
            std.log.warn("Could not preview image: {t}", .{err});
        }
    }
    app.show_image();
    return true;
}
