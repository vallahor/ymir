//! Tests for attachment drop/paste/pick, validation, mentions, steer attachment recovery
//! and `turn/start` image payload preparation.
const std = @import("std");
const app_file = @import("../../../app.zig");
const composer_file = @import("composer.zig");
const Images = @import("../../../services/Images.zig");
const queue_file = @import("queue.zig");
const stb = @import("stb_png");

const testing = std.testing;
const App = app_file.App;
const Composer = composer_file.Composer;
const Queue = queue_file.Queue;

const PNG_1X1 = "\x89PNG\r\n\x1a\n" ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
    "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef" ++
    "\x00\x00\x00\x00IEND\xaeB`\x82";

const JPEG_HDR = "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00";

// reference: src/gui/app_attach.odin:169
test "attach: parse_file_path and drop_path recognize file URIs and local paths" {
    const io = testing.io;
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;

    try testing.expectEqualStrings(
        "/tmp/my shot.png",
        Images.parse_file_path(&buf, "file:///tmp/my%20shot.png").?,
    );
    try testing.expectEqualStrings(
        "/tmp/a.png",
        Images.parse_file_path(&buf, "file://localhost/tmp/a.png").?,
    );
    try testing.expectEqualStrings(
        "/abs/path.txt",
        Images.parse_file_path(&buf, "  /abs/path.txt \n").?,
    );
    try testing.expectEqual(@as(?[]const u8, null), Images.parse_file_path(&buf, "relative/a.png"));
    try testing.expectEqual(
        @as(?[]const u8, null),
        Images.parse_file_path(&buf, "https://a/b.png"),
    );

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real.png", .data = PNG_1X1 });
    const abs = try tmp.dir.realPathFileAlloc(io, "real.png", gpa);
    defer gpa.free(abs);

    try testing.expectEqualStrings(abs, Images.drop_path(io, &buf, abs).?);
    try testing.expectEqual(
        @as(?[]const u8, null),
        Images.drop_path(io, &buf, "/definitely-missing-ymir-file.png"),
    );
}

// reference: src/attach/attach_test.odin:1
test "attach: format_mention relativizes project paths and quotes special names" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "@src/main.zig ",
        Images.format_mention(&buf, "/repo/src/main.zig", "/repo", false).?,
    );
    try testing.expectEqualStrings(
        "@\"docs/my file.md\" ",
        Images.format_mention(&buf, "/repo/docs/my file.md", "/repo", false).?,
    );
    try testing.expectEqualStrings(
        "@src/gui/ ",
        Images.format_mention(&buf, "/repo/src/gui", "/repo", true).?,
    );
    try testing.expectEqualStrings(
        "@/other/place.txt ",
        Images.format_mention(&buf, "/other/place.txt", "/repo", false).?,
    );
}

// reference: src/attach/attach_test.odin:151
test "attach: has_entry, drop_entry and replace_entry match whole blank-line entries only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const joined = "first\n\nsecond [Image #1]\n\nthird";
    try testing.expect(Images.has_entry(joined, "first"));
    try testing.expect(Images.has_entry(joined, "second [Image #1]"));
    try testing.expect(Images.has_entry(joined, "third"));
    try testing.expect(!Images.has_entry(joined, "second"));

    const dropped = try Images.drop_entry(alloc, joined, "second [Image #1]");
    try testing.expectEqualStrings("first\n\nthird", dropped);

    const replaced = try Images.replace_entry(alloc, joined, "second [Image #1]", "updated");
    try testing.expectEqualStrings("first\n\nupdated\n\nthird", replaced);
}

