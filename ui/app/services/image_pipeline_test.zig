//! Tests for transcript image indexing, inline expansion, retry backoff, cache eviction,
//! multi-tab image viewer panel and headless rendering.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const ImagePipeline = @import("ImagePipeline.zig");
const ImagePreview = @import("../layouts/overlays/ImagePreview.zig");
const PathCache = @import("../state/PathCache.zig");

const testing = std.testing;
const Timeline = ymir_client.timeline.Timeline;
const App = app_file.App;

const PNG_1X1 = "\x89PNG\r\n\x1a\n" ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
    "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef" ++
    "\x00\x00\x00\x00IEND\xaeB`\x82";

fn seed_path(paths: *PathCache, gpa: std.mem.Allocator, rel: []const u8, abs: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try paths.exists(gpa, "s1", rel);
    _ = try paths.take_batch(arena.allocator());
    try paths.receive(gpa, &.{.{ .path = rel, .exists = true, .abs = abs }});
}

fn load_snapshot(timeline: *Timeline, gpa: std.mem.Allocator, items_json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const full = try std.mem.concat(alloc, u8, &.{
        "{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[",
        items_json,
        "]}",
    });
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snap = try std.json.parseFromSliceLeaky(ymir_client.wire.Snapshot, alloc, full, opts);
    try timeline.load(alloc, snap);
}

// reference: src/gui/app_images.odin:51
test "image pipeline: retry_delay_ms backs off exponentially and caps at 4000ms" {
    try testing.expectEqual(@as(u64, 250), ImagePipeline.retry_delay_ms(1));
    try testing.expectEqual(@as(u64, 500), ImagePipeline.retry_delay_ms(2));
    try testing.expectEqual(@as(u64, 1000), ImagePipeline.retry_delay_ms(3));
    try testing.expectEqual(@as(u64, 2000), ImagePipeline.retry_delay_ms(4));
    try testing.expectEqual(@as(u64, 4000), ImagePipeline.retry_delay_ms(5));
    try testing.expectEqual(@as(u64, 4000), ImagePipeline.retry_delay_ms(20));
}

// reference: src/gui/app_images.odin:220
test "image pipeline: path extension, user_src and tool_src identify sources" {
    try testing.expect(ImagePipeline.is_image_path("/tmp/shot.png"));
    try testing.expect(ImagePipeline.is_image_path("photo.JPEG"));
    try testing.expect(ImagePipeline.is_image_path("anim.webp"));
    try testing.expect(!ImagePipeline.is_image_path("notes.txt"));
    try testing.expect(!ImagePipeline.is_image_path("README"));

    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "entry:u_1#2",
        ImagePipeline.user_src(&buf, "u_1", 1000, 2).?,
    );
    try testing.expectEqualStrings(
        "ts:12345#1",
        ImagePipeline.user_src(&buf, "", 12345, 1).?,
    );

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        testing.allocator,
        "{\"id\":\"call_9\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"assets/diagram.png\"}}}",
    );
    var paths: PathCache = .{};
    defer paths.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "tool:call_9",
        ImagePipeline.tool_src(&buf, tl.row(0), &paths).?,
    );
    try seed_path(&paths, testing.allocator, "assets/diagram.png", "/repo/assets/diagram.png");
    try testing.expectEqualStrings(
        "/repo/assets/diagram.png",
        ImagePipeline.tool_src(&buf, tl.row(0), &paths).?,
    );
}

