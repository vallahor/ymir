//! Rows 344 and 345. Translate the SDL event into the testing renderer's next app frame.
const std = @import("std");
const c = @import("sdl");
const input = @import("gui").input;
const ymui = @import("ymui");
const App = @import("ymir_app").App;
const Testing = ymui.testing.Testing;
const testing = std.testing;
const gpa = testing.allocator;

fn drop(r: *Testing, at: ymui.metrics.Point, path: [*:0]const u8) ymui.event.Error!void {
    var event = std.mem.zeroes(c.SDL_Event);
    event.type = c.SDL_EVENT_DROP_FILE;
    event.drop.data = path;
    event.drop.x = at.x;
    event.drop.y = at.y;
    _ = try input.translate(&r.script.events, gpa, &event, .{});
}

fn expect_regions(r: *Testing) !void {
    const regions = [_][]const u8{
        "tag=session_0", "tag=main_tab", "Send a prompt to start", "tag=prompt_card", "tag=send",
    };
    for (regions) |region| try testing.expect(std.mem.find(u8, r.recorded(), region) != null);
}

test "composer drop: SDL inserts one quoted local path at the Unicode caret" {
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s", .title = "Drop", .status = .idle }});
    try app.set_current("s");
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var r = Testing.init(gpa, .pixels(.{ .width = 1100, .height = 700 }, 1));
    defer r.deinit();
    _ = try r.settle(ctx, &app);
    const original = "été界";
    try r.write_text(original);
    _ = try r.settle(ctx, &app);
    try expect_regions(&r);
    const inside = try Testing.center_of(ctx, "prompt");
    const outside = try Testing.center_of(ctx, "main_tab");
    // Interleave a caret movement and a drop in one event batch.
    try r.press_key(.left, .{});
    try drop(&r, inside, "/notes/my file.md");
    _ = try r.settle(ctx, &app);
    const left = "été @\"/notes/my file.md\" ";
    const edited = left ++ "界";
    try testing.expectEqualStrings(edited, app.composer.text());
    try testing.expectEqual(left.len, app.composer.caret);
    try testing.expect(!app.mention.visible());
    try testing.expect(std.mem.find(u8, r.recorded(), "/notes/my file.md") != null);
    try expect_regions(&r);
    var long: [input.TEXT_BYTES_MAX + 1:0]u8 = @splat('a');
    long[0] = '/';
    for ([_][*:0]const u8{
        "file://remote/notes.md", "https://example.test/notes.md", "sftp:notes.md",
        "//remote/share/file",    "/pictures/photo.PNG",           &long,
    }) |refused| {
        try drop(&r, inside, refused);
        _ = try r.settle(ctx, &app);
        try testing.expectEqualStrings(edited, app.composer.text());
        try testing.expectEqual(left.len, app.composer.caret);
    }
    try drop(&r, outside, "/notes/outside.md");
    _ = try r.settle(ctx, &app);
    try testing.expectEqualStrings(edited, app.composer.text());
    try testing.expectEqual(left.len, app.composer.caret);
    try expect_regions(&r);
    try r.push(.{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .ctrl = true } } });
    _ = try r.settle(ctx, &app);
    try testing.expectEqualStrings(original, app.composer.text());
    try testing.expectEqual("été".len, app.composer.caret);
}
