//! NavStack: a bounded stack of routes. A route shows as a `full` page or as a `modal` over
//! the page under it; the root is always a `full` page and never pops. `PageCache` keeps the
//! retained state of recent pages (scroll, selection) by route, least recently used out first,
//! so a page that comes back finds its state. Storage is fixed; no call allocates.

const std = @import("std");
const assert = std.debug.assert;

/// How a route shows: a whole page, or a modal over the topmost `full` page under it.
pub const Presentation = enum(u8) { full, modal };

pub const Error = error{CapacityExceeded};

pub fn NavStack(comptime Route: type, comptime MAX_DEPTH: usize) type {
    comptime assert(MAX_DEPTH > 0);
    comptime assert(MAX_DEPTH <= std.math.maxInt(u32));
    return struct {
        entries: [MAX_DEPTH]Entry,
        len: u32,

        const Stack = @This();
        pub const depth_max: u32 = MAX_DEPTH;

        pub const Entry = struct {
            route: Route,
            presentation: Presentation,
        };

        pub fn init(root: Route) Stack {
            var stack: Stack = .{ .entries = undefined, .len = 1 };
            stack.entries[0] = .{ .route = root, .presentation = .full };
            return stack;
        }

        /// Shows `route` on top. At `MAX_DEPTH` routes it is `error.CapacityExceeded` and the
        /// stack does not change.
        pub fn push(stack: *Stack, route: Route, presentation: Presentation) Error!void {
            if (stack.len == MAX_DEPTH) return error.CapacityExceeded;
            stack.entries[stack.len] = .{ .route = route, .presentation = presentation };
            stack.len += 1;
        }

        /// Removes the top entry and returns it; null at the root.
        pub fn pop(stack: *Stack) ?Entry {
            if (!stack.can_pop()) return null;
            stack.len -= 1;
            return stack.entries[stack.len];
        }

        /// Swaps the route of the top entry and keeps its presentation (the root stays `full`).
        /// Returns the old route.
        pub fn replace(stack: *Stack, route: Route) Route {
            assert(stack.len >= 1);
            const top = &stack.entries[stack.len - 1];
            const old = top.route;
            top.route = route;
            return old;
        }

        /// Removes every entry over the root; returns how many went.
        pub fn pop_to_root(stack: *Stack) u32 {
            assert(stack.len >= 1);
            const popped = stack.len - 1;
            stack.len = 1;
            return popped;
        }

        pub fn current(stack: *const Stack) Entry {
            assert(stack.len >= 1);
            return stack.entries[stack.len - 1];
        }

        /// The topmost `full` entry: the page that shows under the modals on top of it.
        pub fn page(stack: *const Stack) Entry {
            var index = stack.len;
            while (index > 0) {
                index -= 1;
                if (stack.entries[index].presentation == .full) return stack.entries[index];
            }
            unreachable; // The root is `full`.
        }

        /// The modal entries over `page()`, bottom first.
        pub fn modals(stack: *const Stack) []const Entry {
            var index = stack.len;
            while (index > 0) {
                index -= 1;
                if (stack.entries[index].presentation == .full) break;
            }
            return stack.entries[index + 1 .. stack.len];
        }

        pub fn depth(stack: *const Stack) u32 {
            return stack.len;
        }

        pub fn can_pop(stack: *const Stack) bool {
            return stack.len > 1;
        }

        /// All entries, root first.
        pub fn items(stack: *const Stack) []const Entry {
            return stack.entries[0..stack.len];
        }
    };
}

