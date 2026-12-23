//! The router alone, with a drawing context that only counts scopes: data, events, places and the
//! state file.
const std = @import("std");
const testing = std.testing;
const route = @import("route.zig");

const Services = struct {
    answers: bool = true,
    fail: bool = false,
    revision: u32 = 0,
    /// What the pages read in the last frame.
    layout_data: ?u32 = null,
    note_data: ?u32 = null,
    note_stale: bool = false,
    /// The window asks for its panel two times.
    twice: bool = false,
    loads: u32 = 0,
    /// The user sets this filter in the next draw of a note.
    filter: u32 = 0,
    /// The window draws these. `refused` is the one that had no place.
    terminals: []const u32 = &.{},
    refused: ?u32 = null,
    /// How many times a terminal was drawn.
    drawn: u32 = 0,
    /// The sum of the numbers of the terminals that their pages closed.
    closed: u32 = 0,

    pub fn cancel(_: *Services, _: route.Ticket) void {}
};

const Ui = struct {
    scopes: u32 = 0,
    scopes_max: u32 = 100,
    pub fn open_scope(ui: *Ui, _: u16, _: u16, _: u32) error{TooDeep}!u32 {
        if (ui.scopes == ui.scopes_max) return error.TooDeep;
        ui.scopes += 1;
        return 0;
    }
    pub fn close_scope(_: *Ui, _: u32) void {}
};

const app = route.App(Services, Ui, .layout(.window, Window, .{ .contexts = 1 }, &.{
    .page(.home, Home, .{ .contexts = 1 }),
    .page(.note, Note, .{ .contexts = 2, .saved = 2 }),
    .page(.big, Big, .{ .contexts = 2 }),
    .page(.list, List, .{ .contexts = 1 }),
    .page(.mixed, Mixed, .{ .contexts = 4 }),
    .panel(.side, Side, .{ .contexts = 1 }),
    .panel(.terminal, Terminal, .{ .contexts = 2 }),
    .overlay(.pop, Pop, .{ .contexts = 1 }),
}));

const Window = struct {
    const Cx = app.Cx(@This());
    pub const Data = struct { n: u32 };
    pub fn load(l: Cx.Load) route.LoadError!?Data {
        if (l.services.fail) return error.Offline;
        return if (l.services.answers) .{ .n = 5 } else null;
    }
    pub fn draw(_: *Window, cx: *Cx) Cx.Error!void {
        try cx.outlet();
        if (cx.services.twice) for (0..2) |_| try cx.panel(.side);
        for (cx.services.terminals) |id| {
            cx.panel(.{ .terminal = .{ .id = id } }) catch |err| switch (err) {
                error.NoPlace => cx.services.refused = id,
                else => |rest| return rest,
            };
        }
    }
    pub fn loading(_: *Window, _: *Cx.Early) Cx.Error!void {}
    pub fn failed(_: *Window, _: *Cx.Early, _: app.Failure) Cx.Error!void {}
};

const Home = struct {
    const Cx = app.Cx(@This());
    pub fn draw(_: *Home, _: *Cx) Cx.Error!void {}
};

/// A page with a load that waits for the data of its layout.
const List = struct {
    const Cx = app.Cx(@This());
    pub const Data = struct { n: u32 };
    pub const needs = .{Window};
    pub fn load(_: Cx.Load) route.LoadError!?Data {
        return .{ .n = 1 };
    }
    pub fn draw(_: *List, _: *Cx) Cx.Error!void {}
};

/// A panel that always loads.
const Side = struct {
    const Cx = app.Cx(@This());
    pub const Data = struct { n: u32 };
    pub fn load(_: Cx.Load) route.LoadError!?Data {
        return null;
    }
    pub fn draw(_: *Side, _: *Cx) Cx.Error!void {}
};

/// A panel that owns something in a service.
const Terminal = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { id: u32 };
    pub fn draw(_: *Terminal, cx: *Cx) Cx.Error!void {
        cx.services.drawn += 1;
    }
    pub fn deinit(_: *Terminal, d: Cx.Deinit) void {
        d.services.closed += d.params.id;
    }
};

const Pop = struct {
    const Cx = app.Cx(@This());
    pub const needs = .{Window};
    pub fn draw(_: *Pop, cx: *Cx) Cx.Error!void {
        cx.services.layout_data = cx.layout(Window).n;
    }
};

