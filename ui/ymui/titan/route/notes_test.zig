//! The example app on the real drawing context: contexts, loads, errors, overlays and disk.
const std = @import("std");
const testing = std.testing;
const route = @import("route.zig");
const titan = @import("../root.zig");
const app = @import("notes/routes.zig").app;
const Services = @import("notes/services.zig");
const Note = @import("notes/note.zig");
const Harness = titan.testing.TestHarness(World);

const A: Services.NoteId = @fromBackingInt(0);
const B: Services.NoteId = @fromBackingInt(1);
const C: Services.NoteId = @fromBackingInt(2);

fn open(id: Services.NoteId) app.Route {
    return .{ .note = .{ .id = id } };
}

const World = struct {
    services: Services = .{},
    router: app.Router = undefined,
    /// The outside answers before each frame.
    answers: bool = true,

    fn start(world: *World, first: app.Route) !void {
        for ([_][]const u8{ "alpha", "beta", "gamma" }) |text| _ = try world.services.add(text);
        world.router = try .init(testing.allocator, &world.services, first);
    }

    pub fn run(world: *World, ctx: *titan.Context) app.Error!void {
        if (world.answers) world.services.answer();
        world.router.step();
        try world.router.draw(ctx);
        if (world.router.pending()) ctx.refresh(@src());
    }

    fn page(world: *World, id: Services.NoteId) error{NoPage}!*Note {
        const at = world.router.find(.note, .{ .id = id }) orelse return error.NoPage;
        return &world.router.store.pool(.note).slots[at].page;
    }
};

fn make_harness() !Harness {
    return .init(testing.allocator, .{ .reduce_motion = true });
}

/// Frames for a request, its loads and their answers.
fn settle(h: *Harness, world: *World) !void {
    for (0..3) |_| _ = try h.settle(world);
}

fn click(h: *Harness, world: *World, name: []const u8) !void {
    _ = try h.click(world, .by_role(.button, name));
    try settle(h, world);
}

fn count(h: *const Harness, name: []const u8) u32 {
    return h.snapshot.count(.{ .name = name });
}

fn see(h: *const Harness, name: []const u8) !void {
    if (count(h, name) != 0) return;
    std.debug.print("wanted {q}\n", .{name});
    return error.TextNotShown;
}

test "route: two notes are two contexts and the layout stays" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    defer world.router.deinit();
    world.router.step();
    try testing.expectEqual(2, world.services.started); // List and note started together.
    try settle(&h, &world);
    _ = try h.click(&world, .by_tag("draft"));
    _ = try h.type_text(&world, "my draft");
    try testing.expectEqualStrings("my draft", (try world.page(A)).draft.slice());
    try click(&h, &world, "beta");
    try testing.expectEqual(3, world.services.started); // The list did not load again.
    try testing.expectEqualStrings("", (try world.page(B)).draft.slice());
    try testing.expectEqual(0, count(&h, "my draft"));
    try click(&h, &world, "Back");
    try testing.expectEqual(A, world.router.route.note.id);
    try testing.expectEqualStrings("my draft", (try world.page(A)).draft.slice());
}

test "route: a late result does not reach another page" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(.empty);
    defer world.router.deinit();
    try settle(&h, &world);
    world.answers = false;
    world.router.nav().go(open(A));
    try settle(&h, &world);
    const at = world.router.find(.note, .{ .id = A }).?;
    const old = world.router.store.pool(.note).slots[at].ticket;
    world.router.nav().go(open(B));
    try settle(&h, &world);
    try testing.expectEqual(1, world.services.canceled);
    // An outside that ignores the cancel and answers the old ticket.
    world.services.calls[Services.CALLS_MAX - 1] = .{ .ticket = old, .note = A, .answered = true };
    try settle(&h, &world);
    try see(&h, "Loading");
    world.answers = true;
    try settle(&h, &world);
    try testing.expectEqualStrings("beta", (try h.find(.by_tag("text"), null)).name);
}

test "route: an error shows below the layout, and retry loads again" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(@fromBackingInt(9)));
    defer world.router.deinit();
    try settle(&h, &world);
    try see(&h, "Not found");
    world.services.offline = true;
    try click(&h, &world, "alpha");
    try see(&h, "Cannot load");
    try see(&h, "Settings"); // The window stays.
    try see(&h, "beta"); // The list stays.
    world.services.offline = false;
    try click(&h, &world, "Try again");
    try testing.expectEqualStrings("alpha", (try h.find(.by_tag("text"), null)).name);
}