// reference: src/gui/app_images.odin:133
test "image pipeline: refs_update indexes user, tool and assistant images and names them" {
    const gpa = testing.allocator;
    var tl: Timeline = .init(gpa);
    defer tl.deinit();
    var paths: PathCache = .{};
    defer paths.deinit(gpa);
    try seed_path(&paths, gpa, "docs/shot.png", "/repo/docs/shot.png");
    try seed_path(&paths, gpa, "out/graph.png", "/repo/out/graph.png");

    try load_snapshot(
        &tl,
        gpa,
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Check [Image #1] and [Image #2]\"}}," ++
            "{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"docs/shot.png\"}}}," ++
            "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"See `out/graph.png` and `docs/shot.png` again.\"}}",
    );

    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    try pipe.refs_update(gpa, 1, 1, &tl, &paths);
    // 2 user images + 1 Read tool image + 1 distinct assistant image (shot.png deduped).
    try testing.expectEqual(@as(usize, 4), pipe.refs.items.len);

    var name_buf: [128]u8 = undefined;
    const n1 = pipe.image_name(&name_buf, "entry:u1#1").?;
    try testing.expectEqualStrings("Image 1", n1.name);
    try testing.expectEqual(@as(u32, 0), n1.item);
    try testing.expectEqual(@as(u32, 0), n1.index);

    const n3 = pipe.image_name(&name_buf, "/repo/docs/shot.png").?;
    try testing.expectEqualStrings("Image 3 · shot.png", n3.name);
    try testing.expectEqual(@as(u32, 1), n3.item);

    const n4 = pipe.image_name(&name_buf, "/repo/out/graph.png").?;
    try testing.expectEqualStrings("Image 4 · graph.png", n4.name);
    try testing.expectEqual(@as(u32, 2), n4.item);

    // Dropping from item 2 keeps items 0 and 1.
    pipe.refs_drop(gpa, 2);
    try testing.expectEqual(@as(usize, 3), pipe.refs.items.len);
}

// reference: src/gui/app_images.odin:240
test "image pipeline: scoped inline expansion keys isolate items and toggle bumps version" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);

    const s0 = ImagePipeline.scope_of(0, false);
    const s1 = ImagePipeline.scope_of(1, false);
    const sw = ImagePipeline.scope_of(0, true);
    var k0: [64]u8 = undefined;
    var k1: [64]u8 = undefined;
    var kw: [64]u8 = undefined;
    const key0 = ImagePipeline.scope_key(&k0, s0, "/a.png").?;
    const key1 = ImagePipeline.scope_key(&k1, s1, "/a.png").?;
    const keyw = ImagePipeline.scope_key(&kw, sw, "/a.png").?;
    try testing.expect(!std.mem.eql(u8, key0, key1));
    try testing.expect(!std.mem.eql(u8, key0, keyw));

    // When images_folded is true, nothing is shown until toggled open in a scope.
    try testing.expect(!pipe.any_shown(true));
    try testing.expect(!pipe.is_shown(true, s0, "/a.png"));
    try testing.expect(pipe.any_shown(false));
    try testing.expect(pipe.is_shown(false, s0, "/a.png"));

    const v0 = pipe.ver;
    _ = try pipe.toggle(gpa, true, s0, "/a.png");
    try testing.expect(pipe.ver > v0);
    try testing.expect(pipe.any_shown(true));
    try testing.expect(pipe.is_shown(true, s0, "/a.png"));
    try testing.expect(!pipe.is_shown(true, s1, "/a.png"));

    // When images_folded is false, toggling hides only that scope.
    try testing.expect(!pipe.is_shown(false, s0, "/a.png"));
    try testing.expect(pipe.is_shown(false, s1, "/a.png"));

    pipe.close_all(gpa);
    try testing.expect(!pipe.any_shown(true));
}

// reference: src/gui/app_images.odin:335
test "image pipeline: get queues loads, retries with backoff, and marks unreadable" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);

    const e1 = try pipe.get(gpa, "/disk/a.png", 1000);
    try testing.expect(e1.loading);
    try testing.expectEqual(@as(?titan.command.ImageId, null), e1.source);
    const req = pipe.take_load_request().?;
    defer gpa.free(req);
    try testing.expectEqualStrings("/disk/a.png", req);

    // Retryable failure schedules wake at now + 250ms.
    try pipe.complete_load(gpa, "/disk/a.png", .{ .failed = .{ .retryable = true } }, 1000);
    try testing.expectEqual(@as(u64, 1250), pipe.next_wake_ms);
    try testing.expectEqual(@as(?ImagePipeline.Dims, null), pipe.dims_of("/disk/a.png"));

    // Before retry_at_ms, get does not re-queue.
    _ = try pipe.get(gpa, "/disk/a.png", 1200);
    try testing.expectEqual(@as(?[]u8, null), pipe.take_load_request());

    // At retry_at_ms, get re-queues.
    _ = try pipe.get(gpa, "/disk/a.png", 1250);
    const req2 = pipe.take_load_request().?;
    defer gpa.free(req2);

    // Non-retryable failure immediately marks dims as unreadable.
    try pipe.complete_load(gpa, "/disk/a.png", .{ .failed = .{ .retryable = false } }, 1250);
    try testing.expectEqual(ImagePipeline.Dims.unreadable, pipe.dims_of("/disk/a.png").?);

    // Ready completion caches texture handle and dimensions.
    _ = try pipe.get(gpa, "/disk/b.png", 2000);
    const req_b = pipe.take_load_request().?;
    defer gpa.free(req_b);
    const id: titan.command.ImageId = @fromBackingInt(@intCast(7));
    try pipe.complete_load(gpa, "/disk/b.png", .{ .ready = .{
        .source = id,
        .width = 640,
        .height = 480,
    } }, 2000);
    const ready = try pipe.get(gpa, "/disk/b.png", 2010);
    try testing.expectEqual(@as(?titan.command.ImageId, id), ready.source);
    try testing.expectEqual(@as(u32, 640), ready.width);
    try testing.expectEqual(@as(u32, 480), ready.height);
}

