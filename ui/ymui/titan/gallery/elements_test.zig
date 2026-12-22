//! The element API through whole frames: the Chat view, the same record as the begin/end API,
//! listeners, inherited text paint, the scroll view, the store limits and no allocation on
//! the steady path.
//!
//! no reference test: `git grep -n -e "div()" -e "on_click" a0301b53d -- src/` finds no
//! element builder in the reference app; the proof is the record of the begin/end API.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const renderer = @import("ymui").renderer;
const Testing = @import("ymui").testing.Testing;
const Chat = @import("elements_chat.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const div = elements.div;
const text = elements.text;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

fn has(t: *Testing, part: []const u8) bool {
    return std.mem.find(u8, t.recorded(), part) != null;
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: the Chat button adds a message in the frame of the click" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    var chat: Chat = .{};
    const root: elements.Root(Chat) = .{ .view = &chat };
    _ = try t.settle(ctx, root);
    try expect(has(&t, "\"Messages: 0\""));
    try expect(has(&t, "\"Add message\""));
    try t.click_tag(ctx, "add");
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(1, chat.count);
    try expect(has(&t, "\"Messages: 1\""));
    try expect(has(&t, "\"Hello\""));
    _ = try t.settle(ctx, root);
    try t.click_tag(ctx, "add");
    _ = try t.settle(ctx, root);
    try expect_equal(2, chat.count);
    try expect(has(&t, "\"How are you?\""));
}

/// One screen in both APIs: a column with a text and a button.
const Both = struct {
    new_api: bool,

    fn render(both: *Both, window: *Window, cx: *elements.Cx(Both)) Element {
        _ = both;
        _ = window;
        _ = cx;
        return div().flex_col().gap(.sm).p(.sm).border_1().rounded(.round)
            .child(text("Hello"))
            .child(elements.Button.new("save").tag("save").label("Save"));
    }

    pub fn run(both: *Both, ctx: *Context) Error!void {
        if (both.new_api) return elements.mount(ctx, Both, both, render);
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .column,
            .gap = .sm,
            .padding = .sm,
            .border = .thin,
            .radius = .round,
        });
        _ = try element.label(ctx, @src(), "Hello", .{});
        _ = try Button.wide(ctx, @src(), "Save", .{ .tag = "save" });
        element.box_end(ctx);
    }
};

fn record_of(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var both: Both = .{ .new_api = new_api };
    _ = try t.settle(ctx, &both);
    try t.move_to(ctx, "save");
    _ = try t.settle(ctx, &both);
    return gpa.dupe(u8, t.recorded());
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: a screen gives the same record as the begin/end API" {
    for ([_]@import("ymui").metrics.Metrics{ .cells(30, 8), .pixels(.{
        .width = 240,
        .height = 120,
    }, 1) }) |frame_metrics| {
        const old = try record_of(frame_metrics, false);
        defer gpa.free(old);
        const new = try record_of(frame_metrics, true);
        defer gpa.free(new);
        try std.testing.expectEqualStrings(old, new);
    }
}

/// Listeners, inherited paint and the hover refinement.
const Probe = struct {
    hovers: u32 = 0,
    hovered: bool = false,
    keys: u32 = 0,

    const Cx = elements.Cx(Probe);

    fn render(probe: *Probe, window: *Window, cx: *Cx) Element {
        _ = window;
        _ = probe;
        return div().flex_col().text_color(.muted)
            .child(div().id("hot").tag("hot").bg(.surface).hover(.{ .bg = .hover, .text = .accent })
                .on_hover(cx.listener(on_hover)).child(text("hot")))
            .child(div().id("keys").tag("keys").focusable().on_key(cx.listener(on_key))
            .child(text("plain")));
    }

    fn on_hover(probe: *Probe, cx: *Cx) void {
        probe.hovers += 1;
        probe.hovered = cx.event().hover;
    }

    fn on_key(probe: *Probe, cx: *Cx) void {
        _ = cx;
        probe.keys += 1;
    }

    pub fn run(probe: *Probe, ctx: *Context) Error!void {
        return elements.mount(ctx, Probe, probe, render);
    }
};

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: hover and key listeners, inherited text color, hover tokens" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 6));
    defer t.deinit();
    var probe: Probe = .{};
    _ = try t.settle(ctx, &probe);
    try expect(has(&t, "role=ui color=muted \"plain\""));
    try expect(has(&t, "color=surface"));
    try t.move_to(ctx, "hot");
    _ = try t.settle(ctx, &probe);
    try expect_equal(1, probe.hovers);
    try expect(probe.hovered);
    try expect(has(&t, "color=hover"));
    try expect(has(&t, "role=ui color=accent \"hot\""));
    try t.click_tag(ctx, "keys");
    _ = try t.settle(ctx, &probe);
    try t.press_key(.down, .{});
    _ = try t.settle(ctx, &probe);
    try expect_equal(1, probe.keys);
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: the wheel scrolls the Chat list within its content" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 10));
    defer t.deinit();
    var chat: Chat = .{};
    const root: elements.Root(Chat) = .{ .view = &chat };
    _ = try t.settle(ctx, root);
    for (0..12) |_| {
        try t.click_tag(ctx, "add");
        _ = try t.settle(ctx, root);
    }
    const list = ctx.box_of(ctx.find_tag("list").?).?;
    const center = list.center();
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 100 } } });
    _ = try t.settle(ctx, root);
    // The wheel asks for more than the content has: the last row ends at the list's bottom.
    const last_top = try last_text_top(t.recorded(), "\"See you\"");
    try std.testing.expectApproxEqAbs(list.y + list.height, last_top + 1, 0.01);
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = -100 } } });
    _ = try t.settle(ctx, root);
    const first_top = try first_text_top(t.recorded(), "\"Hello\"");
    try std.testing.expectApproxEqAbs(list.y, first_top, 0.01);
}

/// The top of the text record lines that hold `part`: the first or the last one.
fn text_top(recorded: []const u8, part: []const u8, last: bool) error{NotFound}!f32 {
    var result: ?f32 = null;
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        var words = std.mem.tokenizeAny(u8, line["text ".len..], " ,");
        _ = words.next() orelse return error.NotFound;
        const y = words.next() orelse return error.NotFound;
        result = std.fmt.parseFloat(f32, y) catch return error.NotFound;
        if (!last) break;
    }
    return result orelse error.NotFound;
}

fn first_text_top(recorded: []const u8, part: []const u8) error{NotFound}!f32 {
    return text_top(recorded, part, false);
}