test "route: over the limit a page keeps its saved value" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    defer world.router.deinit();
    try settle(&h, &world);
    (try world.page(A)).scroll = 40;
    (try world.page(A)).menu_open = true;
    try click(&h, &world, "beta");
    try testing.expectEqual(40, (try world.page(A)).scroll);
    try testing.expect((try world.page(A)).menu_open); // Two contexts: all of it is there.
    try click(&h, &world, "gamma");
    try testing.expectError(error.NoPage, world.page(A));
    try click(&h, &world, "alpha");
    try testing.expectEqual(40, (try world.page(A)).scroll);
    try testing.expect(!(try world.page(A)).menu_open);
}

test "route: a hover loads early in a free place only, and never evicts a page" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    defer world.router.deinit();
    try settle(&h, &world);
    const beta = try h.find(.by_role(.button, "beta"), null);
    _ = try h.settle_with(&world, &.{.{ .pointer_move = .{ .position = beta.center() } }});
    try settle(&h, &world);
    try testing.expectEqual(3, world.services.started);
    try testing.expectEqual(A, world.router.route.note.id);
    // The press draws the note in its first frame, with no load view.
    world.router.nav().go(open(B));
    _ = try h.frame(&world);
    try testing.expectEqualStrings("beta", (try h.find(.by_tag("text"), null)).name);
    (try world.page(A)).menu_open = true;
    const gamma = try h.find(.by_role(.button, "gamma"), null);
    _ = try h.settle_with(&world, &.{.{ .pointer_move = .{ .position = gamma.center() } }});
    try settle(&h, &world);
    try testing.expectEqual(3, world.services.started); // Both places are taken.
    try testing.expect((try world.page(A)).menu_open);
}

test "route: settings open over the page, and an event reaches a page off screen" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    defer world.router.deinit();
    try settle(&h, &world);
    try click(&h, &world, "Settings");
    try see(&h, "Look");
    try see(&h, "Save"); // The page stays below it.
    try click(&h, &world, "Close");
    try testing.expectEqual(0, count(&h, "Look"));
    try click(&h, &world, "beta");
    try testing.expect(world.router.deliver(.note, .{ .id = A }, .renamed));
    try testing.expectEqual(1, (try world.page(A)).renames);
    try testing.expect(!world.router.deliver(.note, .{ .id = C }, .renamed));
}

test "route: the last page and the saved values return after a restart, as text" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    try settle(&h, &world);
    try (try world.page(A)).draft.set("kept");
    try click(&h, &world, "beta");
    var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try world.router.write_state(&bytes.writer);
    world.router.deinit();
    try testing.expect(std.mem.find(u8, bytes.written(), "\"draft\":\"kept\"") != null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    world.router = try .init(testing.allocator, &world.services, .empty);
    defer world.router.deinit();
    try testing.expectEqual(0, try world.router.read_state(arena.allocator(), bytes.written()));
    try settle(&h, &world);
    try testing.expectEqual(B, world.router.route.note.id);
    try click(&h, &world, "alpha");
    try testing.expectEqualStrings("kept", (try world.page(A)).draft.slice());
}

test "route: a page gets a new identity and keeps its state" {
    var h = try make_harness();
    defer h.deinit();
    var world: World = .{};
    try world.start(open(A));
    defer world.router.deinit();
    try settle(&h, &world);
    (try world.page(A)).scroll = 7;
    const router = &world.router;
    try testing.expectError(error.UnknownKey, router.rekey(.note, .{ .id = B }, .{ .id = A }));
    try router.rekey(.note, .{ .id = A }, .{ .id = B });
    try testing.expectEqual(B, router.route.note.id);
    try testing.expectEqual(7, (try world.page(B)).scroll);
    try settle(&h, &world);
    try testing.expectEqualStrings("beta", (try h.find(.by_tag("text"), null)).name);
}

test "route: a steady frame does not allocate" {
    var counted: testing.FailingAllocator = .init(testing.allocator, .{});
    var h: Harness = try .init(counted.allocator(), .{ .reduce_motion = true });
    defer h.deinit();
    var world: World = .{};
    for ([_][]const u8{ "alpha", "beta" }) |text| _ = try world.services.add(text);
    world.router = try .init(counted.allocator(), &world.services, open(A));
    defer world.router.deinit();
    try settle(&h, &world);
    // `run_frame` alone: the harness itself allocates its picture of each frame.
    for (0..4) |_| _ = try titan.renderer.run_frame(h.ctx, &h.sim, &world);
    const before = counted.alloc_index;
    const drawn = world.router.draws;
    for (0..100) |_| _ = try titan.renderer.run_frame(h.ctx, &h.sim, &world);
    try testing.expectEqual(before, counted.alloc_index);
    try testing.expectEqual(drawn + 100, world.router.draws);
}

fn no_setup(_: *Services) void {}

test "route: each node of the example app keeps its state" {
    try testing.expectEqual(5, try route.test_kit.check_pages(app, testing.allocator, no_setup));
}