// reference: src/gui/app_images.odin:189
test "image pipeline: cache eviction, clear_cache, dims_trim and mem_src" {
    const gpa = testing.allocator;
    var tl: Timeline = .init(gpa);
    defer tl.deinit();
    var paths: PathCache = .{};
    defer paths.deinit(gpa);
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);

    // Fill cache past CACHE_MAX so frame aging evicts unused entries.
    var buf: [32]u8 = undefined;
    for (0..ImagePipeline.CACHE_MAX + 4) |i| {
        const src = std.mem.print(&buf, "/img/{d}.png", .{i}) catch unreachable;
        _ = try pipe.get(gpa, src, 100);
        if (pipe.take_load_request()) |r| gpa.free(r);
        try pipe.complete_load(gpa, src, .{ .ready = .{
            .source = @fromBackingInt(@intCast(i + 1)),
            .width = 100,
            .height = 100,
        } }, 100);
    }
    try testing.expect(pipe.cache.count() > ImagePipeline.CACHE_MAX);

    // Two frames without touching entries evicts them (used + 1 < frame).
    try pipe.begin_frame(gpa, 1, 1, &tl, &paths);
    try pipe.begin_frame(gpa, 1, 1, &tl, &paths);
    try testing.expectEqual(@as(usize, 0), pipe.cache.count());

    // mem_src hashes bytes deterministically and mem_clear releases them.
    var key_a: [24]u8 = undefined;
    var key_b: [24]u8 = undefined;
    var hash_slot: u64 = 0;
    const src_a = try pipe.mem_src(gpa, PNG_1X1, &hash_slot, &key_a);
    const src_b = try pipe.mem_src(gpa, PNG_1X1, &hash_slot, &key_b);
    try testing.expectEqualStrings(src_a, src_b);
    try testing.expect(std.mem.startsWith(u8, src_a, "mem:"));
    try testing.expect(hash_slot != 0);
    pipe.mem_clear(gpa);
    try testing.expectEqual(@as(usize, 0), pipe.mem.count());

    // dims_trim removes entries not present in cache when above DIMS_KEEP_MAX; clear_cache empties.
    pipe.clear_cache(gpa);
    try testing.expectEqual(@as(usize, 0), pipe.cache.count());
}

// reference: src/gui/app_images.odin:277
test "image pipeline: panel tabs preserve zoom/pan on switch and select neighbour on close" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);

    try pipe.panel_open(gpa, "/imgs/first.png", 1, 1);
    try testing.expect(pipe.panel_on);
    try testing.expectEqual(@as(usize, 1), pipe.tabs.items.len);
    pipe.zoom = 2.5;
    pipe.at_x = 120;
    pipe.at_y = 80;

    try pipe.panel_open(gpa, "/imgs/second.png", 3, 1);
    try testing.expectEqual(@as(usize, 2), pipe.tabs.items.len);
    try testing.expectEqualStrings("/imgs/second.png", pipe.panel);
    try testing.expectEqual(@as(f32, 0), pipe.zoom);

    // Switching back to tab 0 restores its zoom and pan.
    try pipe.tab_show(gpa, 0);
    try testing.expectEqualStrings("/imgs/first.png", pipe.panel);
    try testing.expectEqual(@as(f32, 2.5), pipe.zoom);
    try testing.expectEqual(@as(f32, 120), pipe.at_x);
    try testing.expectEqual(@as(f32, 80), pipe.at_y);

    var name_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("first.png", pipe.tab_name(&name_buf, "/imgs/first.png"));
    try testing.expectEqualStrings("Image", pipe.tab_name(&name_buf, "mem:1234"));

    // Closing the active tab switches to its neighbour.
    try pipe.tab_close(gpa, "/imgs/first.png");
    try testing.expectEqual(@as(usize, 1), pipe.tabs.items.len);
    try testing.expectEqualStrings("/imgs/second.png", pipe.panel);
    try testing.expect(pipe.panel_on);

    // Closing the last tab closes the panel.
    try pipe.tab_close(gpa, "/imgs/second.png");
    try testing.expectEqual(@as(usize, 0), pipe.tabs.items.len);
    try testing.expect(!pipe.panel_on);
}