fn last_text_top(recorded: []const u8, part: []const u8) error{NotFound}!f32 {
    return text_top(recorded, part, true);
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: a full store fails the mount, not the process" {
    const ctx = try Context.create(gpa, .{ .elements_max = 8 });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 10));
    defer t.deinit();
    var chat: Chat = .{ .count = 8 };
    @memset(&chat.messages, "row");
    const root: elements.Root(Chat) = .{ .view = &chat };
    try std.testing.expectError(error.ElementsFull, t.settle(ctx, root));
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'div()' -e 'children(' a0301b53d -- src/gui` none. Proof: red_equivalence.log.
test "elements: frames after the first allocate nothing" {
    var counting: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = counting.allocator();
    const ctx = try Context.create(counted, .{});
    defer ctx.destroy(counted);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    var chat: Chat = .{};
    const root: elements.Root(Chat) = .{ .view = &chat };
    for (0..3) |_| {
        _ = try t.settle(ctx, root);
        try t.click_tag(ctx, "add");
    }
    _ = try t.settle(ctx, root);
    const before = counting.allocations;
    for (0..3) |_| {
        try t.click_tag(ctx, "add");
        _ = try t.settle(ctx, root);
    }
    try expect_equal(before, counting.allocations);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: cached div replays unchanged subtree and matches uncached output" {
    const Scene = struct {
        use_cache: bool = true,
        key: u64 = 1,
        tick: u32 = 0,

        const Cx = elements.Cx(@This());

        pub fn render(s: *@This(), _: *Window, cx: *Cx) Element {
            var panel = div().flex_col().gap(.xs);
            if (s.use_cache) panel = panel.cached("panel", s.key) else panel = panel.id("panel");
            for (0..4) |i| {
                _ = panel.child(elements.Button.new(switch (i) {
                    0 => "c0",
                    1 => "c1",
                    2 => "c2",
                    else => "c3",
                }).label("item"));
            }
            return div().flex_col().child(cx.fmt("Tick {d}", .{s.tick})).child(panel);
        }
    };

    const full_ctx = try Context.create(gpa, .{});
    defer full_ctx.destroy(gpa);
    var full_t: Testing = .init(gpa, .pixels(.{ .width = 600, .height = 600 }, 1));
    defer full_t.deinit();
    const cached_ctx = try Context.create(gpa, .{});
    defer cached_ctx.destroy(gpa);
    var cached_t: Testing = .init(gpa, .pixels(.{ .width = 600, .height = 600 }, 1));
    defer cached_t.deinit();

    var full_scene: Scene = .{ .use_cache = false };
    var cached_scene: Scene = .{ .use_cache = true };
    const full_root: elements.Root(Scene) = .{ .view = &full_scene };
    const cached_root: elements.Root(Scene) = .{ .view = &cached_scene };

    for (0..3) |step| {
        full_scene.tick = @intCast(step);
        cached_scene.tick = @intCast(step);
        _ = try full_t.settle(full_ctx, full_root);
        _ = try cached_t.settle(cached_ctx, cached_root);
        try std.testing.expectEqualStrings(full_t.recorded(), cached_t.recorded());
    }
    try expect(cached_ctx.views.total.replays >= 2);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: nested child views and view-local cx.notify dirty only the notified view" {
    const Child = struct {
        label: []const u8,
        count: u32 = 0,
        renders: u32 = 0,
        notify_in_render: bool = false,

        const Cx = elements.Cx(@This());

        fn render(c: *@This(), _: *Window, cx: *Cx) Element {
            c.renders += 1;
            if (c.notify_in_render) {
                c.notify_in_render = false;
                cx.notify();
            }
            return div().flex_row().gap(.xs)
                .child(cx.fmt("{s}:{d}", .{ c.label, c.count }))
                .child(elements.Button.new(c.label).tag(c.label).label("inc")
                .on_click(cx.listener(on_click)));
        }

        fn on_click(c: *@This(), cx: *Cx) void {
            c.count += 1;
            cx.notify();
        }
    };

    const Parent = struct {
        a: Child = .{ .label = "child_a" },
        b: Child = .{ .label = "child_b" },

        const Cx = elements.Cx(@This());

        pub fn render(p: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().gap(.sm)
                .child(text("header"))
                .child(elements.view(Child, &p.a, Child.render).cached("va", 1))
                .child(elements.view(Child, &p.b, Child.render).cached("vb", 1));
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    var parent: Parent = .{};
    const root: elements.Root(Parent) = .{ .view = &parent };

    // Frame 0 builds both; Frame 1 replays both without calling render.
    _ = try t.settle(ctx, root);
    const a0 = parent.a.renders;
    const b0 = parent.b.renders;
    _ = try t.settle(ctx, root);
    try expect_equal(a0, parent.a.renders);
    try expect_equal(b0, parent.b.renders);

    // Clicking child_a runs its listener, calls cx.notify() -> immediate redo updates child_a
    // while leaving sibling child_b clean (zero rebuilds on child_b).
    try t.click_tag(ctx, "child_a");
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 1), parent.a.count);
    try expect_equal(@as(u32, 0), parent.b.count);
    try expect_equal(b0, parent.b.renders);
    try expect(has(&t, "\"child_a:1\""));
    try expect(has(&t, "\"child_b:0\""));
    // Move pointer off child_a and settle before checking notify_view isolation.
    try t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
    _ = try t.settle(ctx, root);

    // Calling notify_view on child_a outside dispatch marks only child_a dirty and requests
    // a redraw without redo_frame.
    const a_before = parent.a.renders;
    const b_before = parent.b.renders;
    ctx.window.notify_view(&parent.a);
    try expect(!ctx.redo);
    try expect(ctx.refresh_source != null);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect(!ctx.redo);
    try expect_equal(a_before + 1, parent.a.renders);
    try expect_equal(b_before, parent.b.renders);

    // Calling cx.notify() inside render (outside dispatch) requests a redraw without redo_frame
    // and only invalidates the notified child view.
    parent.a.notify_in_render = true;
    ctx.window.notify_view(&parent.a);
    const a_render_notify = parent.a.renders;
    const b_render_notify = parent.b.renders;
    const first_frame = try renderer.run_frame(ctx, &t, root);
    try expect(!ctx.redo);
    try expect(first_frame.refresh != null);
    try expect_equal(a_render_notify + 1, parent.a.renders);
    try expect_equal(b_render_notify, parent.b.renders);
    const second_frame = try renderer.run_frame(ctx, &t, root);
    try expect(!ctx.redo);
    try expect(second_frame.refresh == null);
    try expect_equal(a_render_notify + 2, parent.a.renders);
    try expect_equal(b_render_notify, parent.b.renders);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: cached(id, gen) invalidates on gen, size, density, scale, theme, hover, focus" {
    const CachedCard = struct {
        label: []const u8 = "steady",
        renders: u32 = 0,

        const Cx = elements.Cx(@This());

        fn render(c: *@This(), _: *Window, _: *Cx) Element {
            c.renders += 1;
            return div().flex_row().size_full().gap(.xs).items_center()
                .child(text(c.label))
                .child(elements.Button.new("act").tag("card_btn").label("go"));
        }
    };

    const Scene = struct {
        card: CachedCard = .{},
        gen: u64 = 1,
        width: f32 = 220,
        height: f32 = 40,
        use_grow: bool = false,
        outer_width: f32 = 220,
        tick: u32 = 0,

        const Cx = elements.Cx(@This());

        pub fn render(s: *@This(), _: *Window, cx: *Cx) Element {
            var child_view = elements.view(CachedCard, &s.card, CachedCard.render)
                .tag("card_box")
                .bg(.surface)
                .cached("card", s.gen);
            if (s.use_grow) {
                child_view = child_view.w(.grow).h(.{ .fixed = s.height });
            } else {
                child_view = child_view.w(.{ .fixed = s.width }).h(.{ .fixed = s.height });
            }
            const wrapper = div().flex_col().w(.{ .fixed = s.outer_width }).child(child_view);
            return div().flex_col().gap(.sm).p(.sm)
                .child(cx.fmt("Tick {d}", .{s.tick}))
                .child(wrapper);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const base_metrics = @import("ymui").metrics.Metrics.pixels(
        .{ .width = 500, .height = 300 },
        1,
    );
    var t: Testing = .init(gpa, base_metrics);
    defer t.deinit();
    var scene: Scene = .{};
    const root: elements.Root(Scene) = .{ .view = &scene };

    // Frame 0 builds; Frame 1 replays identical commands without calling Card.render.
    _ = try renderer.run_frame(ctx, &t, root);
    const frame0 = try gpa.dupe(u8, t.recorded());
    defer gpa.free(frame0);
    try expect_equal(@as(u32, 1), scene.card.renders);

    const replays0 = ctx.views.total.replays;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 1), scene.card.renders);
    try expect_equal(replays0 + 1, ctx.views.total.replays);
    try std.testing.expectEqualStrings(frame0, t.recorded());

    // 1. Generation bump invalidates cache.
    scene.gen += 1;
    scene.card.label = "bumped";
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 2), scene.card.renders);
    try expect(has(&t, "\"bumped\""));
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 2), scene.card.renders);

    // 2. Explicit width change invalidates cache on the same frame.
    scene.width = 280;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 3), scene.card.renders);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 3), scene.card.renders);

    // 3. Explicit height change invalidates cache on the same frame.
    scene.height = 56;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 4), scene.card.renders);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(@as(u32, 4), scene.card.renders);

    // 4. Grow-constrained parent width change invalidates solved box immediately.
    scene.use_grow = true;
    scene.outer_width = 240;
    _ = try renderer.run_frame(ctx, &t, root);
    _ = try renderer.run_frame(ctx, &t, root);
    const renders_grow = scene.card.renders;
    scene.outer_width = 320;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_grow + 1, scene.card.renders);
    try std.testing.expectApproxEqAbs(
        @as(f32, 320),
        ctx.box_of(ctx.find_tag("card_box").?).?.width,
        0.5,
    );
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_grow + 1, scene.card.renders);

    // 5. Density change invalidates cache.
    const renders_density = scene.card.renders;
    t.frame_metrics.density = 2;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_density + 1, scene.card.renders);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_density + 1, scene.card.renders);

    // 6. UI scale change invalidates cache.
    const renders_scale = scene.card.renders;
    t.frame_metrics = @import("ymui").metrics.Metrics.pixels(
        .{ .width = 500, .height = 300 },
        1.25,
    );
    t.frame_metrics.density = 2;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_scale + 1, scene.card.renders);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_scale + 1, scene.card.renders);

    // 7. Theme change invalidates cache.
    const renders_theme = scene.card.renders;
    ctx.options.theme.colors.set(.surface, .{ .r = 20, .g = 30, .b = 40, .a = 255 });
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_theme + 1, scene.card.renders);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_theme + 1, scene.card.renders);

    // 8. Pointer hover entering the subtree invalidates cache; leaving returns to replay.
    const renders_hover = scene.card.renders;
    try t.move_to(ctx, "card_btn");
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_hover + 1, scene.card.renders);
    try t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
    _ = try renderer.run_frame(ctx, &t, root);
    const renders_after_leave = scene.card.renders;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_after_leave, scene.card.renders);

    // 9. Focus entering the subtree invalidates cache; clearing focus returns to replay.
    const renders_focus = scene.card.renders;
    ctx.focus = ctx.find_tag("card_btn").?;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_focus + 1, scene.card.renders);
    ctx.focus = .none;
    _ = try renderer.run_frame(ctx, &t, root);
    const renders_unfocused = scene.card.renders;
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(renders_unfocused, scene.card.renders);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: cached subtree repeated mount and evict cycles leak zero memory" {
    const Tile = struct {
        id: u64 = 0,
        gen: u64 = 1,
        renders: u32 = 0,

        const Cx = elements.Cx(@This());

        fn render(tile: *@This(), _: *Window, cx: *Cx) Element {
            tile.renders += 1;
            return div().flex_row().gap(.xs)
                .child(cx.fmt("tile-{d}-g{d}", .{ tile.id, tile.gen }));
        }
    };

    const Deck = struct {
        tiles: [96]Tile = undefined,
        start: usize = 0,
        count: usize = 8,

        const Cx = elements.Cx(@This());

        pub fn render(d: *@This(), _: *Window, _: *Cx) Element {
            var col = div().flex_col().gap(.xs);
            for (d.start..d.start + d.count) |i| {
                const tile = &d.tiles[i];
                _ = col.child(
                    elements.view(Tile, tile, Tile.render)
                        .w(.{ .fixed = 120 })
                        .h(.{ .fixed = 18 })
                        .cached(tile.id, tile.gen),
                );
            }
            return col;
        }
    };

    for (0..3) |_| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 300 }, 1));
        defer t.deinit();
        var deck: Deck = .{};
        for (&deck.tiles, 0..) |*tile, i| tile.* = .{ .id = i + 1, .gen = 1 };
        const root: elements.Root(Deck) = .{ .view = &deck };

        // Slide an 8-tile window across 96 distinct views (> VIEW_EPOCHS_MAX and > VIEWS_MAX).
        var start: usize = 0;
        while (start + deck.count <= deck.tiles.len) : (start += 4) {
            deck.start = start;
            _ = try t.settle(ctx, root);
            const before = deck.tiles[start].renders;
            _ = try renderer.run_frame(ctx, &t, root);
            try expect_equal(before, deck.tiles[start].renders);
            ctx.window.notify_view(&deck.tiles[start]);
            _ = try renderer.run_frame(ctx, &t, root);
            try expect_equal(before + 1, deck.tiles[start].renders);
        }
    }
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: notify_view invalidates cached ancestor and child while keeping sibling clean" {
    const Leaf = struct {
        label: []const u8,
        renders: u32 = 0,

        const Cx = elements.Cx(@This());

        fn render(l: *@This(), _: *Window, _: *Cx) Element {
            l.renders += 1;
            return div().flex_row().child(text(l.label));
        }
    };

    const Outer = struct {
        a: Leaf = .{ .label = "leaf_a" },
        b: Leaf = .{ .label = "leaf_b" },
        renders: u32 = 0,

        const Cx = elements.Cx(@This());

        fn render(o: *@This(), _: *Window, _: *Cx) Element {
            o.renders += 1;
            return div().flex_col().gap(.xs)
                .child(elements.view(Leaf, &o.a, Leaf.render).cached("la", 1))
                .child(elements.view(Leaf, &o.b, Leaf.render).cached("lb", 1));
        }
    };

    const Host = struct {
        outer: Outer = .{},

        const Cx = elements.Cx(@This());

        pub fn render(h: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().p(.sm)
                .child(elements.view(Outer, &h.outer, Outer.render).cached("outer", 1));
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 200 }, 1));
    defer t.deinit();
    var host: Host = .{};
    const root: elements.Root(Host) = .{ .view = &host };

    _ = try t.settle(ctx, root);
    const o0 = host.outer.renders;
    const a0 = host.outer.a.renders;
    const b0 = host.outer.b.renders;
    // Steady frame replays outer without calling any child render.
    _ = try renderer.run_frame(ctx, &t, root);
    try expect_equal(o0, host.outer.renders);
    try expect_equal(a0, host.outer.a.renders);
    try expect_equal(b0, host.outer.b.renders);

    // Notifying leaf_a invalidates outer + leaf_a without redo_frame, leaving leaf_b clean.
    ctx.window.notify_view(&host.outer.a);
    try expect(!ctx.redo);
    try expect(ctx.refresh_source != null);
    _ = try renderer.run_frame(ctx, &t, root);
    try expect(!ctx.redo);
    try expect_equal(o0 + 1, host.outer.renders);
    try expect_equal(a0 + 1, host.outer.a.renders);
    try expect_equal(b0, host.outer.b.renders);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: listener_with delivers its u32 tag payload with zero heap allocation" {
    try expect(@sizeOf(elements.Listener) <= 24);
    const List = struct {
        last_tag: u32 = 999,
        clicks: u32 = 0,

        pub const Cx = elements.Cx(@This());

        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().gap(.xs)
                .child(elements.Button.new("r0").tag("r0").label("row 0")
                    .on_click(cx.listener_with(on_row, 0)))
                .child(elements.Button.new("r1").tag("r1").label("row 1")
                    .on_click(cx.listener_with(on_row, 1)))
                .child(elements.Button.new("r2").tag("r2").label("row 2")
                    .on_click(cx.listener_with(on_row, 42)))
                .child(elements.Button.new("plain").tag("plain").label("plain")
                .on_click(cx.listener(on_row)));
        }

        fn on_row(self: *@This(), cx: *Cx) void {
            self.clicks += 1;
            self.last_tag = cx.tag();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 12));
    defer t.deinit();
    var list: List = .{};
    const root: elements.Root(List) = .{ .view = &list };
    _ = try t.settle(ctx, root);

    try t.click_tag(ctx, "r2");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), list.clicks);
    try expect_equal(@as(u32, 42), list.last_tag);

    try t.click_tag(ctx, "r0");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 2), list.clicks);
    try expect_equal(@as(u32, 0), list.last_tag);

    try t.click_tag(ctx, "plain");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 3), list.clicks);
    try expect_equal(@as(u32, 0), list.last_tag);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: Refine border_kind, radius and opacity layer over .style(StyleId)" {
    const StyledHover = struct {
        disabled: bool = false,

        pub const Cx = elements.Cx(@This());

        pub fn render(s: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().gap(.sm)
                .child(elements.Button.new("styled_btn").tag("styled_btn")
                .style(.subtle)
                .disabled(s.disabled)
                .hover(.{
                    .bg = .accent,
                    .border_kind = .thin,
                    .border = .accent,
                    .radius = .pill,
                    .opacity = 160,
                })
                .label("Hover me"));
        }
    };

    const ctx = try Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 300, .height = 120 }, 1));
    defer t.deinit();
    var view: StyledHover = .{};
    const root: elements.Root(StyledHover) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(!has(&t, "color=accent"));

    try t.move_to(ctx, "styled_btn");
    _ = try t.settle(ctx, root);
    try expect(has(&t, "color=accent"));
    try expect(has(&t, "radius=pill"));
    // Verify opacity applied on the text command inside the hovered styled button.
    var saw_opacity = false;
    for (ctx.data.items) |d| {
        if (d.semantic == .text and d.text_opacity == 160) saw_opacity = true;
    }
    try expect(saw_opacity);

    // Negative case: disabled styled element ignores hover refinements.
    view.disabled = true;
    _ = try t.settle(ctx, root);
    try expect(!has(&t, "color=accent"));
}

const Inert = struct {
    keep_hover: bool,

    const Cx = elements.Cx(Inert);

    fn render(inert: *Inert, window: *Window, cx: *Cx) Element {
        _ = window;
        _ = cx;
        const off = div().id("off").tag("off").w(.{ .fixed = 6 }).text_color(.muted)
            .hover(.{ .bg = .hover, .text = .strong }).disabled(true)
            .child(text("x").icon(.mic));
        if (inert.keep_hover) _ = off.hover_when_disabled();
        return div().p(.sm).child(off);
    }

    pub fn run(inert: *Inert, ctx: *Context) Error!void {
        return elements.mount(ctx, Inert, inert, render);
    }
};

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: hover_when_disabled keeps the hover look; a text with an icon draws it" {
    for ([_]bool{ false, true }) |keep_hover| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(30, 6));
        defer t.deinit();
        var inert: Inert = .{ .keep_hover = keep_hover };
        _ = try t.settle(ctx, &inert);
        try expect(has(&t, "role=ui color=muted \"x\" icon=mic"));
        try t.move_to(ctx, "off");
        _ = try t.settle(ctx, &inert);
        try expect_equal(keep_hover, has(&t, "color=hover"));
        try expect_equal(keep_hover, has(&t, "role=ui color=strong \"x\" icon=mic"));
        try expect_equal(!keep_hover, has(&t, "role=ui color=muted \"x\" icon=mic"));
    }
}

/// A notice card: an overlay border with a painted color, a popup shadow, a line that keeps its
/// advance and a button whose focus ring is a refinement.
const Card = struct {
    new_api: bool,

    const RING: @import("ymui").command.Rgba = .{ .r = 1, .g = 2, .b = 3, .a = 255 };

    fn render(card: *Card, window: *Window, cx: *elements.Cx(Card)) Element {
        _ = card;
        _ = window;
        _ = cx;
        return div().w(.{ .fixed = 200 }).h(.{ .fixed = 36 }).px(.lg).gap(.lg).bg(.surface)
            .border(.thin).border_color(.success).border_rgba(RING).overlay_border()
            .popup_shadow().rounded(.card).items_center()
            .child(text("Line").whitespace_nowrap().advance_width())
            .child(div().id("go").tag("go").semantic(.button).w(.{ .fixed = 20 }).h_full()
            .justify_center().items_center().overlay_border().border_color(.focus)
            .focus(.{ .border_kind = .thin }).focusable().child(text("x")));
    }

    pub fn run(card: *Card, ctx: *Context) Error!void {
        if (card.new_api) return elements.mount(ctx, Card, card, render);
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = 200 },
            .height = .{ .fixed = 36 },
            .padding_x = .lg,
            .gap = .lg,
            .fill = .surface,
            .border = .thin,
            .border_color = .success,
            .border_override = RING,
            .overlay_border = true,
            .popup_shadow = true,
            .radius = .card,
            .align_y = .center,
        });
        _ = try element.label(ctx, @src(), "Line", .{ .wrap = .none, .text_width = .advance });
        const id = try ctx.make_id(@src(), .none);
        const hit = try element.interact(ctx, @src(), id, .{});
        try element.box_open(ctx, id, .{
            .tag = "go",
            .semantic = .button,
            .width = .{ .fixed = 20 },
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
            .overlay_border = true,
            .border = if (hit.ring) .thin else .none,
            .border_color = .focus,
        });
        _ = try element.label(ctx, @src(), "x", .{});
        element.box_end(ctx);
        element.box_end(ctx);
    }
};

/// One screen in both APIs: a row whose input is read before its box opens, with a fill override
/// and a snapped fill origin, as the sidebar and Diff rows draw them.
const Early = struct {
    new_api: bool,

    pub fn run(early: *Early, ctx: *Context) Error!void {
        const id = try ctx.make_id(@src(), .{ .number = 7 });
        const hit = try element.interact(ctx, @src(), id, .{ .tab = null });
        const fill: @import("ymui").command.Rgba = .{ .r = 10, .g = 20, .b = 30, .a = 128 };
        const bg: elements.ColorToken = if (hit.hovered) .raised else .none;
        if (early.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, div().with_id(id).hit(hit).tag("row").p(.sm).bg(bg)
                .fill_override(fill).snap_fill_origin().child(text("Row")));
        }
        try element.box_open(ctx, id, .{
            .tag = "row",
            .padding = .sm,
            .fill = bg,
            .fill_override = fill,
            .snap_fill_origin = true,
        });
        _ = try element.label(ctx, @src(), "Row", .{});
        element.box_end(ctx);
    }
};

fn early_record(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var early: Early = .{ .new_api = new_api };
    _ = try t.settle(ctx, &early);
    try t.move_to(ctx, "row");
    _ = try t.settle(ctx, &early);
    const frame = try renderer.run_frame(ctx, &t, &early);
    // The record has no override fields: add them from the paint data of each surface.
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll(t.recorded());
    for (frame.commands) |item| {
        if (item.kind != .rectangle) continue;
        const data = frame.user_data(&item) orelse continue;
        try out.writer.print("\nfill_override={any} snap={any}", .{
            data.fill_override,
            data.snap_fill_origin,
        });
    }
    return out.toOwnedSlice();
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'with_id' -e 'fill_override(' a0301b53d -- src/gui` none.
test "elements: a box with early input, a fill override and a snapped origin as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{ .cells(30, 8), .pixels(.{
        .width = 240,
        .height = 120,
    }, 1) }) |frame_metrics| {
        const old = try early_record(frame_metrics, false);
        defer gpa.free(old);
        const new = try early_record(frame_metrics, true);
        defer gpa.free(new);
        try std.testing.expect(std.mem.find(u8, new, "snap=true") != null);
        try std.testing.expectEqualStrings(old, new);
    }
}