const Note = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { id: u32 };
    pub const Data = struct { text: []const u8, n: u32 };
    pub const Depends = struct { revision: u32, filter: u32 };
    pub const Event = union(enum) { add: u32 };
    pub const saved = .{.scroll};
    scroll: f32 = 0,
    busy: bool = false,
    filter: u32 = 0,
    pub fn pinned(note: *const Note) bool {
        return note.busy;
    }
    pub fn depends(note: *const Note, in: Cx.Inputs) Depends {
        return .{ .revision = in.services.revision, .filter = note.filter };
    }
    pub fn load(l: Cx.Load) route.LoadError!?Data {
        l.services.loads += @intFromBool(l.begin);
        if (l.services.fail) return error.Offline;
        const text = try l.arena.dupe(u8, "text");
        return if (l.services.answers) .{ .text = text, .n = 10 } else null;
    }
    pub fn receive(_: *Note, r: Cx.Receive) route.LoadError!void {
        if (r.event.add == 0) return error.Failed; // The page cannot use this one.
        r.data.n += r.event.add;
        r.data.text = try r.arena.print("{d}", .{r.data.n});
    }
    pub fn draw(note: *Note, cx: *Cx) Cx.Error!void {
        note.filter = cx.services.filter;
        cx.services.note_data = cx.data.n;
        cx.services.note_stale = cx.stale != null;
    }
};

const Big = struct {
    const Cx = app.Cx(@This());
    pub const Params = struct { id: u32 };
    pub const saved = .{.draft};
    draft: route.Text(200_000) = .{},
    pub fn draw(_: *Big, _: *Cx) Cx.Error!void {}
};

/// One field for each kind of value that a page can save.
const Mixed = struct {
    const Cx = app.Cx(@This());
    const Word = enum { one, two };
    const Open = enum(u64) { zero = 0, _ };
    const Shape = union(enum) { none, size: f64, at: struct { x: i64, y: ?u8 } };
    pub const Params = struct { id: u64, word: Word, open: Open, name: route.Text(6) };
    pub const saved = .{ .small, .large, .word, .open, .shape, .list, .bytes, .name, .maybe };
    small: f32 = 0,
    large: u64 = 0,
    word: Word = .one,
    open: Open = .zero,
    shape: Shape = .none,
    list: [3]i32 = @splat(0),
    bytes: [4]u8 = @splat(0),
    name: route.Text(8) = .{},
    maybe: ?bool = null,
    pub fn draw(_: *Mixed, _: *Cx) Cx.Error!void {}
};

fn frame(router: *app.Router) !void {
    var ui: Ui = .{};
    router.step();
    try router.draw(&ui);
}

/// Draws as an app does: only while `pending` asks for a frame. It returns the count.
fn settle(router: *app.Router) !u32 {
    for (0..8) |count| {
        if (!router.pending()) return @intCast(count);
        try frame(router);
    }
    return error.NeverSleeps;
}

fn note_at(id: u32) app.Route {
    return .{ .note = .{ .id = id } };
}

fn note_page(router: *app.Router, id: u32) !*Note {
    const at = router.find(.note, .{ .id = id }) orelse return error.NoSuchNote;
    return &router.store.pool(.note).slots[at].page;
}

test "router: an overlay without a load waits for the data of the layout that it needs" {
    for ([_]bool{ false, true }) |fail| {
        var services: Services = .{ .answers = false, .fail = fail };
        var router: app.Router = try .init(testing.allocator, &services, .home);
        defer router.deinit();
        router.nav().open(.pop);
        for (0..2) |_| try frame(&router);
        try testing.expectEqual(null, services.layout_data);
        services.answers = true;
        services.fail = false;
        router.nav().retry();
        try frame(&router);
        try testing.expectEqual(5, services.layout_data);
    }
}

test "router: a page in memory that was not used for a time keeps its place in the state file" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    (try note_page(&router, 1)).* = .{ .scroll = 11, .busy = true };
    for (2..6) |id| {
        router.nav().go(.home);
        for (0..3) |_| try frame(&router);
        router.nav().go(note_at(@intCast(id)));
        try frame(&router);
        try testing.expect(!router.refused);
    }
    var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try router.write_state(&bytes.writer);
    try testing.expect(std.mem.find(u8, bytes.written(), "\"id\":1}") != null);
}