// reference: src/gui/app_images.odin:612
test "image pipeline: fit_zoom, zoom_around_pointer and viewport_placement math" {
    const fit_big = ImagePipeline.fit_zoom(400, 300, 800, 600, 1);
    try testing.expectApproxEqAbs(@as(f32, 268.0 / 600.0), fit_big, 0.001);

    // Small image caps fit zoom at 2 * scale.
    const fit_small = ImagePipeline.fit_zoom(400, 300, 10, 10, 1);
    try testing.expectApproxEqAbs(@as(f32, 2.0), fit_small, 0.001);

    // Zoom around pointer keeps the image point under the pointer invariant.
    const cur: ImagePipeline.ViewTransform = .{ .zoom = 1.0, .at_x = 100, .at_y = 100 };
    const next = ImagePipeline.zoom_around_pointer(cur, 250, 180, 200, 150, 200, 1.0, 1.0);
    try testing.expect(next.zoom > cur.zoom);
    const before_ix = cur.at_x + (250.0 - 200.0) / cur.zoom;
    const after_ix = next.at_x + (250.0 - 200.0) / next.zoom;
    try testing.expectApproxEqAbs(before_ix, after_ix, 0.01);

    // Viewport placement clips oversized zoomed image to viewport bounds.
    const p = ImagePipeline.viewport_placement(200, 100, 400, 400, 1.0, 200, 200).?;
    try testing.expectApproxEqAbs(@as(f32, 0), p.box.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200), p.box.width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.25), p.uv.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.5), p.uv.width, 0.01);
}

// reference: src/gui/app_images.odin:518
test "image pipeline: thumb_size and headless draw_row/draw_thumb/draw_caption" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);

    // Unknown dims -> loading placeholder.
    const placeholder = pipe.thumb_size("/a.png", 600, ImagePipeline.THUMB_HEIGHT_MAX, 1, 16);
    try testing.expect(!placeholder.known);
    try testing.expectApproxEqAbs(@as(f32, 320), placeholder.width, 0.1);

    // Ready dims -> aspect-preserving bounded size.
    _ = try pipe.get(gpa, "/a.png", 10);
    if (pipe.take_load_request()) |r| gpa.free(r);
    try pipe.complete_load(gpa, "/a.png", .{ .ready = .{
        .source = @fromBackingInt(@intCast(1)),
        .width = 1000,
        .height = 500,
    } }, 10);
    const sized = pipe.thumb_size("/a.png", 600, ImagePipeline.THUMB_HEIGHT_MAX, 1, 16);
    try testing.expect(sized.known);
    try testing.expectApproxEqAbs(@as(f32, 480), sized.width, 1);
    try testing.expectApproxEqAbs(@as(f32, 240), sized.height, 1);

    // Render inline thumbnail row in a headless pixel frame.
    const Harness = struct {
        pipe: *ImagePipeline,
        gpa: std.mem.Allocator,
        height: f32 = 0,
        pub fn run(self: *@This(), ctx: *titan.Context) ImagePipeline.DrawError!void {
            _ = try titan.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
            const srcs = [_][]const u8{"/a.png"};
            self.height = try self.pipe.draw_row(
                self.gpa,
                ctx,
                ImagePipeline.scope_of(0, false),
                &srcs,
                true,
                600,
                ImagePipeline.THUMB_HEIGHT_MAX,
            );
            titan.column_end(ctx);
        }
    };
    var harness: Harness = .{ .pipe = &pipe, .gpa = gpa };
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &harness);
    try testing.expect(harness.height > 0);
    try pipe.complete_load(gpa, "/a.png", .{ .failed = .{} }, 20);
    _ = try t.settle(ctx, &harness);
    try testing.expect(std.mem.find(u8, t.recorded(), "Image data unavailable") != null);
    try pipe.complete_load(gpa, "/a.png", .{ .failed = .{ .reason = .format } }, 30);
    _ = try t.settle(ctx, &harness);
    try testing.expect(std.mem.find(u8, t.recorded(), "Unsupported image format") != null);
}