// no reference test: the reference app has no element builder;
// `git grep -n -e '\.key(' -e 'listener_with' a0301b53d -- src/gui` none.
test "elements: a row keyed by its item keeps the focus when the list order changes" {
    const List = struct {
        flipped: bool = false,
        last_tag: u32 = 0,

        pub const Cx = elements.Cx(@This());

        pub fn render(list: *@This(), _: *Window, cx: *Cx) Element {
            const keys: [2]u32 = if (list.flipped) .{ 20, 10 } else .{ 10, 20 };
            var column = div().flex_col();
            for (keys) |key| {
                const tag = if (key == 10) "row_a" else "row_b";
                column = column.child(div().key(key).tag(tag).focusable()
                    .on_key(cx.listener_with(on_key, key)).child(text(tag)));
            }
            return column;
        }

        fn on_key(list: *@This(), cx: *Cx) void {
            list.last_tag = cx.tag();
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 6));
    defer t.deinit();
    var list: List = .{};
    const root: elements.Root(List) = .{ .view = &list };
    _ = try t.settle(ctx, root);
    try t.click_tag(ctx, "row_b");
    _ = try t.settle(ctx, root);
    list.flipped = true;
    _ = try t.settle(ctx, root);
    try t.press_key(.down, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(20, list.last_tag);
}

/// A row with tree children, a begin/end child in the middle and a tree child after it, in
/// both APIs: the shape of a tab with its close button.
const Mixed = struct {
    new_api: bool,

    pub fn run(mixed: *Mixed, ctx: *Context) Error!void {
        if (mixed.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().tag("lead").w(.{ .fixed = 2 }));
            var row = try tree.begin(ctx, div().tag("pill").flex_row().gap(.sm).text_color(.muted)
                .child(text("One")));
            _ = try Button.wide(ctx, @src(), "Close", .{ .tag = "close" });
            try row.lower(ctx, text("Two"));
            row.end(ctx);
            return;
        }
        _ = try element.box_begin(ctx, @src(), .{ .tag = "lead", .width = .{ .fixed = 2 } });
        element.box_end(ctx);
        _ = try element.box_begin(ctx, @src(), .{ .tag = "pill", .gap = .sm });
        _ = try element.label(ctx, @src(), "One", .{ .color = .muted });
        _ = try Button.wide(ctx, @src(), "Close", .{ .tag = "close" });
        _ = try element.label(ctx, @src(), "Two", .{ .color = .muted });
        element.box_end(ctx);
    }
};

