//! The router on the shape of ymir: a session is a page, a project page takes a tab, a list is a
//! layout, and a page can be drawn beside its layout.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const route = @import("route.zig");
const titan = @import("../root.zig");
const Harness = titan.testing.TestHarness(World);

const ProjectId = enum(u32) { none = 0, _ };
const SessionId = enum(u32) { _ };
const SessionKey = union(enum) { draft: ProjectId, session: SessionId };
const Tab = enum { runs, changes };

const Services = struct {
    /// What the server gives a new session.
    created: SessionId = @fromBackingInt(7),
    revision: u32 = 0,
    answers: bool = true,
    asked: u32 = 0,
    canceled: u32 = 0,
    /// The diff fails while it draws.
    broken: bool = false,

    pub fn cancel(services: *Services, _: route.Ticket) void {
        services.canceled += 1;
    }
};

const Window = struct {
    const Cx = app.Cx(@This());
    pub fn draw(_: *Window, cx: *Cx) Cx.Error!void {
        _ = try titan.box_begin(cx.ui, @src(), .{ .direction = .column, .width = .grow });
        defer titan.box_end(cx.ui);
        try cx.outlet();
    }
    pub fn loading(_: *Window, cx: *Cx.Early) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "loading", .{});
    }
    pub fn failed(_: *Window, cx: *Cx.Early, failure: app.Failure) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), @errorName(failure.err), .{});
    }
};

/// A page that owns memory.
const Start = struct {
    const Cx = app.Cx(@This());
    pub const saved = .{};
    owned: Owned = .{},
    const Owned = struct {
        bytes: std.ArrayList(u8) = .empty,
        pub fn deinit(owned: *Owned, gpa: Allocator) void {
            owned.bytes.deinit(gpa);
        }
        /// `check_pages` has no allocator to give: the list stays empty in it.
        pub fn change_for_test(_: *Owned) void {}
    };
    pub fn deinit(start: *Start, gpa: Allocator) void {
        start.owned.deinit(gpa);
    }
    pub fn draw(_: *Start, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "start", .{});
    }
};

const Session = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { session: SessionKey };
    pub const saved = .{.beside};
    /// The run that the page shows next to the chat.
    beside: ?u32 = null,
    pub fn draw(session: *Session, cx: *Cx) Cx.Error!void {
        if (cx.params.session == .draft) {
            // The server made the session: the page continues under its id.
            cx.nav.replace(.{ .chat = .{ .session = .{ .session = cx.services.created } } });
        }
        try cx.outlet();
        if (session.beside) |run| try cx.panel(.{ .subagent = .{ .run = run } });
        try cx.panel(.diff);
    }
};

/// Saves less than its fields: the list position returns, on whole rows.
const Chat = struct {
    const Cx = app.Cx(@This());
    pub const Saved = struct { row: u32 };
    row: u32 = 0,
    offset: f32 = 0,
    busy: bool = false,
    pub fn save(chat: *const Chat) Saved {
        return .{ .row = chat.row };
    }
    pub fn restore(chat: *Chat, value: Saved) void {
        chat.row = value.row;
    }
    pub fn pinned(chat: *const Chat) bool {
        return chat.busy;
    }
    pub fn draw(_: *Chat, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "chat", .{});
    }
};

const Runs = struct {
    const Cx = app.Cx(@This());
    pub const saved = .{.picked};
    picked: u32 = 0,
    pub fn draw(_: *Runs, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "runs", .{});
        try cx.outlet();
    }
};

const RunsHome = struct {
    const Cx = app.Cx(@This());
    pub fn draw(_: *RunsHome, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "pick a run", .{});
    }
};

const Subagent = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { run: u32 };
    pub const Data = struct { revision: u32 };
    pub const Depends = struct { revision: u32 };
    pub fn depends(_: *const Subagent, in: Cx.Inputs) Depends {
        return .{ .revision = in.services.revision };
    }
    pub fn load(l: Cx.Load) route.LoadError!?Data {
        if (l.begin) l.services.asked += 1;
        return if (l.services.answers) .{ .revision = l.depends.revision } else null;
    }
    pub fn draw(_: *Subagent, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "subagent", .{});
    }
};

const Diff = struct {
    const Cx = app.Cx(@This());
    pub fn draw(_: *Diff, cx: *Cx) Cx.Error!void {
        _ = try titan.box_begin(cx.ui, @src(), .{});
        if (cx.services.broken) return error.CapacityExceeded;
        defer titan.box_end(cx.ui);
        _ = try titan.label(cx.ui, @src(), "diff", .{});
    }
};