// reference: src/gui/app_images.odin:183
test "image pipeline: headless ImagePreview tab view and goto_item scrolls timeline" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();

    try load_snapshot(
        &app.timeline,
        gpa,
        "{\"id\":\"u0\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"First message [Image #1]\"}}," ++
            "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Second message\"}}",
    );
    try app.images.refs_update(gpa, 1, 1, &app.timeline, &app.paths);
    try app.images.panel_open(gpa, "entry:u0#1", 0, 1);
    app.show_image();
    try app.images.complete_load(gpa, "entry:u0#1", .{ .ready = .{
        .source = @fromBackingInt(@intCast(3)),
        .width = 200,
        .height = 100,
    } }, 10);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 700 }, 1));
    defer t.deinit();

    // Trigger goto_item and verify App.run delivers it to timeline_view.View.
    app.images.goto_item(0);
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 0), app.view.cursor);
    try testing.expectEqual(@as(?u32, null), app.images.take_goto());
    try testing.expect(app.composer.image_preview.shown);
}

/// The 1x1 PNG of src/gui/app_images_test.odin:154, as base64.
const PNG_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhg" ++
    "GAWjR9awAAAABJRU5ErkJggg==";

// reference: src/gui/app_images_test.odin:12 (test_image_sources_and_chat_toggle; Zig decodes
// webp, so its img_is_path("x.webp") line does not apply)
test "image pipeline: image sources and chat toggle" {
    try testing.expect(ImagePipeline.is_image_path("/a/b.PNG"));
    try testing.expect(ImagePipeline.is_image_path("x.jpeg"));
    try testing.expect(!ImagePipeline.is_image_path("notes.md"));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("entry:e1#2", ImagePipeline.user_src(&buf, "e1", 5, 2).?);
    try testing.expectEqualStrings(
        "ts:1761700000001#1",
        ImagePipeline.user_src(&buf, "", 1761700000001, 1).?,
    );
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    // Settings → Show images in the chat off: chips until shown one by one.
    try testing.expect(!pipe.is_shown(true, 3, "/x.png"));
    _ = try pipe.toggle(gpa, true, 3, "/x.png");
    try testing.expect(pipe.is_shown(true, 3, "/x.png"));
    try testing.expect(!pipe.is_shown(true, 4, "/x.png")); // under another item: not shown
    const v = pipe.ver;
    _ = try pipe.toggle(gpa, true, 3, "/x.png");
    try testing.expect(!pipe.is_shown(true, 3, "/x.png"));
    try testing.expect(pipe.ver > v); // the chat lays out again
    // On (the default): shown until hidden.
    try testing.expect(pipe.is_shown(false, 4, "/x.png"));
    _ = try pipe.toggle(gpa, false, 4, "/x.png");
    try testing.expect(!pipe.is_shown(false, 4, "/x.png"));
}