fn card_record(new_api: bool, ring: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 120 }, 1));
    defer t.deinit();
    var card: Card = .{ .new_api = new_api };
    _ = try t.settle(ctx, &card);
    if (ring) {
        try t.press_key(.tab, .none);
        _ = try t.settle(ctx, &card);
    }
    return gpa.dupe(u8, t.recorded());
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: a card with an overlay border, a shadow and a focus ring records as begin/end" {
    for ([_]bool{ false, true }) |ring| {
        const old = try card_record(false, ring);
        defer gpa.free(old);
        const new = try card_record(true, ring);
        defer gpa.free(new);
        try std.testing.expectEqualStrings(old, new);
        try expect(std.mem.find(u8, new, "popup_shadow") != null);
        // The ring shows only after Tab: one border for the card, a second for the button.
        const borders = std.mem.count(u8, new, "border");
        try expect_equal(@as(usize, if (ring) 2 else 1), borders);
    }
}

/// One row of a list as a mount of its own; `key` keeps the roots apart.
const Keyed = struct {
    index: u32,
    clicks: u32 = 0,

    const TAGS = [_][]const u8{ "k0", "k1" };

    fn render(keyed: *Keyed, window: *Window, cx: *elements.Cx(Keyed)) Element {
        _ = window;
        return div().key(keyed.index).tag(TAGS[keyed.index]).w(.{ .fixed = 5 })
            .h(.{ .fixed = 1 }).on_click(cx.listener(click));
    }

    fn click(keyed: *Keyed, cx: *elements.Cx(Keyed)) void {
        _ = cx;
        keyed.clicks += 1;
    }
};

