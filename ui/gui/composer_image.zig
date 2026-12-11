//! Resolve the composer's image preview on the window thread: the user opened it, and its
//! bytes are in memory. Queued ImagePipeline loads run in `ImageJobs`.
const std = @import("std");
const ymir_app = @import("ymir_app");
const App = ymir_app.App;
const Renderer = @import("gui").window.Renderer;

pub fn open(app: *App, renderer: *Renderer) bool {
    var changed = false;
    const preview = &app.composer.image_preview;
    if (preview.request) |attachment| {
        preview.request = null;
        preview.active = attachment;
        const raw = app.composer.images.content(attachment);
        const pixels = &preview.pixels[@backingInt(attachment)];
        if (pixels.* == null) {
            if (renderer.register_image(raw)) |source| {
                if (renderer.image_size(source)) |size| {
                    pixels.* = .{ .source = source, .size = size };
                }
            } else |err| {
                std.log.warn("Could not preview image: {t}", .{err});
            }
        }
        var key_buf: [24]u8 = undefined;
        if (app.images.mem_src(app.gpa, raw, null, &key_buf)) |src| {
            app.images.panel_open(app.gpa, src, null, 0) catch |err| {
                std.log.warn("Could not open image tab: {t}", .{err});
            };
            if (pixels.*) |display| {
                app.images.complete_load(app.gpa, src, .{ .ready = .{
                    .source = display.source,
                    .width = @intFromFloat(@max(1, display.size.width)),
                    .height = @intFromFloat(@max(1, display.size.height)),
                } }, renderer.now_ms()) catch |err| {
                    std.log.warn("Could not cache image tab: {t}", .{err});
                };
            }
        } else |err| {
            std.log.warn("Could not store memory image: {t}", .{err});
        }
        app.show_image();
        changed = true;
    }
    return changed;
}