test "router: a value that is not finite loses its own record only" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    (try note_page(&router, 1)).scroll = std.math.inf(f32);
    router.nav().go(note_at(2));
    try frame(&router);
    (try note_page(&router, 2)).scroll = 7;
    var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try router.write_state(&bytes.writer);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var again: app.Router = try .init(testing.allocator, &services, .home);
    defer again.deinit();
    try testing.expectEqual(0, try again.read_state(arena.allocator(), bytes.written()));
    try frame(&again);
    try testing.expectEqual(note_at(2), again.route);
    try testing.expectEqual(7, (try note_page(&again, 2)).scroll);
}

test "router: a state over the byte limit is an error of the writer" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    for (0..44) |id| {
        router.nav().go(.{ .big = .{ .id = @intCast(id) } });
        try frame(&router);
        const at = router.find(.big, .{ .id = @intCast(id) }) orelse return error.NoSuchPage;
        const draft = &router.store.pool(.big).slots[at].page.draft;
        draft.len = 200_000;
        @memset(&draft.bytes, 'x');
    }
    var bytes: std.Io.Writer.Allocating = .init(testing.allocator);
    defer bytes.deinit();
    try testing.expectError(error.StateTooLarge, router.write_state(&bytes.writer));
    // Nothing is written, so the caller does not keep a part of a file.
    try testing.expectEqual(0, bytes.written().len);
}

test "router: an event during a load goes to the data after it, one time" {
    const Case = enum { first_load, refresh, failed_refresh, left_refresh };
    for (std.enums.values(Case)) |case| {
        var services: Services = .{ .answers = case != .first_load };
        var router: app.Router = try .init(testing.allocator, &services, note_at(1));
        defer router.deinit();
        try frame(&router);
        services.answers = false;
        services.revision = 1;
        try frame(&router);
        try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 1 }));
        services.answers = true;
        services.fail = case == .failed_refresh;
        if (case == .left_refresh) {
            router.nav().go(.home);
            for (0..3) |_| try frame(&router);
            const at = router.find(.note, .{ .id = 1 }) orelse return error.NoSuchNote;
            try testing.expectEqualStrings("11", router.store.pool(.note).slots[at].data.text);
            continue;
        }
        for (0..2) |_| {
            try frame(&router);
            try testing.expectEqual(11, services.note_data);
        }
    }
}

test "router: a load that starts again has the events before it in its answer" {
    const Case = enum { answer, failed_refresh, first_load };
    for (std.enums.values(Case)) |case| {
        var services: Services = .{ .answers = case != .first_load };
        var router: app.Router = try .init(testing.allocator, &services, note_at(1));
        defer router.deinit();
        try frame(&router);
        services.answers = false;
        services.revision = 1;
        try frame(&router);
        try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 1 }));
        services.answers = true;
        services.revision = 2;
        services.fail = case == .failed_refresh;
        try frame(&router);
        const n: u32 = if (case == .failed_refresh) 11 else 10;
        try testing.expectEqual(n, services.note_data);
    }
}

test "router: with more events than one load keeps, the load runs again" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    for ([_]u32{ route.EVENTS_KEPT_MAX, route.EVENTS_KEPT_MAX + 1 }, 1..) |count, revision| {
        services.answers = false;
        services.revision = @intCast(revision);
        try frame(&router);
        for (0..count) |_|
            try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 1 }));
        services.answers = true;
        services.loads = 0;
        try frame(&router);
        try testing.expectEqual(10 + route.EVENTS_KEPT_MAX, services.note_data);
        for (0..2) |_| try frame(&router);
        try testing.expectEqual(@intFromBool(count > route.EVENTS_KEPT_MAX), services.loads);
    }
}

test "router: an event that the page cannot take starts the load again" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 0 }));
    for (0..2) |_| {
        try frame(&router);
        try testing.expectEqual(2, services.loads);
        try testing.expect(!services.note_stale);
    }
}

test "router: an event over the limit asks for the frame that loads again" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    services.answers = false;
    services.revision = 1;
    try frame(&router);
    for (0..route.EVENTS_KEPT_MAX + 1) |_|
        try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 1 }));
    // The service wakes the app for its answer only when it has one.
    try testing.expect(!router.pending());
    services.answers = true;
    services.loads = 0;
    try frame(&router);
    try testing.expectEqual(1, try settle(&router));
    try testing.expectEqual(1, services.loads);
    try testing.expectEqual(10, services.note_data);
}