const KeyedRows = struct {
    rows: [2]Keyed = .{ .{ .index = 0 }, .{ .index = 1 } },

    pub fn run(rows: *KeyedRows, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        for (&rows.rows) |*keyed| try elements.mount(ctx, Keyed, keyed, Keyed.render);
        element.box_end(ctx);
    }
};

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "elements: key gives each mounted row its own id, and a click reaches one row" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 4));
    defer t.deinit();
    var rows: KeyedRows = .{};
    _ = try t.settle(ctx, &rows);
    try t.click_tag(ctx, "k1");
    _ = try t.settle(ctx, &rows);
    try expect_equal(0, rows.rows[0].clicks);
    try expect_equal(1, rows.rows[1].clicks);
}

fn mixed_record(new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 4));
    defer t.deinit();
    var mixed: Mixed = .{ .new_api = new_api };
    _ = try t.settle(ctx, &mixed);
    return gpa.dupe(u8, t.recorded());
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'tree.begin' -e 'row.end' a0301b53d -- src/gui` none.
test "elements: a tree box kept open around begin/end children as begin/end" {
    const old = try mixed_record(false);
    defer gpa.free(old);
    const new = try mixed_record(true);
    defer gpa.free(new);
    try expect(std.mem.find(u8, new, "\"Two\"") != null);
    try std.testing.expectEqualStrings(old, new);
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'begin_and_close' -e 'elements.mount' a0301b53d -- src/gui` none.
test "elements: a box from begin_and_close lets a view inside it take its click" {
    const Chip = struct {
        clicks: u32 = 0,

        pub const Cx = elements.Cx(@This());

        pub fn render(_: *@This(), _: *Window, cx: *Cx) Element {
            return div().tag("chip").p(.sm).on_click(cx.listener(click)).child(text("Chip"));
        }

        fn click(chip: *@This(), _: *Cx) void {
            chip.clicks += 1;
        }
    };
    const Screen = struct {
        chip: Chip = .{},

        pub fn run(screen: *@This(), ctx: *Context) Error!void {
            const row = try elements.open(ctx).begin_and_close(ctx, div().tag("row").p(.sm));
            defer row.end(ctx);
            try elements.mount(ctx, Chip, &screen.chip, Chip.render);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 6));
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "chip");
    _ = try t.settle(ctx, &screen);
    try expect_equal(1, screen.chip.clicks);
}

/// A view mounted in a tree box: its listener fires only when the box frees the builders.
const Around = struct {
    clicks: u32 = 0,

    pub fn run(around: *Around, ctx: *Context) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        const box = try tree.begin_free(ctx, div().tag("around").p(.sm));
        defer box.end(ctx);
        try elements.mount(ctx, Around, around, render);
    }

    fn render(around: *Around, window: *Window, cx: *elements.Cx(Around)) Element {
        _ = around;
        _ = window;
        return div().tag("inner").w(.{ .fixed = 5 }).h(.{ .fixed = 1 })
            .on_click(cx.listener(click));
    }

    fn click(around: *Around, cx: *elements.Cx(Around)) void {
        _ = cx;
        around.clicks += 1;
    }
};

// no reference test: the reference app has no element builder;
// `git grep -n -e 'begin_free' -e 'mount(' a0301b53d -- src/gui` none.
test "elements: a view mounted in a freed tree box gets its click" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 4));
    defer t.deinit();
    var around: Around = .{};
    _ = try t.settle(ctx, &around);
    try t.click_tag(ctx, "inner");
    _ = try t.settle(ctx, &around);
    try expect_equal(1, around.clicks);
}

/// One floating card in both APIs, as the diff ref card of the timeline draws it: window
/// coordinates, the tooltip layer, a passthrough pointer and insets in layout units.
const Floating = struct {
    new_api: bool,

    pub fn run(floating: *Floating, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .width = .grow,
            .height = .grow,
        });
        defer element.box_end(ctx);
        if (floating.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, div().anchored().left(3).top(1).layer(.tooltip)
                .pointer_passthrough().tag("card").flex_col().w(.{ .fixed = 20 })
                .bg(.surface).border_1().border_color(.border_focus).rounded(.round)
                .overflow_hidden().inset_y(2)
                .child(div().w(.grow).inset_x(2).child(text("Row"))));
        }
        var declaration = element.box_declaration(ctx, .{
            .direction = .column,
            .width = .{ .fixed = 20 },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .round,
            .clip_x = true,
            .clip_y = true,
        });
        declaration.layout.padding.top = 2;
        declaration.layout.padding.bottom = 2;
        declaration.floating = .{
            .attach_to = .root,
            .offset = .{ .x = 3, .y = 1 },
            .z_index = elements.Layer.tooltip.z(),
            .pointer_capture_mode = .passthrough,
        };
        const id = try ctx.make_id(@src(), .none);
        try ctx.open(id, declaration, .{
            .tag = try ctx.add_tag(id, "card"),
            .color = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .round,
        });
        var row = element.box_declaration(ctx, .{ .width = .grow });
        row.layout.padding.left = 2;
        row.layout.padding.right = 2;
        try ctx.open(try ctx.make_id(@src(), .none), row, .{});
        _ = try element.label(ctx, @src(), "Row", .{});
        ctx.close();
        ctx.close();
    }
};

const Linked = struct {
    new_api: bool,

    pub fn run(linked: *Linked, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{ .width = .grow });
        defer element.box_end(ctx);
        const options: element.LabelOptions = .{
            .key = .{ .number = 3 },
            .role = .mono,
            .color = .accent,
            .mods = .{ .underline = true, .italic = true },
            .wrap = .none,
            .text_width = .advance,
            .link = "https://example.com/a",
            .ink_override = .{ .r = 9, .g = 8, .b = 7, .a = 255 },
        };
        if (linked.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, elements.label("site", options));
        }
        _ = try element.label(ctx, @src(), "site", options);
    }
};