/// A fixed cache of `PageState` by route. `get_or_put` and `get` mark a page as just used;
/// `put` on a full cache evicts the least recently used page and returns its route.
pub fn PageCache(comptime Route: type, comptime PageState: type, comptime CAPACITY: usize) type {
    comptime assert(CAPACITY > 0);
    comptime assert(CAPACITY <= std.math.maxInt(u32));
    return struct {
        routes: [CAPACITY]Route = undefined,
        states: [CAPACITY]PageState = undefined,
        /// The use tick of each slot; 0 is an empty slot.
        used: [CAPACITY]u64 = @splat(0),
        tick: u64 = 0,

        const Cache = @This();
        pub const capacity: u32 = CAPACITY;
        pub const empty: Cache = .{};

        pub const Entry = struct {
            state: *PageState,
            /// The route that went out to make room, or null.
            evicted: ?Route,
            /// The state was made from `initial` in this call.
            created: bool,
        };

        /// The state of `route` and marks it used, or null.
        pub fn get(cache: *Cache, route: Route) ?*PageState {
            const index = cache.find(route) orelse return null;
            cache.touch(index);
            return &cache.states[index];
        }

        /// The state of `route`; a missing route gets `initial`, evicting the least recently
        /// used route when the cache is full.
        pub fn get_or_put(cache: *Cache, route: Route, initial: PageState) Entry {
            if (cache.find(route)) |index| {
                cache.touch(index);
                return .{ .state = &cache.states[index], .evicted = null, .created = false };
            }
            const index = cache.free_or_oldest();
            const evicted: ?Route = if (cache.used[index] != 0) cache.routes[index] else null;
            cache.routes[index] = route;
            cache.states[index] = initial;
            cache.touch(index);
            return .{ .state = &cache.states[index], .evicted = evicted, .created = true };
        }

        /// Stores `state` for `route`; returns the evicted route, or null.
        pub fn put(cache: *Cache, route: Route, state: PageState) ?Route {
            const entry = cache.get_or_put(route, state);
            entry.state.* = state;
            return entry.evicted;
        }

        /// Drops the state of `route`; returns whether it was there.
        pub fn remove(cache: *Cache, route: Route) bool {
            const index = cache.find(route) orelse return false;
            cache.used[index] = 0;
            return true;
        }

        pub fn count(cache: *const Cache) u32 {
            var out: u32 = 0;
            for (cache.used) |tick| out += @intFromBool(tick != 0);
            return out;
        }

        pub fn clear(cache: *Cache) void {
            cache.used = @splat(0);
        }

        fn find(cache: *const Cache, route: Route) ?u32 {
            for (cache.used, 0..) |tick, index| {
                if (tick == 0) continue;
                if (std.meta.eql(cache.routes[index], route)) return @intCast(index);
            }
            return null;
        }

        fn free_or_oldest(cache: *const Cache) u32 {
            var best: u32 = 0;
            for (cache.used, 0..) |tick, index| {
                if (tick == 0) return @intCast(index);
                if (tick < cache.used[best]) best = @intCast(index);
            }
            return best;
        }

        fn touch(cache: *Cache, index: u32) void {
            cache.tick += 1;
            cache.used[index] = cache.tick;
        }
    };
}

const TestRoute = union(enum) {
    home,
    session: u32,
    settings,
};

test "titan: nav stack pushes full and modal routes and keeps the root" {
    var stack: NavStack(TestRoute, 4) = .init(.home);
    try std.testing.expect(!stack.can_pop());
    try std.testing.expectEqual(null, stack.pop());
    try stack.push(.{ .session = 7 }, .full);
    try stack.push(.settings, .modal);
    try std.testing.expectEqual(3, stack.depth());
    try std.testing.expectEqual(Presentation.modal, stack.current().presentation);
    try std.testing.expectEqual(TestRoute{ .session = 7 }, stack.page().route);
    try std.testing.expectEqual(1, stack.modals().len);
    try stack.push(.home, .modal);
    try std.testing.expectError(error.CapacityExceeded, stack.push(.settings, .full));
    try std.testing.expectEqual(4, stack.depth());
    try std.testing.expectEqual(2, stack.modals().len);

    try std.testing.expectEqual(TestRoute.home, stack.pop().?.route);
    try std.testing.expectEqual(TestRoute.settings, stack.replace(.{ .session = 9 }));
    try std.testing.expectEqual(Presentation.modal, stack.current().presentation);
    try std.testing.expectEqual(2, stack.pop_to_root());
    try std.testing.expectEqual(TestRoute.home, stack.current().route);
    try std.testing.expectEqual(0, stack.modals().len);
    _ = stack.replace(.settings);
    try std.testing.expectEqual(Presentation.full, stack.page().presentation);
}

test "titan: page cache keeps page state across navigation and evicts the oldest" {
    const Scroll = struct { offset: f32 };
    var cache: PageCache(TestRoute, Scroll, 2) = .empty;
    const home = cache.get_or_put(.home, .{ .offset = 0 });
    try std.testing.expect(home.created);
    home.state.offset = 120;
    try std.testing.expectEqual(null, cache.put(.{ .session = 1 }, .{ .offset = 5 }));
    // Going back home finds the scroll offset and marks home used.
    try std.testing.expectEqual(120, cache.get(.home).?.offset);
    const evicted = cache.put(.{ .session = 2 }, .{ .offset = 9 });
    try std.testing.expectEqual(TestRoute{ .session = 1 }, evicted.?);
    try std.testing.expectEqual(null, cache.get(.{ .session = 1 }));
    const again = cache.get_or_put(.home, .{ .offset = 0 });
    try std.testing.expect(!again.created);
    try std.testing.expectEqual(120, again.state.offset);
    try std.testing.expect(cache.remove(.home));
    try std.testing.expectEqual(1, cache.count());
    cache.clear();
    try std.testing.expectEqual(0, cache.count());
}