test "router: a page off screen that must load again lets the window sleep" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    router.nav().go(.home);
    try testing.expectEqual(1, try settle(&router));
    services.loads = 0;
    try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 0 }));
    try testing.expectEqual(0, try settle(&router));
    router.nav().go(note_at(1));
    try testing.expectEqual(1, try settle(&router));
    try testing.expectEqual(1, services.loads);
}

test "router: a page that waits for its layout lets the window sleep" {
    var services: Services = .{ .answers = false };
    var router: app.Router = try .init(testing.allocator, &services, .list);
    defer router.deinit();
    try frame(&router);
    try testing.expectEqual(0, try settle(&router));
}

test "router: a page that changes the input of its load asks for a frame" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    services.filter = 1;
    services.loads = 0;
    try frame(&router);
    try testing.expectEqual(1, try settle(&router));
    try testing.expectEqual(1, services.loads);
}

test "router: an event for a page on screen asks for one frame" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    try testing.expect(router.deliver(.note, .{ .id = 1 }, .{ .add = 1 }));
    try testing.expectEqual(1, try settle(&router));
    try testing.expectEqual(11, services.note_data);
}

test "router: a rekey asks for one frame, also with no load" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, .{ .big = .{ .id = 1 } });
    defer router.deinit();
    try frame(&router);
    try router.rekey(.big, .{ .id = 1 }, .{ .id = 2 });
    try testing.expectEqual(1, try settle(&router));
}

test "router: a panel that gets its place in the next frame asks for that frame" {
    var services: Services = .{ .terminals = &.{ 1, 2 } };
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    try frame(&router);
    // The two places are of the last frame, so the first draw refuses.
    services.terminals = &.{ 3, 4 };
    try frame(&router);
    try testing.expectEqual(4, services.refused);
    services.refused = null;
    try testing.expectEqual(1, try settle(&router));
    try testing.expectEqual(null, services.refused);
    // One too many is a refusal that no frame changes.
    services.terminals = &.{ 3, 4, 5 };
    try frame(&router);
    try testing.expectEqual(5, services.refused);
    try testing.expectEqual(0, try settle(&router));
}

test "router: a panel with no place and a full drawing context have different errors" {
    var services: Services = .{ .terminals = &.{ 1, 2, 3 } };
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    try frame(&router);
    try testing.expectEqual(3, services.refused);
    services = .{ .terminals = &.{ 1, 2 } };
    var ui: Ui = .{ .scopes_max = 3 };
    router.step();
    try testing.expectError(error.TooDeep, router.draw(&ui));
    try testing.expectEqual(null, services.refused);
}

test "router: a page that goes out closes what it owns in a service" {
    var services: Services = .{ .terminals = &.{ 1, 2 } };
    {
        var router: app.Router = try .init(testing.allocator, &services, .home);
        defer router.deinit();
        try frame(&router);
        services.terminals = &.{};
        for (0..3) |_| try frame(&router);
        try testing.expectEqual(0, services.closed);
        services.terminals = &.{40};
        try frame(&router);
        try testing.expectEqual(1, services.closed);
    }
    try testing.expectEqual(43, services.closed);
}

test "router: a page that failed loads again when it opens again" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    try frame(&router);
    services.fail = true;
    router.nav().go(note_at(1));
    try frame(&router);
    router.nav().go(.home);
    router.nav().prepare(note_at(2)); // This one fails before the user opens it.
    for (0..3) |_| try frame(&router);
    services.fail = false;
    for ([_]u32{ 1, 2 }) |id| {
        services.note_data = null;
        router.nav().go(note_at(id));
        try frame(&router);
        try testing.expectEqual(10, services.note_data);
    }
}

test "router: a loading panel that is asked for twice is drawn once" {
    var services: Services = .{ .twice = true };
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    var ui: Ui = .{};
    router.step();
    try router.draw(&ui);
    try testing.expectEqual(3, ui.scopes); // The window, the page and the panel.
}

test "router: a panel that is asked for twice is drawn once" {
    var services: Services = .{ .terminals = &.{ 1, 1 } };
    var router: app.Router = try .init(testing.allocator, &services, .home);
    defer router.deinit();
    try frame(&router);
    try testing.expectEqual(1, services.drawn);
}