fn linked_record(new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 60 }, 1));
    defer t.deinit();
    var linked: Linked = .{ .new_api = new_api };
    _ = try t.settle(ctx, &linked);
    _ = try renderer.run_frame(ctx, &t, &linked);
    // The record has no ink: the text's own data gives it.
    var ink: ?@import("ymui").command.Rgba = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        ink = ctx.data.items[@backingInt(cmd.data)].ink_override;
    }
    return gpa.print("{s}ink={any}", .{ t.recorded(), ink });
}

// no reference test: the reference app has no element builder;
// `git grep -n 'LabelOptions' a0301b53d -- src/gui` none.
test "elements: a label with options and a link records as element.label" {
    const old = try linked_record(false);
    defer gpa.free(old);
    const new = try linked_record(true);
    defer gpa.free(new);
    try std.testing.expect(std.mem.find(u8, old, " link=") != null);
    try std.testing.expect(std.mem.find(u8, old, "ink=null") == null);
    try std.testing.expectEqualStrings(old, new);
}

fn floating_record(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var floating: Floating = .{ .new_api = new_api };
    _ = try t.settle(ctx, &floating);
    _ = try renderer.run_frame(ctx, &t, &floating);
    return gpa.dupe(u8, t.recorded());
}

// no reference test: the reference app has no element builder;
// `git grep -n -e 'anchored' -e 'inset_x' a0301b53d -- src/gui` none.
test "elements: an anchored box with a layer and insets records as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{ .pixels(.{
        .width = 240,
        .height = 120,
    }, 1), .cells(30, 8) }) |frame_metrics| {
        const old = try floating_record(frame_metrics, false);
        defer gpa.free(old);
        const new = try floating_record(frame_metrics, true);
        defer gpa.free(new);
        try std.testing.expect(std.mem.find(u8, new, " z=30") != null);
        try std.testing.expectEqualStrings(old, new);
    }
}

/// One dashed, unfilled bubble in both APIs, as the queue draws it.
const Dashed = struct {
    new_api: bool,

    pub fn run(dashed: *Dashed, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .width = .grow,
            .height = .grow,
        });
        defer element.box_end(ctx);
        if (dashed.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, div().tag("bubble").flex_col().h(.{ .fixed = 40 })
                .border(.thin).border_color(.accent).border_dash(.{ .on = 4, .off = 4 })
                .rounded(.card).px(.md).py(.sm).overflow_x_hidden().child(text("Row")));
        }
        const id = try ctx.make_id(@src(), .none);
        try element.box_open(ctx, id, .{
            .tag = "bubble",
            .direction = .column,
            .height = .{ .fixed = 40 },
            .border = .thin,
            .border_color = .accent,
            .border_dash = .{ .on = 4, .off = 4 },
            .radius = .card,
            .padding_x = .md,
            .padding_y = .sm,
            .clip_x = true,
        });
        _ = try element.label(ctx, @src(), "Row", .{});
        element.box_end(ctx);
    }
};

fn dashed_record(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var dashed: Dashed = .{ .new_api = new_api };
    _ = try t.settle(ctx, &dashed);
    _ = try renderer.run_frame(ctx, &t, &dashed);
    return gpa.dupe(u8, t.recorded());
}

test "elements: a dashed border records as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{
        .pixels(.{ .width = 240, .height = 120 }, 1),
        .pixels(.{ .width = 240, .height = 120 }, 2),
        .cells(30, 8),
    }) |frame_metrics| {
        const old = try dashed_record(frame_metrics, false);
        defer gpa.free(old);
        const new = try dashed_record(frame_metrics, true);
        defer gpa.free(new);
        if (frame_metrics.unit == .pixel) try expect(std.mem.find(u8, new, " dash=") != null);
        try std.testing.expectEqualStrings(old, new);
    }
}

/// One clip box that the caller scrolls, in both APIs, as the queue list draws it.
const Scrolled = struct {
    new_api: bool,

    pub fn run(scrolled: *Scrolled, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .width = .grow,
            .height = .grow,
        });
        defer element.box_end(ctx);
        if (scrolled.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, div().w(.{ .fixed = 20 }).h(.{ .fixed = 2 }).overflow_hidden()
                .child_offset(0, -1).child(div().flex_col().w(.grow).child(text("One"))
                .child(text("Two")).child(text("Three"))));
        }
        var clip = element.box_declaration(ctx, .{
            .width = .{ .fixed = 20 },
            .height = .{ .fixed = 2 },
            .clip_x = true,
            .clip_y = true,
        });
        clip.clip.child_offset = .{ .x = 0, .y = -1 };
        try ctx.open(try ctx.make_id(@src(), .none), clip, .{});
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .direction = .column,
            .width = .grow,
        });
        _ = try element.label(ctx, @src(), "One", .{});
        _ = try element.label(ctx, @src(), "Two", .{});
        _ = try element.label(ctx, @src(), "Three", .{});
        element.box_end(ctx);
        ctx.close();
    }
};

fn scrolled_record(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var scrolled: Scrolled = .{ .new_api = new_api };
    _ = try t.settle(ctx, &scrolled);
    _ = try renderer.run_frame(ctx, &t, &scrolled);
    return gpa.dupe(u8, t.recorded());
}

test "elements: a clip box with the caller's child offset records as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{
        .pixels(.{ .width = 240, .height = 120 }, 1),
        .pixels(.{ .width = 240, .height = 120 }, 2),
        .cells(30, 8),
    }) |frame_metrics| {
        const old = try scrolled_record(frame_metrics, false);
        defer gpa.free(old);
        const new = try scrolled_record(frame_metrics, true);
        defer gpa.free(new);
        try std.testing.expectEqualStrings(old, new);
    }
}

/// One code chip in both APIs, as the timeline draws an inline code span: the paint sits
/// inside the line and the fill is a faint tint.
const InsetChip = struct {
    new_api: bool,

    pub fn run(chip: *InsetChip, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .width = .grow,
            .height = .grow,
        });
        defer element.box_end(ctx);
        if (chip.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            return tree.lower(ctx, div().bg(.text).rounded(.chip).border(.thin).items_center()
                .h(.{ .fixed = 20 }).inset_x(0).inset_y(0).paint_inset_y(2).fill_alpha_max(40)
                .child(text("code")));
        }
        const options: element.BoxOptions = .{
            .fill = .text,
            .radius = .chip,
            .border = .thin,
            .align_y = .center,
            .height = .{ .fixed = 20 },
        };
        const id = try ctx.make_id(@src(), .none);
        var declaration = element.box_declaration(ctx, options);
        declaration.layout.padding = .{};
        try ctx.open(id, declaration, .{
            .color = options.fill,
            .radius = options.radius,
            .border = options.border,
            .border_color = options.border_color,
            .paint_inset_y = 2,
            .fill_alpha_max = 40,
        });
        _ = try element.label(ctx, @src(), "code", .{});
        ctx.close();
    }
};

fn chip_record(frame_metrics: @import("ymui").metrics.Metrics, new_api: bool) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var chip: InsetChip = .{ .new_api = new_api };
    _ = try t.settle(ctx, &chip);
    const frame = try renderer.run_frame(ctx, &t, &chip);
    // The record gives the fill token, not its alpha: the painted fill gives it.
    var alpha: ?u8 = null;
    for (frame.commands) |cmd| {
        if (cmd.kind == .rectangle) alpha = cmd.kind.rectangle.color.a;
    }
    return gpa.print("{s}alpha={any}", .{ t.recorded(), alpha });
}

test "elements: a chip with a paint inset and a fill alpha cap records as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{
        .pixels(.{ .width = 240, .height = 120 }, 1),
        .pixels(.{ .width = 240, .height = 120 }, 2),
        .cells(30, 8),
    }) |frame_metrics| {
        const old = try chip_record(frame_metrics, false);
        defer gpa.free(old);
        const new = try chip_record(frame_metrics, true);
        defer gpa.free(new);
        try expect(std.mem.find(u8, old, "alpha=40") != null);
        try std.testing.expectEqualStrings(old, new);
    }
}

