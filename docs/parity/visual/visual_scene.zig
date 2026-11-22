//! Replay the frozen inputs through a candidate's app.
//! Never draw a substitute for a missing widget.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const App = @import("ymir_app").App;
const Driver = ymui.testing.Driver(gui.window.Renderer);
const tags = [_][]const u8{
    "center_card",
    "composer",
    "composer_area",
    "prompt_card",
    "prompt",
    "composer_footer",
    "attach",
    "model",
    "access",
    "mic",
    "send",
    "menu",
    "menu_body",
    "menu_selected",
};

fn caption_box(frame: ymui.Frame, prefix: []const u8) ?ymui.metrics.Rect {
    for (frame.commands) |item| switch (item.kind) {
        .text => |payload| if (std.mem.startsWith(u8, frame.bytes(payload.text), prefix))
            return item.box,
        else => {},
    };
    return null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2 and args.len != 3) return error.ExpectedOutputDirectory;
    const density: u8 = if (args.len == 3) try std.fmt.parseInt(u8, args[2], 10) else 2;
    if (density != 1 and density != 2) return error.InvalidDensity;
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer dir.close(init.io);
    var app = App.init(init.gpa);
    defer app.deinit();
    try @import("scene.zig").load(&app, arena);
    var driver: Driver = .{
        .inner = undefined,
        .script = .{ .gpa = init.gpa },
        .clock_ms = 1000,
        .frame_ms = 0,
    };
    try driver.inner.init(init.gpa, init.io, .{
        .width = 1400,
        .height = 900,
        .density = density,
        .target = .offscreen,
    });
    defer driver.inner.deinit();
    defer driver.script.deinit();
    const ctx = try ymui.Context.create(init.gpa, .{ .reduce_motion = true });
    defer ctx.destroy(init.gpa);
    _ = try driver.settle(ctx, &app);
    var frame = try ymui.renderer.run_frame(ctx, &driver, &app);
    const work = caption_box(frame, "Show Work");
    if (work) |box| {
        try driver.script.click(box.center());
        _ = try driver.settle(ctx, &app);
        frame = try ymui.renderer.run_frame(ctx, &driver, &app);
        if (caption_box(frame, "Hide Work") == null) return error.WorkDidNotExpand;
    }
    if (app.composer.text().len != 0) return error.DraftAlreadySet;
    try driver.script.click_tag(ctx, "prompt");
    _ = try driver.settle(ctx, &app);
    try driver.script.type_char('/');
    _ = try driver.settle(ctx, &app);
    frame = try ymui.renderer.run_frame(ctx, &driver, &app);
    if (app.focus != .composer or !std.mem.eql(u8, app.composer.text(), "/"))
        return error.BadInputState;
    if (!app.menu.visible(&app.palette, &app.status) or app.menu.cursor != 0)
        return error.BadMenuState;
    if (app.diff.count != 2 or !app.diff.files[0].open or !app.diff.files[1].open)
        return error.BadDiffState;
    if (app.toasts.count != 0) return error.UnexpectedToast;

    var trace: std.Io.Writer.Allocating = .init(arena);
    try trace.writer.print("clock_ms={d} density={d} theme={t} work_press={f} " ++
        "focus={t} typed=/ cursor={d} diff_open=2 toasts=0 " ++
        "timeline_cursor={?d} timeline_shift={d}\n", .{
        driver.clock_ms, density,         app.status.theme(), std.json.fmt(work, .{}),
        app.focus,       app.menu.cursor, app.view.cursor,    app.view.shift,
    });
    try ymui.testing.record(&frame, &trace.writer);
    try dir.writeFile(init.io, .{ .sub_path = "trace.txt", .data = trace.written() });
    var geometry: std.Io.Writer.Allocating = .init(arena);
    try geometry.writer.writeAll("{\n");
    for (tags, 0..) |tag, i| {
        const rect = if (ctx.find_tag(tag)) |id| ctx.box_of(id) else null;
        try geometry.writer.print("  \"{s}\": {f}{s}\n", .{
            tag,
            std.json.fmt(rect, .{}),
            if (i + 1 == tags.len) "" else ",",
        });
    }
    try geometry.writer.writeAll("}\n");
    try dir.writeFile(init.io, .{ .sub_path = "boxes.json", .data = geometry.written() });
    var image = try driver.inner.capture(init.gpa);
    defer image.deinit(init.gpa);
    if (image.width != 1400 * @as(u32, density) or image.height != 900 * @as(u32, density))
        return error.WrongPixelSize;
    const png = try dir.createFile(init.io, "frame.png", .{});
    defer png.close(init.io);
    var buffer: [64 << 10]u8 = undefined;
    var writer = png.writer(init.io, &buffer);
    try gui.png.encode(init.gpa, image, &writer.interface);
    try writer.interface.flush();
}