// reference: src/gui/app_attach.odin:186
test "attach: attach_paths attaches valid images, falls back on misnamed files, reports errors" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "real.png", .data = PNG_1X1 });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake.png", .data = "plain text, not a png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "hello" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const real_png = try tmp.dir.realPathFileAlloc(io, "real.png", gpa);
    defer gpa.free(real_png);
    const fake_png = try tmp.dir.realPathFileAlloc(io, "fake.png", gpa);
    defer gpa.free(fake_png);
    const notes_txt = try tmp.dir.realPathFileAlloc(io, "notes.txt", gpa);
    defer gpa.free(notes_txt);

    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.image_io = io;
    composer.set_project_root(root);

    const paths = [_][]const u8{ real_png, fake_png, notes_txt };
    const added = try composer.attach_paths(gpa, &paths, 100);
    try testing.expectEqual(@as(u32, 3), added);
    try testing.expect(composer.images.has_chip(composer.text()));
    try testing.expect(std.mem.find(u8, composer.text(), "@fake.png") != null);
    try testing.expect(std.mem.find(u8, composer.text(), "@notes.txt") != null);

    // Unreadable image sets reference failure notice.
    const bad = [_][]const u8{"/does-not-exist-ymir/gone.png"};
    const bad_added = try composer.attach_paths(gpa, &bad, 200);
    try testing.expectEqual(@as(u32, 0), bad_added);
    try testing.expectEqualStrings("cannot read gone.png", composer.notice());
}

// reference: src/gui/app_attach.odin:227
test "attach: paste_to_file writes pasted-text.txt under pastes/<ms> and returns @mention" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(state_dir);

    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.image_io = io;
    composer.set_paste_dir(state_dir);

    const mention = (try composer.paste_to_file(gpa, "line 1\nline 2\n", 98765)).?;
    defer gpa.free(mention);
    try testing.expect(std.mem.startsWith(u8, mention, "@"));
    try testing.expect(std.mem.endsWith(u8, mention, "/pastes/98765/pasted-text.txt"));

    const written = try tmp.dir.readFileAlloc(
        io,
        "pastes/98765/pasted-text.txt",
        gpa,
        .limited(1024),
    );
    defer gpa.free(written);
    try testing.expectEqualStrings("line 1\nline 2\n", written);
}

// reference: src/gui/app_attach.odin:48
test "attach: take_chips, take_sent, stash_add and turn/start payload preparation" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var composer: Composer = .{};
    defer composer.deinit(gpa);

    var chip_a: [256]u8 = undefined;
    const tok_a = try composer.images.insert(gpa, &chip_a, .{
        .source = "one.png",
        .data = PNG_1X1,
        .text = "",
        .caret = 0,
    });
    try testing.expect(try composer.insert_at_caret(gpa, tok_a, 10));
    try testing.expect(try composer.insert_at_caret(gpa, "and ", 20));
    var chip_b: [256]u8 = undefined;
    const tok_b = try composer.images.insert(gpa, &chip_b, .{
        .source = "two.jpg",
        .data = JPEG_HDR,
        .text = composer.text(),
        .caret = composer.len,
    });
    try testing.expect(try composer.insert_at_caret(gpa, tok_b, 30));

    // turn/start payload numbers chips and encodes both image payloads.
    const input = try composer.input_for(arena.allocator(), composer.text());
    try testing.expectEqualStrings("[Image #1] and [Image #2]", input.text);
    const imgs = input.images.?;
    try testing.expectEqual(@as(usize, 2), imgs.len);
    try testing.expectEqualStrings("image/png", imgs[0].mime_type);
    try testing.expectEqualStrings("image/jpeg", imgs[1].mime_type);

    // take_chips captures attachments into in_flight; take_sent moves them out; stash_add keeps.
    const captured = composer.take_chips();
    try testing.expectEqual(@as(u8, 2), captured.count);
    const moved = composer.take_sent();
    try testing.expectEqual(@as(u8, 2), moved.count);
    try testing.expectEqual(@as(u8, 0), composer.in_flight.count);
    composer.stash_add(&moved);
    try testing.expectEqual(@as(u8, 2), composer.stash_images.count);
}