/// One active tab in both APIs, as the diff view draws it: square bottom corners and a join.
const JoinedTab = struct {
    new_api: bool,
    join: @import("ymui").command.BottomJoin,

    pub fn run(tab: *JoinedTab, ctx: *Context) Error!void {
        try element.box_open(ctx, try ctx.make_id(@src(), .none), .{
            .width = .grow,
            .height = .grow,
        });
        defer element.box_end(ctx);
        const id = try ctx.make_id(@src(), .none);
        if (tab.new_api) {
            var tree = elements.open(ctx);
            defer tree.close();
            _ = try tree.lower(ctx, div().with_id(id).bg(.raised).rounded(.round).square_bottom()
                .join(tab.join).h(.{ .fixed = 20 }).items_center().child(text("Tab")));
            return;
        }
        try element.box_open(ctx, id, .{
            .fill = .raised,
            .radius = .round,
            .square_bottom = true,
            .join = tab.join,
            .height = .{ .fixed = 20 },
            .align_y = .center,
        });
        _ = try element.label(ctx, @src(), "Tab", .{});
        element.box_end(ctx);
    }
};

fn joined_record(
    frame_metrics: @import("ymui").metrics.Metrics,
    join: @import("ymui").command.BottomJoin,
    new_api: bool,
) ![]u8 {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var tab: JoinedTab = .{ .new_api = new_api, .join = join };
    _ = try t.settle(ctx, &tab);
    const frame = try renderer.run_frame(ctx, &t, &tab);
    // The record gives the radius token, not the corner shape: the painted fill gives it.
    var shape: [3]f32 = .{ -1, -1, -1 };
    for (frame.commands) |cmd| {
        if (cmd.kind != .rectangle) continue;
        const r = cmd.kind.rectangle;
        shape = .{ if (r.square_bottom) 1 else 0, r.join_radius, r.flush_left };
    }
    return gpa.print("{s}shape={any}", .{ t.recorded(), shape });
}

test "elements: a tab with square bottom corners and a join records as begin/end" {
    for ([_]@import("ymui").metrics.Metrics{
        .pixels(.{ .width = 240, .height = 120 }, 1),
        .pixels(.{ .width = 240, .height = 120 }, 2),
        .cells(30, 8),
    }) |frame_metrics| {
        for ([_]@import("ymui").command.BottomJoin{ .none, .curved, .flush_left }) |join| {
            const old = try joined_record(frame_metrics, join, false);
            defer gpa.free(old);
            const new = try joined_record(frame_metrics, join, true);
            defer gpa.free(new);
            try std.testing.expectEqualStrings(old, new);
        }
    }
}

const DismissView = struct {
    open: bool = true,
    inside_clicks: u32 = 0,
    after_clicks: u32 = 0,
    closes: u32 = 0,
    last_cause: ?elements.DismissCause = null,

    const Cx = elements.Cx(DismissView);

    pub fn render(view: *DismissView, _: *Window, cx: *Cx) Element {
        const popup = if (view.open)
            div().id("popup").tag("popup").anchored().left(80).top(40).layer(.menu)
                .w(.{ .fixed = 120 }).h(.{ .fixed = 80 }).p(.sm).bg(.surface)
                .dismiss_outside().on_close(cx.listener(on_close))
                .child(Button.new("inside").tag("inside").label("Inside")
                .on_click(cx.listener(on_inside)))
        else
            .none;
        return div().flex_col().size_full()
            .child(popup)
            .child(Button.new("after").tag("after").label("After")
            .on_click(cx.listener(on_after)));
    }

    fn on_inside(view: *DismissView, cx: *Cx) void {
        view.inside_clicks += 1;
        cx.notify();
    }

    fn on_after(view: *DismissView, cx: *Cx) void {
        view.after_clicks += 1;
        cx.notify();
    }

    fn on_close(view: *DismissView, cx: *Cx) void {
        view.open = false;
        view.closes += 1;
        cx.notify();
    }
};

const DismissTree = struct {
    open: bool = true,
    cause: ?elements.DismissCause = null,

    pub fn run(screen: *DismissTree, ctx: *Context) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        var root = try tree.begin(ctx, div().size_full());
        defer root.end(ctx);
        if (!screen.open) return;
        const id = try root.lower_id(ctx, div().id("card").tag("card").anchored()
            .left(60).top(30).layer(.menu).w(.{ .fixed = 100 }).h(.{ .fixed = 60 })
            .bg(.surface).dismiss_outside());
        if (elements.dismiss_cause(ctx, id)) |cause| {
            screen.cause = cause;
            screen.open = false;
            ctx.refresh(@src());
        }
    }
};

test "elements: dismiss_outside closes on outside press and Escape, keeps on inside" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var view: DismissView = .{};
    const root: elements.Root(DismissView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(view.open);

    // Press inside keeps the popup open and delivers the click to its child.
    try t.click_tag(ctx, "inside");
    _ = try t.settle(ctx, root);
    try expect(view.open);
    try expect_equal(@as(u32, 1), view.inside_clicks);
    try expect_equal(@as(u32, 0), view.closes);

    // Press outside closes the popup and drops the press from siblings after it.
    const after = ctx.box_of(ctx.find_tag("after").?).?;
    try t.click(after.center());
    _ = try t.settle(ctx, root);
    try expect(!view.open);
    try expect_equal(@as(u32, 1), view.closes);
    try expect_equal(@as(u32, 0), view.after_clicks);

    // Re-open: unmodified Escape closes it.
    view.open = true;
    _ = try t.settle(ctx, root);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, root);
    try expect(!view.open);
    try expect_equal(@as(u32, 2), view.closes);

    // Tree callers read the id-based dismissed signal directly.
    var screen: DismissTree = .{};
    _ = try t.settle(ctx, &screen);
    try t.click_tag(ctx, "card");
    _ = try t.settle(ctx, &screen);
    try expect(screen.open);
    try expect_equal(@as(?elements.DismissCause, null), screen.cause);
    try t.click(.{ .x = 5, .y = 5 });
    _ = try t.settle(ctx, &screen);
    try expect(!screen.open);
    try expect_equal(elements.DismissCause.outside_press, screen.cause.?);
    screen.open = true;
    screen.cause = null;
    _ = try t.settle(ctx, &screen);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &screen);
    try expect(!screen.open);
    try expect_equal(elements.DismissCause.escape, screen.cause.?);
}

const TrapView = struct {
    trapped: bool = true,
    const Cx = elements.Cx(TrapView);

    pub fn render(view: *TrapView, _: *Window, _: *Cx) Element {
        const modal = if (view.trapped)
            div().id("modal").tag("modal").anchored().left(40).top(40).layer(.modal)
                .flex_col().gap(.sm).p(.sm).bg(.surface).trap()
                .child(div().id("first").tag("first").focusable().child(text("First")))
                .child(div().id("last").tag("last").focusable().child(text("Last")))
        else
            .none;
        return div().flex_col().size_full()
            .child(div().id("outside").tag("outside").focusable().child(text("Outside")))
            .child(modal);
    }
};

test "elements: trap keeps Tab and Shift+Tab inside the element" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var view: TrapView = .{};
    const root: elements.Root(TrapView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const outside = ctx.find_tag("outside").?;
    const first = ctx.find_tag("first").?;
    const last = ctx.find_tag("last").?;
    ctx.focus = outside;

    // Tab enters the trap and wraps from last back to first without reaching outside.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(first, ctx.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(last, ctx.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(first, ctx.focus);

    // Shift+Tab wraps from first back to last.
    try t.press_key(.tab, .{ .shift = true });
    _ = try t.settle(ctx, root);
    try expect_equal(last, ctx.focus);

    // Closing the trap restores the focus that held it before.
    view.trapped = false;
    _ = try t.settle(ctx, root);
    try expect_equal(outside, ctx.focus);
}

const PadExactView = struct {
    const Cx = elements.Cx(PadExactView);

    pub fn render(_: *PadExactView, _: *Window, _: *Cx) Element {
        return div().flex_col().size_full()
            .child(div().id("padded").tag("padded").pad_exact(3, 5, 7, 11)
            .child(div().id("inner").tag("inner")
            .w(.{ .fixed = 20 }).h(.{ .fixed = 10 })));
    }
};

