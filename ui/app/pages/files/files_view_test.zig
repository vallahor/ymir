//! Tests for FileTree hover actions, folder dirty dots, and Opened File Viewer header controls.

const std = @import("std");
const titan = @import("titan");
const Files = @import("files_view.zig");
const DiffView = @import("../diff/diff_view.zig").DiffView;

const testing = std.testing;
const gpa = testing.allocator;
const Error = titan.context.Error;

fn box_of(ctx: *const titan.Context, tag: []const u8) !titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

test "files view: unselected row hover Copy and Open survive press/release and clip long paths" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 300, .height = 400 }, 1));
    defer t.deinit();

    var diff: DiffView = .{ .gpa = gpa };
    defer diff.clear();
    const long_path = "a_very_long_filename_that_should_clip_before_action_buttons_and_status.zig";
    try diff.load(&.{.{
        .path = long_path,
        .status = .modified,
        .add = 2,
        .del = 1,
    }}, "", "");

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{long_path});
    files.selected = null;

    const Screen = struct {
        files: *Files,
        diff: *DiffView,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 300, .{
                .font = 0,
                .focused = true,
                .composer = .none,
                .diff = self.diff,
            });
        }
    };
    var screen: Screen = .{ .files = &files, .diff = &diff };
    _ = try t.settle(ctx, &screen);

    const row_box = try box_of(ctx, "files_path");
    // Hover the unselected row to reveal files_row_copy and files_row_open.
    try t.push(.{ .motion = .{ .position = row_box.center() } });
    _ = try t.settle(ctx, &screen);

    const copy_id = ctx.find_tag("files_row_copy") orelse return error.TagNotFound;
    const copy_box = try box_of(ctx, "files_row_copy");
    const open_box = try box_of(ctx, "files_row_open");
    const status_box = try box_of(ctx, "files_row_status");
    // Long path must clip inside flex_1 wrapper so buttons and status stay within the row.
    const row_right = row_box.x + row_box.width + 0.5;
    try testing.expect(copy_box.x + copy_box.width <= row_right);
    try testing.expect(open_box.x + open_box.width <= row_right);
    try testing.expect(status_box.x + status_box.width <= row_right);

    // Press Copy on the unselected row, draw a frame while captured, then release.
    try t.push(.{ .mouse = .{
        .position = copy_box.center(),
        .button = .left,
        .action = .press,
    } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(copy_id, ctx.capture);
    // Button must stay mounted while captured so release completes the click.
    try testing.expect(ctx.find_tag("files_row_copy") != null);
    try t.push(.{ .mouse = .{
        .position = copy_box.center(),
        .button = .left,
        .action = .release,
    } });
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(titan.Id.none, ctx.capture);
    try testing.expect(files.copied_path != null);
    try testing.expect(files.open_path() == null);

    // Now press & release Open on the still-unselected row.
    try t.push(.{ .motion = .{ .position = open_box.center() } });
    _ = try t.settle(ctx, &screen);
    const open_box2 = try box_of(ctx, "files_row_open");
    try t.push(.{ .mouse = .{
        .position = open_box2.center(),
        .button = .left,
        .action = .press,
    } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(ctx.find_tag("files_row_open") != null);
    try t.push(.{ .mouse = .{
        .position = open_box2.center(),
        .button = .left,
        .action = .release,
    } });
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(titan.Id.none, ctx.capture);
    try testing.expect(files.open_path() != null);
}

test "files view: folder dirty dot renders centered inside folder row bounds" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 360, .height = 300 }, 1));
    defer t.deinit();

    var diff: DiffView = .{ .gpa = gpa };
    defer diff.clear();
    try diff.load(&.{.{
        .path = "src/main.zig",
        .status = .modified,
        .add = 1,
        .del = 0,
    }}, "", "");

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"src/main.zig"});

    const Screen = struct {
        files: *Files,
        diff: *DiffView,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 360, .{
                .font = 0,
                .focused = true,
                .composer = .none,
                .diff = self.diff,
            });
        }
    };
    var screen: Screen = .{ .files = &files, .diff = &diff };
    _ = try t.settle(ctx, &screen);

    const folder_box = try box_of(ctx, "files_folder");
    const dot_box = try box_of(ctx, "files_folder_dirty");
    // Dot sits inside folder_row with right padding and vertically centered.
    try testing.expect(dot_box.x >= folder_box.x);
    try testing.expect(dot_box.x + dot_box.width < folder_box.x + folder_box.width);
    const folder_mid = folder_box.y + folder_box.height / 2;
    const dot_mid = dot_box.y + dot_box.height / 2;
    try testing.expect(@abs(folder_mid - dot_mid) <= 1.5);
}

test "files view: viewer header file_find_toggle and file_back control find and close" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"src/main.zig"});
    try testing.expect(files.open(.{ .path = "src/main.zig" }));
    const src = "const a = 1;\nconst b = 2;\n";
    try files.receive_source(gpa, src, src.len, &.{});

    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 600, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    try testing.expect(!files.find.shown);

    try t.click_tag(ctx, "file_find_toggle");
    _ = try t.settle(ctx, &screen);
    try testing.expect(files.find.shown);

    try t.click_tag(ctx, "file_find_toggle");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!files.find.shown);

    try t.click_tag(ctx, "file_back");
    _ = try t.settle(ctx, &screen);
    try testing.expect(files.open_path() == null);
}