// reference: src/gui/app_attach.odin:111
test "attach: steer_accepted, steering_to_rows and restore_steered keep image chips" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var composer: Composer = .{};
    defer composer.deinit(gpa);
    var chip_buf: [256]u8 = undefined;
    const tok = try composer.images.insert(gpa, &chip_buf, .{
        .source = "bug.png",
        .data = PNG_1X1,
        .text = "",
        .caret = 0,
    });
    try testing.expect(try composer.insert_at_caret(gpa, "fix ", 10));
    try testing.expect(try composer.insert_at_caret(gpa, tok, 20));
    const raw_body = try gpa.dupe(u8, composer.text());
    defer gpa.free(raw_body);
    const input = try composer.input_for(arena.allocator(), raw_body);

    var q: Queue = .{};
    defer q.deinit(gpa);
    _ = composer.take_chips_for(raw_body);
    try q.steer_accepted(gpa, input.text, raw_body, composer.take_sent());
    try testing.expectEqual(@as(u32, 1), q.steered_count);

    // restore_steered rewrites the wire entry inside withdrawn text back to its chip token.
    const joined = try std.mem.concat(gpa, u8, &.{ "earlier\n\n", input.text });
    defer gpa.free(joined);
    const restored = try q.restore_steered(gpa, &composer.images, joined);
    defer gpa.free(restored);
    try testing.expect(composer.images.has_chip(restored));
    try testing.expectEqual(@as(u32, 0), q.steered_count);

    // steering_to_rows places unsent steers at the front of the queue with restored chips.
    _ = composer.take_chips_for(raw_body);
    try q.steer_accepted(gpa, input.text, raw_body, composer.take_sent());
    const unsent = [_][]const u8{input.text};
    try q.steering_to_rows(gpa, &composer.images, &unsent);
    try testing.expectEqual(@as(u32, 1), q.count);
    try testing.expect(composer.images.has_chip(q.text(0)));
    q.steered_clear();
    try testing.expectEqual(@as(u32, 0), q.steered_count);
}

// reference: src/gui/app_attach.odin:163
test "attach: attach_blocked blocks drops while dialog, modal or settings is open" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();

    try testing.expect(!app.attach_blocked());
    app.composer.dialog_open = true;
    try testing.expect(app.attach_blocked());
    app.composer.dialog_open = false;

    app.modal_shown = true;
    try testing.expect(app.attach_blocked());
    app.modal_shown = false;

    app.settings_window.shown = true;
    try testing.expect(app.attach_blocked());
    app.settings_window.shown = false;
    try testing.expect(!app.attach_blocked());
}

fn collect_png_bytes(context: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const out: *std.ArrayList(u8) = @ptrCast(@alignCast(context.?));
    if (size <= 0) return;
    const bytes: [*]const u8 = @ptrCast(data.?);
    out.appendSlice(testing.allocator, bytes[0..@intCast(size)]) catch
        @panic("OOM in test PNG encode");
}

test "attach: attach_paths accepts a Retina PNG file over 2 MiB and shrinks it cleanly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const w: c_int = 2800;
    const h: c_int = 1800;
    const pixels = try alloc.alloc(u8, @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4);
    var state: u32 = 0xabcdef01;
    const words = std.mem.bytesAsSlice(u32, pixels);
    for (words, 0..) |*word, i| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        const x = i % @as(usize, @intCast(w));
        const y = i / @as(usize, @intCast(w));
        const r: u8 = @truncate((x / 8) *% 17 +% (state & 0x3f));
        const g: u8 = @truncate((y / 8) *% 23 +% ((state >> 8) & 0x3f));
        const b: u8 = @truncate(((x + y) / 10) *% 13 +% ((state >> 16) & 0x3f));
        word.* = std.mem.readInt(u32, &.{ r, g, b, 255 }, .little);
    }
    var raw_png: std.ArrayList(u8) = .empty;
    defer raw_png.deinit(gpa);
    try testing.expect(stb.stbi_write_png_to_func(
        collect_png_bytes,
        &raw_png,
        w,
        h,
        4,
        pixels.ptr,
        w * 4,
    ) != 0);
    try testing.expect(raw_png.items.len > Images.PROMPT_BYTES_MAX);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Screenshot.png", .data = raw_png.items });
    const shot_path = try tmp.dir.realPathFileAlloc(io, "Screenshot.png", gpa);
    defer gpa.free(shot_path);

    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.image_io = io;

    const paths = [_][]const u8{shot_path};
    const added = try composer.attach_paths(gpa, &paths, 100);
    try testing.expectEqual(@as(u32, 1), added);
    try testing.expectEqualStrings("", composer.notice());
    try testing.expect(composer.images.has_chip(composer.text()));

    const input = try composer.input_for(alloc, composer.text());
    const imgs = input.images orelse return error.ExpectedImages;
    try testing.expectEqual(@as(usize, 1), imgs.len);
    const id = composer.images.image_id(std.mem.trim(u8, composer.text(), " ")).?;
    try testing.expect(composer.images.content(id).len <= Images.PROMPT_BYTES_MAX);
}