test "elements: pad_exact sets exact per-side padding in layout units" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 120 }, 1));
    defer t.deinit();
    var view: PadExactView = .{};
    const root: elements.Root(PadExactView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const outer = ctx.box_of(ctx.find_tag("padded").?).?;
    const inner = ctx.box_of(ctx.find_tag("inner").?).?;
    try expect_equal(@as(f32, 11), inner.x - outer.x);
    try expect_equal(@as(f32, 5), (outer.x + outer.width) - (inner.x + inner.width));
    try expect_equal(@as(f32, 3), inner.y - outer.y);
    try expect_equal(@as(f32, 7), (outer.y + outer.height) - (inner.y + inner.height));

    // Also applies exact per-side counts in cell metrics.
    var cells_t: Testing = .init(gpa, .cells(60, 20));
    defer cells_t.deinit();
    _ = try cells_t.settle(ctx, root);
    const cell_outer = ctx.box_of(ctx.find_tag("padded").?).?;
    const cell_inner = ctx.box_of(ctx.find_tag("inner").?).?;
    try expect_equal(@as(f32, 11), cell_inner.x - cell_outer.x);
    try expect_equal(@as(f32, 3), cell_inner.y - cell_outer.y);
}

const NestedDismiss = struct {
    outer_open: bool = true,
    inner_open: bool = true,

    const Cx = elements.Cx(NestedDismiss);

    pub fn render(view: *NestedDismiss, _: *Window, cx: *Cx) Element {
        if (!view.outer_open) return div().size_full();
        const inner = if (view.inner_open)
            div().id("inner_pop").tag("inner_pop").anchored().left(90).top(60).layer(.modal)
                .w(.{ .fixed = 80 }).h(.{ .fixed = 40 }).bg(.raised)
                .dismiss_outside().on_close(cx.listener(close_inner))
        else
            .none;
        return div().size_full()
            .child(div().id("outer_pop").tag("outer_pop").anchored().left(40).top(30).layer(.menu)
            .w(.{ .fixed = 160 }).h(.{ .fixed = 100 }).bg(.surface)
            .dismiss_outside().on_close(cx.listener(close_outer))
            .child(inner));
    }

    fn close_inner(view: *NestedDismiss, cx: *Cx) void {
        view.inner_open = false;
        cx.notify();
    }

    fn close_outer(view: *NestedDismiss, cx: *Cx) void {
        view.outer_open = false;
        cx.notify();
    }
};

test "elements: nested dismiss_outside closes only the inner popup on Escape" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var view: NestedDismiss = .{};
    const root: elements.Root(NestedDismiss) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, root);
    try expect(!view.inner_open);
    try expect(view.outer_open);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, root);
    try expect(!view.outer_open);
}

const ScrollThumbView = struct {
    rows: u32 = 12,
    const Cx = elements.Cx(ScrollThumbView);

    pub fn render(view: *ScrollThumbView, _: *elements.Window, _: *Cx) Element {
        var box = div().tag("scroll_box").flex_col().w(.{ .fixed = 200 }).h(.{ .fixed = 80 })
            .overflow_y_scroll();
        for (0..view.rows) |i| {
            const row = div().w(.grow).h(.{ .fixed = 20 }).child(text("row"));
            box = box.child(if (i == 0) row.tag("scroll_row_0") else row);
        }
        return div().size_full().child(box);
    }
};

test "elements: overflow_y_scroll draws a vertical thumb when content overflows" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 120 }, 1));
    defer t.deinit();
    var view: ScrollThumbView = .{ .rows = 12 };
    const root: elements.Root(ScrollThumbView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(std.mem.find(u8, t.recorded(), " tag=vbar_thumb\n") != null);
    const area = ctx.box_of(ctx.find_tag("scroll_box").?).?;
    const thumb_box = ctx.box_of(ctx.find_tag("vbar_thumb").?).?;
    const row_box = ctx.box_of(ctx.find_tag("scroll_row_0").?).?;
    try expect(thumb_box.x >= area.x and thumb_box.x + thumb_box.width <= area.x + area.width);
    try expect(thumb_box.height > 0 and thumb_box.height < area.height);
    try expect(row_box.x + row_box.width <= thumb_box.x - 3);
    // When content fits in the viewport, no vertical thumb is drawn and rows fill the width.
    view.rows = 2;
    _ = try t.settle(ctx, root);
    _ = try t.settle(ctx, root);
    try expect(std.mem.find(u8, t.recorded(), " tag=vbar_thumb\n") == null);
    const full_area = ctx.box_of(ctx.find_tag("scroll_box").?).?;
    const full_row = ctx.box_of(ctx.find_tag("scroll_row_0").?).?;
    try expect_equal(full_area.width, full_row.width);
}

test "elements: nested overflow_y_scroll chains wheel at top and bottom boundaries" {
    const NestedScrollView = struct {
        pub fn render(_: *@This(), _: *elements.Window, _: *elements.Cx(@This())) Element {
            const inner = div().tag("inner_scroll").flex_col().w(.{ .fixed = 160 })
                .h(.{ .fixed = 60 }).overflow_y_scroll();
            for (0..10) |i| {
                _ = inner.child(div().key(i).tag(if (i == 0) "inner_r0" else "")
                    .w(.grow).h(.{ .fixed = 20 }));
            }
            const outer = div().tag("outer_scroll").flex_col().w(.{ .fixed = 200 })
                .h(.{ .fixed = 120 }).overflow_y_scroll()
                .child(div().tag("outer_top").w(.grow).h(.{ .fixed = 40 }))
                .child(inner);
            for (0..10) |i| {
                _ = outer.child(div().key(100 + i).w(.grow).h(.{ .fixed = 20 }));
            }
            return outer;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 160 }, 1));
    defer t.deinit();
    var view: NestedScrollView = .{};
    const root: elements.Root(NestedScrollView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    // Move outer down by 1 line using outer_top (outside inner_scroll).
    const top_pt = ctx.box_of(ctx.find_tag("outer_top").?).?.center();
    const top_y0 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try t.push(.{ .wheel = .{ .position = top_pt, .delta = .{ .x = 0, .y = 1 } } });
    _ = try t.settle(ctx, root);
    const top_y1 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try expect(top_y1 < top_y0);

    // Inner is at top: wheel UP over inner must propagate to outer.
    const inner_pt = ctx.box_of(ctx.find_tag("inner_scroll").?).?.center();
    const inner_r0_y0 = ctx.box_of(ctx.find_tag("inner_r0").?).?.y;
    try t.push(.{ .wheel = .{ .position = inner_pt, .delta = .{ .x = 0, .y = -1 } } });
    _ = try t.settle(ctx, root);
    const top_y2 = ctx.box_of(ctx.find_tag("outer_top").?).?.y;
    try expect(top_y2 > top_y1);

    // Wheel DOWN over inner scrolls inner only; outer_top stays fixed.
    const inner_pt2 = ctx.box_of(ctx.find_tag("inner_scroll").?).?.center();
    const inner_r0_before = ctx.box_of(ctx.find_tag("inner_r0").?).?.y;
    t.clock_ms += 300; // A pause ends the wheel gesture.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 2 } } });
    _ = try t.settle(ctx, root);
    try expect(ctx.box_of(ctx.find_tag("inner_r0").?).?.y < inner_r0_before);
    try expect_equal(top_y2, ctx.box_of(ctx.find_tag("outer_top").?).?.y);

    // Scroll inner to bottom, then wheel DOWN again: must propagate to outer.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 20 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(top_y2, ctx.box_of(ctx.find_tag("outer_top").?).?.y);
    const inner_r0_bottom = ctx.box_of(ctx.find_tag("inner_r0").?).?.y;
    try expect(inner_r0_bottom < inner_r0_y0);

    t.clock_ms += 300; // A pause ends the wheel gesture.
    try t.push(.{ .wheel = .{ .position = inner_pt2, .delta = .{ .x = 0, .y = 2 } } });
    _ = try t.settle(ctx, root);
    try expect(ctx.box_of(ctx.find_tag("outer_top").?).?.y < top_y2);
}
