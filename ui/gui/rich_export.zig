//! Export of a chat rich block as a PNG file: the window and the headless runner take the
//! frame's request after drawing and save it the same way.

const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");

const App = ymir_app.App;
const Renderer = gui.window.Renderer;
const Image = gui.png.Image;
const rich_view = ymir_app.rich_block_view;
const toasts = ymir_app.toasts;

/// Where an export goes and when its toast starts. `now_ms` is the app's clock, which a
/// headless script can move; `path` holds the saved file's absolute path.
pub const Destination = struct {
    project_folder: []const u8,
    now_ms: u64,
    path: *[toasts.PATH_BYTES_MAX]u8,
};

/// Saves the block of `request` as a PNG under `<project>/.ymir/local/exports/` and shows a
/// toast. Returns the toast text (null: no session is open, so nothing is saved).
pub fn export_block(
    renderer: *Renderer,
    live_ctx: *const ymui.Context,
    app: *App,
    frame: *const ymui.Frame,
    request: rich_view.ExportRequest,
    destination: Destination,
) ?[]const u8 {
    const session = app.current() orelse return null;
    const now_ms = destination.now_ms;
    const saved = save_rich_block(
        renderer,
        live_ctx,
        request,
        frame.bytes(request.source),
        destination.project_folder,
        session,
        destination.path,
    ) catch |err| {
        const message = switch (err) {
            error.ExportsFull => "Cannot export PNG: all 9999 numbers are in use.",
            else => "Cannot export the rich block as PNG.",
        };
        std.log.warn("PNG export failed: {t}", .{err});
        app.toasts.push_error(message, now_ms);
        return message;
    };
    app.toasts.push(.success, saved, now_ms +| toasts.ERROR_MS);
    return saved;
}

fn save_rich_block(
    renderer: *Renderer,
    live_ctx: *const ymui.Context,
    request: rich_view.ExportRequest,
    source: []const u8,
    project_folder: []const u8,
    session: []const u8,
    path: *[toasts.PATH_BYTES_MAX]u8,
) ![]const u8 {
    const gpa = renderer.gpa;
    const io = renderer.io;
    var image = try render_rich_block(renderer, live_ctx.options.theme, request, source);
    defer image.deinit(gpa);

    const sep = std.fs.path.sep_str;
    const folder = try std.mem.print(path, "{s}" ++ sep ++ ".ymir" ++ sep ++ "local" ++ sep ++
        "exports", .{project_folder});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, folder);
    var numbers: rich_view.ExportNumbers = .{};
    var name_buffer: [rich_view.EXPORT_NAME_BYTES_MAX]u8 = undefined;
    for (0..rich_view.EXPORT_NUMBER_MAX) |_| {
        const name = try numbers.next_export_name(session, &name_buffer);
        const suffix = try std.mem.print(path[folder.len..], sep ++ "{s}", .{name});
        const absolute = path[0 .. folder.len + suffix.len];
        const file = cwd.createFile(io, absolute, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists, error.IsDir => continue,
            else => |rest| return rest,
        };
        errdefer cwd.deleteFile(io, absolute) catch |err|
            std.log.warn("Cannot remove incomplete PNG: {t}", .{err});
        defer file.close(io);
        try write_png_file(gpa, io, file, image);
        return absolute;
    }
    return error.ExportsFull;
}

fn render_rich_block(
    renderer: *Renderer,
    theme: ymui.command.Theme,
    request: rich_view.ExportRequest,
    source: []const u8,
) !Image {
    var scratch: std.heap.ArenaAllocator = .init(renderer.gpa);
    defer scratch.deinit();
    const parsed = ymir_app.rich_block.parse(scratch.allocator(), request.info, source);
    if (parsed == .failed) return error.InvalidRichBlock;
    const ctx = try ymui.Context.create(renderer.gpa, .{ .theme = theme, .reduce_motion = true });
    defer ctx.destroy(renderer.gpa);
    var metrics = renderer.metrics();
    metrics.size = request.size;
    const events: ymui.EventList = .empty;
    const layout_frames_max = 8;
    for (0..layout_frames_max) |_| {
        try ymui.context.begin(ctx, .{
            .metrics = metrics,
            .events = &events,
            .measure = .of(renderer),
        });
        _ = rich_view.draw(ctx, @src(), &parsed, .{
            .width = request.size.width,
            .height = request.size.height,
            .source = source,
            .show_toolbar = false,
        }) catch |err| {
            ymui.context.cancel(ctx);
            return err;
        };
        const frame = try ymui.context.end(ctx);
        if (frame.refresh == null) {
            return renderer.capture_png(&frame, request.size, theme.rgba(.raised));
        }
    }
    return error.ExportLayoutUnstable;
}

pub fn write_png_file(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, image: Image) !void {
    var buffer: [64 << 10]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try gui.png.encode(gpa, image, &file_writer.interface);
    try file_writer.interface.flush();
}