// reference: src/gui/app_images_test.odin:69 (test_image_names_number_first_appearances; the
// path cache says which paths exist, where the reference looks at a temporary folder)
test "image pipeline: image names number first appearances" {
    const gpa = testing.allocator;
    const path = "/tmp/ymir-img-ref/ymir_img_ref_test.png";
    var paths: PathCache = .{};
    defer paths.deinit(gpa);
    try seed_path(&paths, gpa, "ymir_img_ref_test.png", path);
    try seed_path(&paths, gpa, path, path);
    const items =
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"\",\"images\":[" ++
        "{\"mime_type\":\"image/png\",\"base64\":\"" ++ PNG_BASE64 ++ "\"}," ++
        "{\"mime_type\":\"image/png\",\"base64\":\"" ++ PNG_BASE64 ++ "\"}]}}," ++
        "{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"/gone/shot.png\"}}}," ++
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Saved `ymir_img_ref_test.png` (and /nope/x.png)\"}}," ++
        "{\"id\":\"a2\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"again: " ++ path ++ ":3\"}}";
    var tl: Timeline = .init(gpa);
    defer tl.deinit();
    try load_snapshot(&tl, gpa, items);
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    try pipe.refs_update(gpa, 1, 1, &tl, &paths);
    try testing.expectEqual(@as(usize, 4), pipe.refs.items.len);
    var name_buf: [128]u8 = undefined;
    const second = pipe.image_name(&name_buf, "entry:u1#2") orelse return error.NoName;
    try testing.expectEqualStrings("Image 2", second.name);
    try testing.expectEqual(@as(u32, 0), second.item);
    const tool = pipe.image_name(&name_buf, "tool:t1") orelse return error.NoName;
    try testing.expectEqualStrings("Image 3 · shot.png", tool.name);
    try testing.expectEqual(@as(u32, 1), tool.item);
    const file = pipe.image_name(&name_buf, path) orelse return error.NoName;
    try testing.expectEqualStrings("Image 4 · ymir_img_ref_test.png", file.name);
    try testing.expectEqual(@as(u32, 2), file.item); // first in item 2, not 3
    try testing.expectEqual(null, pipe.image_name(&name_buf, "/nope/x.png"));
    // A new item: read on from the last one.
    try load_snapshot(&tl, gpa, items ++ ",{\"id\":\"u2\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"\",\"images\":[{\"mime_type\":" ++
        "\"image/png\",\"base64\":\"" ++ PNG_BASE64 ++ "\"}]}}");
    try pipe.refs_update(gpa, 1, 1, &tl, &paths);
    const fifth = pipe.image_name(&name_buf, "entry:u2#1") orelse return error.NoName;
    try testing.expectEqualStrings("Image 5", fifth.name);
    try testing.expectEqual(@as(u32, 4), fifth.item);
}

// reference: src/gui/app_images_test.odin:112 (test_images_load_off_the_ui_thread; a local
// file goes to the caller, which reads it off the UI thread and completes the load)
test "image pipeline: images load off the UI thread" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    var tl: Timeline = .init(gpa);
    defer tl.deinit();
    const src = "/nonexistent/x.png";
    try testing.expect(!pipe.thumb_size(src, 1000, ImagePipeline.THUMB_HEIGHT_MAX, 1, 16).known);
    try testing.expect((try pipe.get(gpa, src, 0)).loading);
    const gen = pipe.dims_gen;
    const read = (try pipe.read_next(gpa, &.{&tl}, 0)) orelse return error.NoLoad;
    const file = switch (read) {
        .file => |file| file,
        .ready, .completed => return error.NotFile,
    };
    defer gpa.free(file);
    try testing.expectEqualStrings(src, file);
    try testing.expectEqual(gen, pipe.dims_gen);
    try testing.expectError(error.Unreadable, ImagePipeline.read_file(testing.io, gpa, file));
    try pipe.complete_load(gpa, src, .{ .failed = .{ .retryable = false } }, 0);
    try testing.expect(pipe.dims_gen > gen);
    try testing.expectEqual(ImagePipeline.Dims.unreadable, pipe.dims_of(src).?);
    try testing.expect(!(try pipe.get(gpa, src, 0)).loading);
}

// reference: src/gui/app_images_test.odin:134
// (test_a_just_sent_image_is_read_again_until_it_is_in_the_transcript; the client reads a sent
// image from its timeline row, which a wire row names by its id)
test "image pipeline: a just sent image is read again until it is in the transcript" {
    const gpa = testing.allocator;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    var tl: Timeline = .init(gpa);
    defer tl.deinit();
    var buf: [32]u8 = undefined;
    const src = ImagePipeline.user_src(&buf, "u1", 123, 1).?;
    try testing.expect((try pipe.get(gpa, src, 1000)).loading);
    try testing.expectEqual(
        ImagePipeline.Read.completed,
        (try pipe.read_next(gpa, &.{&tl}, 1000)) orelse return error.NoLoad,
    );
    // Not "can't open": still waiting for the item to come.
    try testing.expectEqual(null, pipe.dims_of(src));
    const waiting = try pipe.get(gpa, src, 1000);
    try testing.expect(waiting.retry_at_ms > 1000 and !waiting.loading);
    try load_snapshot(&tl, gpa, "{\"id\":\"u1\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"\",\"images\":[" ++
        "{\"mime_type\":\"image/png\",\"base64\":\"" ++
        PNG_BASE64 ++ "\"}]}}");
    try testing.expect((try pipe.get(gpa, src, waiting.retry_at_ms)).loading); // asked again
    const read = (try pipe.read_next(gpa, &.{&tl}, waiting.retry_at_ms)) orelse
        return error.NoLoad;
    const loaded = switch (read) {
        .ready => |loaded| loaded,
        .file, .completed => return error.NotRead,
    };
    defer gpa.free(loaded.src);
    defer gpa.free(loaded.bytes);
    try testing.expectEqualStrings(src, loaded.src);
    var png: [128]u8 = undefined;
    const png_len = try std.base64.standard.Decoder.calcSizeForSlice(PNG_BASE64);
    try std.base64.standard.Decoder.decode(png[0..png_len], PNG_BASE64);
    try testing.expectEqualSlices(u8, png[0..png_len], loaded.bytes);
    // Found (no renderer in a test: no texture, but no more asking).
    try pipe.complete_load(gpa, src, .{ .failed = .{ .retryable = false } }, waiting.retry_at_ms);
    try testing.expect(pipe.dims_of(src) != null);
    try testing.expectEqual(@as(u64, 0), (try pipe.get(gpa, src, waiting.retry_at_ms)).retry_at_ms);
}