const Project = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { project: ProjectId, tab: Tab };
    pub fn draw(_: *Project, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), @tagName(cx.params.tab), .{});
    }
};

const Terminal = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { terminal: u32 };
    pub const saved = .{};
    alive: bool = true,
    pub fn pinned(terminal: *const Terminal) bool {
        return terminal.alive;
    }
    pub fn draw(_: *Terminal, cx: *Cx) Cx.Error!void {
        _ = try titan.label(cx.ui, @src(), "terminal", .{});
    }
};

const app = route.App(Services, titan.Context, .layout(.window, Window, .{ .contexts = 1 }, &.{
    .page(.start, Start, .{ .contexts = 1 }),
    .layout(.session, Session, .{ .contexts = 3 }, &.{
        .page(.chat, Chat, .{ .contexts = 3 }),
        .layout(.runs, Runs, .{ .contexts = 2 }, &.{
            .page(.runs_home, RunsHome, .{ .contexts = 2 }),
        }),
        .page(.subagent, Subagent, .{ .contexts = 4 }),
        .panel(.diff, Diff, .{ .contexts = 2 }),
    }),
    .page(.project, Project, .{}),
    .page(.terminal, Terminal, .{ .contexts = 2 }),
}));

fn sid(id: u32) SessionKey {
    return .{ .session = @fromBackingInt(id) };
}

const World = struct {
    services: Services = .{},
    router: app.Router = undefined,

    pub fn run(world: *World, ctx: *titan.Context) app.Error!void {
        world.router.step();
        try world.router.draw(ctx);
    }
};

/// One frame, and the texts that it shows.
fn frame(h: *Harness, world: *World, expected: []const u8) !void {
    _ = try h.frame(world);
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(testing.allocator);
    for (0..h.snapshot.nodes.len) |i| {
        const view = h.snapshot.view(@fromBackingInt(@as(u32, @intCast(i))));
        if (view.role != .text) continue;
        try shown.print(testing.allocator, "{s}\n", .{view.name});
    }
    try testing.expectEqualStrings(expected, shown.items);
}

test "route: panels, nested layouts, and a page beside its layout" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{ .chat = .{ .session = sid(1) } });
    defer router.deinit();
    try frame(&h, &world, "chat\ndiff\n");
    const at = router.find(.session, .{ .session = sid(1) }).?;
    router.store.pool(.session).slots[at].page.beside = 42;
    try frame(&h, &world, "chat\nsubagent\ndiff\n");
    router.nav().go(.{ .subagent = .{ .session = sid(1), .run = 42 } });
    // The run is the main page now, so the panel does not draw it a second time.
    try frame(&h, &world, "subagent\ndiff\n");
    router.nav().go(.{ .runs_home = .{ .session = sid(1) } });
    try frame(&h, &world, "runs\npick a run\nsubagent\ndiff\n");
    router.nav().back();
    router.step();
    try testing.expectEqual(42, router.route.subagent.run);
}

test "route: a new chat is replaced by the session that the server made" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{
        .chat = .{ .session = .{ .draft = .none } },
    });
    defer router.deinit();
    try frame(&h, &world, "chat\ndiff\n");
    try frame(&h, &world, "chat\ndiff\n");
    try testing.expectEqual(7, @backingInt(router.route.chat.session.session));
    router.nav().back();
    router.step();
    try testing.expectEqual(7, @backingInt(router.route.chat.session.session));
}

test "route: a saved field returns when the page is back, and the project tab is a parameter" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{
        .runs_home = .{ .session = sid(1) },
    });
    defer router.deinit();
    try frame(&h, &world, "runs\npick a run\ndiff\n");
    const at = router.find(.runs, .{ .session = sid(1) }).?;
    router.store.pool(.runs).slots[at].page.picked = 5;
    for (2..4) |id| {
        router.nav().go(.{ .runs_home = .{ .session = sid(@intCast(id)) } });
        try frame(&h, &world, "runs\npick a run\ndiff\n");
    }
    try testing.expectEqual(null, router.find(.runs, .{ .session = sid(1) }));
    router.nav().go(.{ .project = .{ .project = @fromBackingInt(1), .tab = .changes } });
    try frame(&h, &world, "changes\n");
    router.nav().go(.{ .runs_home = .{ .session = sid(1) } });
    try frame(&h, &world, "runs\npick a run\ndiff\n");
    const back = router.find(.runs, .{ .session = sid(1) }).?;
    try testing.expectEqual(5, router.store.pool(.runs).slots[back].page.picked);
}

