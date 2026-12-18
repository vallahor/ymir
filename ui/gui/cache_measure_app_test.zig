//! Count font runs, not frames per second. The uncached pass supplies each frame's baseline.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;
const testing = std.testing;
const Renderer = gui.window.Renderer;
const metrics = ymui.metrics;

const Counts = struct {
    calls: usize = 0,
    input_bytes: usize = 0,
    measured_bytes: usize = 0,
    evictions: usize = 0,
    hits: usize = 0,
    misses: usize = 0,
    bypass: usize = 0,
};

const Probe = struct {
    renderer: *Renderer,
    cached: bool,
    cache: gui.measure_cache.Cache = .{},
    counts: Counts = .{},
    mismatch: bool = false,

    pub fn measure_text(p: *Probe, role: metrics.TextRole, text: []const u8) metrics.Size {
        return p.measure_label(.{ .role = role }, text);
    }

    pub fn measure_label(p: *Probe, label: metrics.LabelType, text: []const u8) metrics.Size {
        const r = p.renderer;
        p.counts.calls += 1;
        p.counts.input_bytes += text.len;
        // The oracle is test overhead, not work charged to the cached path.
        const exact = gui.paint.measure_label(&r.fonts, label, text, r.scale);
        if (!p.cached) {
            p.counts.measured_bytes += text.len;
            return exact;
        }
        const result = p.cache.measure(&r.measure_state, &r.fonts, label, text, r.scale);
        if (!std.meta.eql(exact, result.size)) p.mismatch = true;
        p.counts.evictions += @intFromBool(result.evicted);
        if (result.outcome != .hit) p.counts.measured_bytes += text.len;
        switch (result.outcome) {
            .hit => p.counts.hits += 1,
            .miss => p.counts.misses += 1,
            .bypass => p.counts.bypass += 1,
        }
        return result.size;
    }

    pub fn measure_generation(p: *const Probe) u32 {
        return p.renderer.measure_generation();
    }
};

// Timeline copies event data before the fixed parse scratch goes out of scope.
fn apply(app: *ymir_app.App, json: []const u8) !void {
    var bytes: [64 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&bytes);
    const event = try std.json.parseFromSliceLeaky(wire.Event, scratch.allocator(), json, .{});
    try testing.expectEqual(.applied, try app.timeline.apply(scratch.allocator(), event));
}

const deltas = [_][]const u8{
    \\{"session":"s","type":"item.delta","data":
    \\{"item":"a","field":"text","offset":7,"text":" the"}}
    ,
    \\{"session":"s","type":"item.delta","data":
    \\{"item":"a","field":"text","offset":11,"text":" parser"}}
    ,
    \\{"session":"s","type":"item.delta","data":
    \\{"item":"a","field":"text","offset":18,"text":" again"}}
    ,
};
const SETTLE = 3;
const SCALE_FRAME = 1 + SETTLE + deltas.len;
const FONT_RESET_FRAME = SCALE_FRAME + 1;
const ATLAS_RESET_FRAME = FONT_RESET_FRAME + 1;
const Frames = [ATLAS_RESET_FRAME + 1]Counts;
const Captures = [ATLAS_RESET_FRAME + 1]?gui.png.Image;
const FALLBACK = "⠋界";