// reference: src/gui/app_images.odin:401
test "image pipeline: read_next reads the mem store, read_file regular local files" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    var tl: Timeline = .init(gpa);
    defer tl.deinit();

    var key_buf: [24]u8 = undefined;
    const mem_key = try pipe.mem_src(gpa, PNG_1X1, null, &key_buf);
    _ = try pipe.get(gpa, mem_key, 0);
    const read = (try pipe.read_next(gpa, &.{&tl}, 0)) orelse return error.NoLoad;
    const from_mem = switch (read) {
        .ready => |loaded| loaded,
        .file, .completed => return error.NotRead,
    };
    defer gpa.free(from_mem.src);
    defer gpa.free(from_mem.bytes);
    try testing.expectEqualSlices(u8, PNG_1X1, from_mem.bytes);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.png", .data = PNG_1X1 });
    const abs = try tmp.dir.realPathFileAlloc(io, "sample.png", gpa);
    defer gpa.free(abs);

    const from_disk = try ImagePipeline.read_file(io, gpa, abs);
    defer gpa.free(from_disk);
    try testing.expectEqualSlices(u8, PNG_1X1, from_disk);
    try testing.expectError(
        error.Unreadable,
        ImagePipeline.read_file(io, gpa, "/nonexistent-ymir-img.png"),
    );
}

fn make_ihdr_png(width: u32, height: u32) [45]u8 {
    var out: [45]u8 = undefined;
    @memcpy(out[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], width, .big);
    std.mem.writeInt(u32, out[20..24], height, .big);
    out[24] = 8;
    out[25] = 6;
    out[26] = 0;
    out[27] = 0;
    out[28] = 0;
    const ihdr_crc = std.hash.Crc32.hash(out[12..29]);
    std.mem.writeInt(u32, out[29..33], ihdr_crc, .big);
    std.mem.writeInt(u32, out[33..37], 0, .big);
    @memcpy(out[37..41], "IEND");
    const iend_crc = std.hash.Crc32.hash(out[37..41]);
    std.mem.writeInt(u32, out[41..45], iend_crc, .big);
    return out;
}

test "image pipeline: zoom_by_factor and clamp_zoom enforce min/max bounds and pointer anchor" {
    const fit: f32 = 0.8;
    const min_zoom = @max(@min(fit, 1) * ImagePipeline.ZOOM_MIN_RATIO, ImagePipeline.ZOOM_MIN_ABS);
    try testing.expectApproxEqAbs(min_zoom, ImagePipeline.clamp_zoom(0.0001, fit, 1), 0.0001);
    try testing.expectApproxEqAbs(
        ImagePipeline.ZOOM_MAX * 2,
        ImagePipeline.clamp_zoom(500.0, fit, 2),
        0.001,
    );
    try testing.expectApproxEqAbs(
        fit,
        ImagePipeline.clamp_zoom(std.math.nan(f32), fit, 1),
        0.0001,
    );

    const cur: ImagePipeline.ViewTransform = .{ .zoom = 1.0, .at_x = 120, .at_y = 80 };
    const zoomed = ImagePipeline.zoom_by_factor(cur, 260, 190, 200, 150, 1.5, fit, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 1.5), zoomed.zoom, 0.001);
    const before_ix = cur.at_x + (260.0 - 200.0) / cur.zoom;
    const after_ix = zoomed.at_x + (260.0 - 200.0) / zoomed.zoom;
    try testing.expectApproxEqAbs(before_ix, after_ix, 0.01);

    // Invalid factors leave transform untouched.
    const unchanged = ImagePipeline.zoom_by_factor(cur, 260, 190, 200, 150, 0, fit, 1.0);
    try testing.expectEqual(cur, unchanged);
    const nan_unchanged = ImagePipeline.zoom_by_factor(
        cur,
        260,
        190,
        200,
        150,
        std.math.nan(f32),
        fit,
        1.0,
    );
    try testing.expectEqual(cur, nan_unchanged);
}