test "route: a page that saves its own type returns with that value only" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{ .chat = .{ .session = sid(1) } });
    defer router.deinit();
    try frame(&h, &world, "chat\ndiff\n");
    const first = router.find(.chat, .{ .session = sid(1) }).?;
    router.store.pool(.chat).slots[first].page = .{ .row = 31, .offset = 0.5 };
    for (2..5) |id| {
        router.nav().go(.{ .chat = .{ .session = sid(@intCast(id)) } });
        try frame(&h, &world, "chat\ndiff\n");
    }
    try testing.expectEqual(null, router.find(.chat, .{ .session = sid(1) }));
    router.nav().go(.{ .chat = .{ .session = sid(1) } });
    try frame(&h, &world, "chat\ndiff\n");
    const back = router.find(.chat, .{ .session = sid(1) }).?;
    const page = router.store.pool(.chat).slots[back].page;
    try testing.expectEqual(Chat{ .row = 31, .offset = 0 }, page);
}

test "route: a refresh that stopped keeps the old data and loads again" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    const run: app.Route = .{ .subagent = .{ .session = sid(1), .run = 3 } };
    router.* = try .init(testing.allocator, &world.services, run);
    defer router.deinit();
    try frame(&h, &world, "subagent\ndiff\n");
    try testing.expectEqual(1, world.services.asked);
    world.services.answers = false;
    world.services.revision = 1;
    try frame(&h, &world, "subagent\ndiff\n"); // The old data stays while it loads.
    try testing.expectEqual(2, world.services.asked);
    router.nav().go(.start);
    for (0..3) |_| try frame(&h, &world, "start\n");
    try testing.expectEqual(1, world.services.canceled);
    world.services.answers = true;
    router.nav().go(run);
    try frame(&h, &world, "subagent\ndiff\n");
    try testing.expectEqual(3, world.services.asked);
    const at = router.find(.subagent, .{ .session = sid(1), .run = 3 }).?;
    try testing.expectEqual(1, router.store.pool(.subagent).slots[at].data.revision);
    try frame(&h, &world, "subagent\ndiff\n");
    try testing.expectEqual(3, world.services.asked); // A result that is ready stays.
}

test "route: a full pool of live terminals is an error, not a lost terminal" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{ .terminal = .{ .terminal = 1 } });
    defer router.deinit();
    try frame(&h, &world, "terminal\n");
    try testing.expect(router.has_place(.terminal, .{ .terminal = 2 }));
    router.nav().go(.{ .terminal = .{ .terminal = 2 } });
    try frame(&h, &world, "terminal\n");
    // The app asks this before it starts a program.
    try testing.expect(!router.has_place(.terminal, .{ .terminal = 3 }));
    router.nav().go(.{ .terminal = .{ .terminal = 3 } });
    try frame(&h, &world, "terminal\n");
    try testing.expect(router.refused);
    try testing.expectEqual(2, router.route.terminal.terminal);
    router.nav().go(.{ .terminal = .{ .terminal = 1 } });
    try frame(&h, &world, "terminal\n");
    try testing.expect(!router.refused);
    const at = router.find(.terminal, .{ .terminal = 1 }).?;
    router.store.pool(.terminal).slots[at].page.alive = false;
    router.nav().go(.{ .terminal = .{ .terminal = 2 } });
    // The first terminal stays while a frame can still show it.
    for (0..2) |_| try frame(&h, &world, "terminal\n");
    router.nav().go(.{ .terminal = .{ .terminal = 3 } });
    try frame(&h, &world, "terminal\n");
    try testing.expectEqual(3, router.route.terminal.terminal);
}

test "route: a page that fails to draw leaves no open box or id scope" {
    var h: Harness = try .init(testing.allocator, .{});
    defer h.deinit();
    var world: World = .{ .services = .{ .broken = true } };
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .{ .chat = .{ .session = sid(1) } });
    defer router.deinit();
    try testing.expectError(error.CapacityExceeded, h.frame(&world));
    world.services.broken = false;
    try frame(&h, &world, "chat\ndiff\n");
}

test "route: a page that owns memory releases it" {
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .start);
    defer router.deinit();
    router.step();
    const at = router.find(.start, {}).?;
    const start = &router.store.pool(.start).slots[at].page;
    try start.owned.bytes.appendSlice(testing.allocator, "held");
}