fn sequence(cached: bool, captures: *Captures) !Frames {
    const gpa = testing.allocator;
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = .full,
        .width = 1200,
        .height = 720,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    renderer.observing = true;
    var probe: Probe = .{ .renderer = &renderer, .cached = cached };
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s", .title = "Fix the parser", .status = .running }});
    try app.set_current("s");
    app.focus = .composer;
    app.composer.set_text("Please check the parser " ++ FALLBACK);
    try apply(&app,
        \\{"seq":1,"session":"s","type":"turn.started","data":{"id":"t","status":"running"}}
    );
    try apply(&app,
        \\{"seq":2,"session":"s","type":"item.started","data":
        \\{"id":"u","turn":"t","kind":"user_message",
        \\"status":"completed","data":{"text":"Run the tests"}}}
    );
    try apply(&app,
        \\{"seq":3,"session":"s","type":"item.started","data":
        \\{"id":"a","turn":"t","kind":"agent_message","status":"running","data":{"text":"Testing"}}}
    );
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    var frames: Frames = undefined;
    for (&frames, 0..) |*counts, i| {
        if (i > SETTLE and i < SCALE_FRAME) try apply(&app, deltas[i - SETTLE - 1]);
        const generation = renderer.measure_generation();
        if (i == SCALE_FRAME) renderer.scale.ui = 1.25;
        if (i == FONT_RESET_FRAME) renderer.fonts.roles.set(.ui, .{ .face = .mono, .size = 18 });
        const resets = renderer.atlas.resets;
        const evictions = renderer.atlas.page_evictions;
        if (i == ATLAS_RESET_FRAME) {
            // Distinct large masks fill every real atlas page: the least recently used page
            // gives up its entries, and the atlas does not start empty. No font setting changes.
            for (1..128) |width| {
                _ = renderer.atlas.ring(128, @intCast(width));
                if (renderer.atlas.page_evictions != evictions) break;
            }
            try testing.expectEqual(evictions + 1, renderer.atlas.page_evictions);
            try testing.expectEqual(resets, renderer.atlas.resets);
        }
        renderer.sample = .{};
        probe.counts = .{};
        try renderer.begin_frame();
        const font_changed = i == SCALE_FRAME or i == FONT_RESET_FRAME;
        try testing.expectEqual(font_changed, generation != renderer.measure_generation());
        const frame = try ymir_app.frame(&app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(&probe),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        try testing.expect(!probe.mismatch);
        // Verify the growing row reached the frame, not just the timeline model.
        const body = app.timeline.row(1).body;
        try testing.expect(body.len >= "Testing".len);
        const last_space = std.mem.findScalarLast(u8, body, ' ');
        const word = if (last_space) |space| body[space + 1 ..] else body;
        try testing.expect(std.mem.find(u8, frame.text, word) != null);
        try testing.expect(ctx.find_tag("composer_area") != null);
        var texts: usize = 0;
        var icons: usize = 0;
        var has_fallback = false;
        for (frame.commands) |*command| switch (command.kind) {
            .text => |t| {
                texts += 1;
                if (frame.user_data(command)) |data| icons += @intFromBool(data.icon != .none);
                if (std.mem.find(u8, frame.bytes(t.text), FALLBACK) != null) has_fallback = true;
            },
            else => {},
        };
        try testing.expect(has_fallback);
        try testing.expect(icons > 0);
        try renderer.end_frame(&frame);
        var image = try renderer.capture(gpa);
        if (cached) {
            defer image.deinit(gpa);
            const expected = captures[i].?;
            try testing.expectEqual(expected.width, image.width);
            try testing.expectEqual(expected.height, image.height);
            try testing.expectEqualSlices(u8, expected.pixels, image.pixels);
            const calls = renderer.sample.calls;
            std.debug.print("paint[{d}] rgba_equal_bytes={d} text_commands={d} icons={d} " ++
                "texture={d} tint={d} upload_bytes={d} atlas_resets={d} generation={d}\n", .{
                i,
                image.pixels.len,
                texts,
                icons,
                calls.texture,
                calls.tint,
                calls.upload_rgba_bytes,
                renderer.atlas.resets - resets,
                renderer.measure_generation(),
            });
        } else captures[i] = image;
        counts.* = probe.counts;
    }
    try testing.expectEqualStrings("Testing the parser again", app.timeline.row(1).body);
    return frames;
}

test "gui measure cache: count avoided shaped runs in steady and streaming app layout" {
    var captures: Captures = @splat(null);
    defer for (&captures) |*slot| {
        if (slot.*) |*image| image.deinit(testing.allocator);
    };
    const baseline = try sequence(false, &captures);
    const cached = try sequence(true, &captures);
    var steady: usize = 0;
    var stream: usize = 0;
    for (baseline, cached, 0..) |before, after, i| {
        const shaped = after.misses + after.bypass;
        const phase: []const u8 = switch (i) {
            0 => "cold",
            1...SETTLE => "steady",
            SETTLE + 1...SCALE_FRAME - 1 => "stream",
            SCALE_FRAME => "scale",
            FONT_RESET_FRAME => "font_role_change",
            else => "atlas_reset",
        };
        std.debug.print("measure {s}[{d}] uncached={d} hit={d} miss={d} evictions={d} " ++
            "bypass={d} measured_calls={d} baseline_bytes={d} measured_bytes={d}\n", .{
            phase,
            i,
            before.calls,
            after.hits,
            after.misses,
            after.evictions,
            after.bypass,
            shaped,
            before.measured_bytes,
            after.measured_bytes,
        });
        try testing.expectEqual(before.calls, after.calls);
        try testing.expectEqual(before.calls, shaped + after.hits);
        try testing.expectEqual(before.input_bytes, after.input_bytes);
        try testing.expect(after.evictions <= after.misses);
        if (i == 0 or i >= SCALE_FRAME) continue;
        try testing.expect(after.measured_bytes < before.measured_bytes);
        try testing.expect(after.hits > 0);
        if (i <= SETTLE) steady += after.hits else stream += after.hits;
    }
    std.debug.print("measure: avoided {d} steady and {d} streaming run measurements\n", .{
        steady, stream,
    });
}