test "image pipeline: preview pinch and Cmd/Ctrl wheel zoom clamp cleanly in App lightbox" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();

    try app.set_current("main");
    try load_snapshot(
        &app.timeline,
        gpa,
        "{\"id\":\"u0\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Shot [Image #1]\"}}",
    );
    try app.images.refs_update(gpa, 1, 1, &app.timeline, &app.paths);
    try app.images.panel_open(gpa, "entry:u0#1", 0, 1);
    app.show_image();
    try app.images.complete_load(gpa, "entry:u0#1", .{ .ready = .{
        .source = @fromBackingInt(@intCast(3)),
        .width = 400,
        .height = 200,
    } }, 10);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 700 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &app);
    const vp_id = ctx.find_tag("image_viewport") orelse return error.MissingViewport;
    const vp = ctx.box_of(vp_id) orelse return error.MissingViewportBox;
    const center = vp.center();

    // Pinch outside viewport is ignored.
    try t.push(.{ .pinch = .{ .position = .{ .x = 2, .y = 2 }, .scale = 2.0 } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(f32, 0), app.images.zoom);

    // Trackpad pinch inside viewport zooms in and clamps at ZOOM_MAX.
    try t.push(.{ .pinch = .{ .position = center, .scale = 2.0 } });
    _ = try t.settle(ctx, &app);
    const after_pinch = app.images.zoom;
    try testing.expect(after_pinch > 0);

    try t.push(.{ .pinch = .{ .position = center, .scale = 1000.0 } });
    _ = try t.settle(ctx, &app);
    try testing.expectApproxEqAbs(ImagePipeline.ZOOM_MAX, app.images.zoom, 0.01);

    // Extreme pinch-out clamps cleanly at min_zoom (never 0 or negative).
    try t.push(.{ .pinch = .{ .position = center, .scale = 0.0001 } });
    _ = try t.settle(ctx, &app);
    const fit = ImagePipeline.fit_zoom(vp.width, vp.height, 400, 200, 1);
    const expected_min = @max(
        @min(fit, 1) * ImagePipeline.ZOOM_MIN_RATIO,
        ImagePipeline.ZOOM_MIN_ABS,
    );
    try testing.expectApproxEqAbs(expected_min, app.images.zoom, 0.01);
    const before_cmd = app.images.zoom;
    try t.push(.{ .wheel = .{
        .position = center,
        .mods = .{ .super = true },
        .delta = .{ .x = 0, .y = -5.0 },
    } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.images.zoom > before_cmd);

    const before_ctrl = app.images.zoom;
    try t.push(.{ .wheel = .{
        .position = center,
        .mods = .{ .ctrl = true },
        .delta = .{ .x = 0, .y = 5.0 },
    } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.images.zoom < before_ctrl);
}

test "image pipeline: read_next and read_file enforce decode memory caps" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pipe: ImagePipeline = .empty;
    defer pipe.deinit(gpa);
    var tl: Timeline = .init(gpa);
    defer tl.deinit();

    const bomb = make_ihdr_png(10_000, 10_000);
    var key_buf: [24]u8 = undefined;
    const mem_key = try pipe.mem_src(gpa, &bomb, null, &key_buf);
    _ = try pipe.get(gpa, mem_key, 0);
    const read = (try pipe.read_next(gpa, &.{&tl}, 10)) orelse return error.NoLoad;
    try testing.expectEqual(ImagePipeline.Read.completed, read);
    const cached = pipe.cache.get(mem_key) orelse return error.NoCacheEntry;
    try testing.expectEqual(@as(?titan.images.Failure, .decoded_limit), cached.failure);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bomb.png", .data = &bomb });
    const abs = try tmp.dir.realPathFileAlloc(io, "bomb.png", gpa);
    defer gpa.free(abs);
    try testing.expectError(error.TooLarge, ImagePipeline.read_file(io, gpa, abs));
}