test "route: a damaged state file is refused, and unknown records are dropped" {
    var world: World = .{};
    const router = &world.router;
    router.* = try .init(testing.allocator, &world.services, .start);
    defer router.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\{"version":1,"route":{"gone":{"id":3}},
        \\"pages":[{"node":"gone","version":0,"key":null,"saved":null}]}
    ;
    try testing.expectEqual(2, try router.read_state(arena.allocator(), text));
    try testing.expect(router.route == .start);
    for ([_][]const u8{ "not json", "[]", "{\"version\":99}", "" }) |bad|
        try testing.expectError(error.BadState, router.read_state(arena.allocator(), bad));
    // A correct file with spaces after it: read at the limit, refused one byte over it.
    const large = try testing.allocator.alloc(u8, route.STATE_BYTES_MAX + 1);
    defer testing.allocator.free(large);
    @memset(large, ' ');
    @memcpy(large[0..text.len], text);
    const at_limit = large[0..route.STATE_BYTES_MAX];
    try testing.expectEqual(2, try router.read_state(arena.allocator(), at_limit));
    try testing.expectError(error.BadState, router.read_state(arena.allocator(), large));
    router.step();
}

const ScopeError = @typeInfo(@typeInfo(@TypeOf(titan.Context.open_scope)).@"fn".return_type.?)
    .error_union.error_set;

/// Asks for one id on one source line in some scopes.
const Scopes = struct {
    first: titan.Id = .none,
    again: titan.Id = .none,
    other: titan.Id = .none,
    outside: titan.Id = .none,
    opened: u32 = 0,

    pub fn run(scopes: *Scopes, ctx: *titan.Context) ScopeError!void {
        scopes.first = try id_in(ctx, 1);
        scopes.again = try id_in(ctx, 1);
        scopes.other = try id_in(ctx, 2);
        scopes.outside = id_here(ctx);
        const outer = try ctx.open_scope(0, 0, 0);
        defer ctx.close_scope(outer); // It ends the scopes in it too.
        scopes.opened = 1;
        while (ctx.open_scope(0, 0, scopes.opened)) |_| {
            scopes.opened += 1;
        } else |err| if (err != error.TooDeep) return err;
    }

    fn id_in(ctx: *titan.Context, generation: u32) ScopeError!titan.Id {
        const mark = try ctx.open_scope(3, 0, generation);
        defer ctx.close_scope(mark);
        return id_here(ctx);
    }

    fn id_here(ctx: *titan.Context) titan.Id {
        return ctx.id_seed();
    }
};

test "route: an id scope gives one instance the same ids and another instance others" {
    var scopes: Scopes = .{};
    var harness: titan.testing.TestHarness(Scopes) = try .init(testing.allocator, .{});
    defer harness.deinit();
    for (0..2) |_| {
        _ = try harness.frame(&scopes);
        try testing.expectEqual(scopes.first, scopes.again);
        try testing.expect(scopes.first != scopes.other);
        try testing.expect(scopes.first != scopes.outside);
        try testing.expectEqual(32, scopes.opened);
    }
}

fn no_setup(_: *Services) void {}

test "route: each node of the session tree keeps its state" {
    try testing.expectEqual(10, try route.test_kit.check_pages(app, testing.allocator, no_setup));
}

/// Two instances of one page. Each keeps a value at the top of its `draw`, in no control.
const TwoInstances = struct {
    runtime: *titan.Runtime,
    seen: [2]u32 = @splat(0),
    first: bool = true,
    pub fn run(two: *TwoInstances, ctx: *titan.Context) !void {
        var core = two.runtime.begin_frame(ctx, null);
        defer _ = two.runtime.end_frame();
        for (&two.seen, 0..) |*seen, slot| {
            const mark = try ctx.open_scope(1, @intCast(slot), 0);
            defer ctx.close_scope(mark);
            const value = try core.use_state(u32, 0);
            if (two.first and slot == 0) value.* = 7;
            seen.* = value.*;
        }
        two.first = false;
    }
};

test "route: a value of use_state at the top of draw belongs to one instance" {
    var h: titan.testing.TestHarness(TwoInstances) = try .init(testing.allocator, .{});
    defer h.deinit();
    var runtime: titan.Runtime = try .init(testing.allocator, .{});
    defer runtime.deinit(testing.allocator);
    var two: TwoInstances = .{ .runtime = &runtime };
    for (0..2) |_| {
        _ = try h.frame(&two);
        try testing.expectEqual([2]u32{ 7, 0 }, two.seen);
    }
}
