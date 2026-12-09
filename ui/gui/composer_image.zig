//! Resolve composer image previews and queued ImagePipeline loads on the window thread.
const std = @import("std");
const ymir_app = @import("ymir_app");
const App = ymir_app.App;
const Renderer = @import("gui").window.Renderer;
const Timeline = @FieldType(App, "timeline");

const LOADS_PER_FRAME_MAX: u32 = 4;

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

    const timelines = [_]*const Timeline{ &app.timeline, &app.subagent_timeline };
    for (0..LOADS_PER_FRAME_MAX) |_| {
        const read = app.images.read_next(
            app.gpa,
            renderer.io,
            &timelines,
            renderer.now_ms(),
        ) catch |err| {
            std.log.warn("Image load state error: {t}", .{err});
            changed = true;
            break;
        } orelse break;
        changed = true;
        const loaded = switch (read) {
            .ready => |loaded| loaded,
            .completed => continue,
        };
        const src = loaded.src;
        const bytes = loaded.bytes;
        defer app.gpa.free(src);
        defer app.gpa.free(bytes);
        if (renderer.register_image(bytes)) |source| {
            if (renderer.image_size(source)) |size| {
                app.images.complete_load(app.gpa, src, .{ .ready = .{
                    .source = source,
                    .width = @intFromFloat(@max(1, size.width)),
                    .height = @intFromFloat(@max(1, size.height)),
                } }, renderer.now_ms()) catch |err| {
                    std.log.warn("Image cache error: {t}", .{err});
                };
            } else {
                app.images.complete_load(
                    app.gpa,
                    src,
                    .{ .failed = .{ .reason = renderer.images.info(source).?.failed } },
                    renderer.now_ms(),
                ) catch |err| std.log.warn("Image load state error: {t}", .{err});
            }
        } else |_| {
            app.images.complete_load(
                app.gpa,
                src,
                .{ .failed = .{ .retryable = false } },
                renderer.now_ms(),
            ) catch |err| std.log.warn("Image load state error: {t}", .{err});
        }
        changed = true;
    }
    return changed;
}