test "router: a key that a hover only prepared gives way to a rekey" {
    var services: Services = .{};
    var router: app.Router = try .init(testing.allocator, &services, note_at(1));
    defer router.deinit();
    try frame(&router);
    (try note_page(&router, 1)).scroll = 3;
    router.nav().prepare(note_at(7));
    try frame(&router);
    try router.rekey(.note, .{ .id = 1 }, .{ .id = 7 });
    try frame(&router);
    try testing.expectEqual(note_at(7), router.route);
    try testing.expectEqual(3, (try note_page(&router, 7)).scroll);
    try testing.expectEqual(null, router.find(.note, .{ .id = 1 }));
    // A page that was on screen keeps its key.
    router.nav().go(note_at(2));
    try frame(&router);
    const refused = router.rekey(.note, .{ .id = 7 }, .{ .id = 2 });
    try testing.expectError(error.KeyInUse, refused);
    try testing.expect(router.find(.note, .{ .id = 7 }) != null);
}

test "router: no memory in a load is a failed load, and a retry gives the data" {
    for (1..8) |at| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
        var services: Services = .{};
        var router: app.Router = try .init(failing.allocator(), &services, note_at(1));
        defer router.deinit();
        try frame(&router);
        services.revision = 1;
        try frame(&router);
        for ([_]u32{ 2, 3 }) |id| {
            router.nav().go(note_at(id));
            try frame(&router);
        }
        failing.fail_index = std.math.maxInt(usize);
        router.nav().retry();
        try frame(&router);
        try testing.expectEqual(10, services.note_data);
        try testing.expect(!services.note_stale);
    }
    var none: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    var services: Services = .{};
    try testing.expectError(error.OutOfMemory, app.Router.init(none.allocator(), &services, .home));
}

/// Any value of `T`, also floats that are not finite and text that is not UTF-8.
fn any(comptime T: type, random: std.Random) T {
    if (T == route.Text(6) or T == route.Text(8)) {
        var text: T = .{};
        text.len = random.uintAtMost(u32, text.bytes.len);
        const plain = random.boolean();
        for (text.bytes[0..text.len]) |*byte|
            byte.* = if (plain) random.intRangeAtMost(u8, 0, 127) else random.int(u8);
        return text;
    }
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => return random.boolean(),
        .int => return random.int(T),
        .float => |info| return @bitCast(random.int(@Int(.unsigned, info.bits))),
        .optional => |info| return if (random.boolean()) any(info.child, random) else null,
        .array => |info| {
            var items: T = undefined;
            for (&items) |*item| item.* = any(info.child, random);
            return items;
        },
        .@"enum" => |info| {
            if (info.mode == .exhaustive) return random.enumValue(T);
            return @fromBackingInt(random.int(info.tag_type));
        },
        .@"union" => switch (random.enumValue(std.meta.Tag(T))) {
            inline else => |tag| return @unionInit(
                T,
                @tagName(tag),
                any(@FieldType(T, @tagName(tag)), random),
            ),
        },
        .@"struct" => |info| {
            var value: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field|
                @field(value, name) = any(Field, random);
            return value;
        },
        else => comptime unreachable,
    }
}

test "router: read_state reads each state that write_state writes" {
    var prng: std.Random.DefaultPrng = .init(0x7469_7461);
    const random = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..200) |_| {
        _ = arena.reset(.retain_capacity);
        var services: Services = .{};
        var router: app.Router = try .init(testing.allocator, &services, .home);
        defer router.deinit();
        for (0..6) |_| {
            const key = any(Mixed.Params, random);
            router.nav().go(.{ .mixed = key });
            try frame(&router);
            const at = router.find(.mixed, key) orelse return error.NoSuchPage;
            router.store.pool(.mixed).slots[at].page = any(Mixed, random);
        }
        var first: std.Io.Writer.Allocating = .init(arena.allocator());
        try router.write_state(&first.writer);
        var again: app.Router = try .init(testing.allocator, &services, .home);
        defer again.deinit();
        try testing.expectEqual(0, try again.read_state(arena.allocator(), first.written()));
        try testing.expectEqual(router.route, again.route);
        // The same records in the same order: a value that changed on its way shows here.
        var second: std.Io.Writer.Allocating = .init(arena.allocator());
        try again.write_state(&second.writer);
        try testing.expectEqualStrings(first.written(), second.written());
    }
}
