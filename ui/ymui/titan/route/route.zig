//! Routes, layouts and pages: one typed value says what is on screen, and each page keeps its own
//! state. `App` makes the types of one app from its services, its drawing context and its tree.
//!
//! The module imports `std` only. After `Router.init`, only a load (in the arena of that load)
//! and a page that asks for memory itself allocate. See `docs/titan/routes.md`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const check = @import("check.zig");
const store_file = @import("store.zig");
const state_file = @import("state.zig");
const Empty = store_file.Empty;

pub const test_kit = @import("test_kit.zig");

pub const NODES_MAX = check.NODES_MAX;
/// The routes that Back and Forward know. Over it, the oldest one goes out.
pub const HISTORY_MAX = 64;
pub const OVERLAYS_MAX = 4;
pub const DETAIL_BYTES_MAX = 120;
pub const STATE_VERSION = state_file.STATE_VERSION;
pub const STATE_BYTES_MAX = state_file.STATE_BYTES_MAX;
pub const EVENTS_KEPT_MAX = store_file.EVENTS_KEPT_MAX;

pub const LoadError = error{ NotFound, Offline, Denied, Failed, OutOfMemory };
/// `NoPlace`: each place of the panel holds one that must stay. A full drawing context has other
/// names, from the context itself, so a layout can refuse one more panel and say why.
pub const DrawError = error{ NoPlace, OutOfMemory };
pub const RekeyError = error{ KeyInUse, UnknownKey };

pub const Kind = enum { layout, page, panel, overlay };

/// The named limits of one node. `contexts`: instances kept whole. `loaded`: how many of them
/// keep their loaded data. `saved`: small values kept after an instance went out.
pub const Options = struct { contexts: u16 = 8, loaded: u16 = 4, saved: u16 = 64 };

pub const Node = struct {
    name: @EnumLiteral(),
    kind: Kind,
    File: type,
    options: Options,
    children: []const Node,

    pub fn layout(
        comptime name: @EnumLiteral(),
        comptime File: type,
        comptime options: Options,
        comptime children: []const Node,
    ) Node {
        return .{
            .name = name,
            .kind = .layout,
            .File = File,
            .options = options,
            .children = children,
        };
    }

    pub fn page(comptime name: @EnumLiteral(), comptime File: type, comptime o: Options) Node {
        return .{ .name = name, .kind = .page, .File = File, .options = o, .children = &.{} };
    }

    pub fn panel(comptime name: @EnumLiteral(), comptime File: type, comptime o: Options) Node {
        return .{ .name = name, .kind = .panel, .File = File, .options = o, .children = &.{} };
    }

    pub fn overlay(comptime name: @EnumLiteral(), comptime File: type, comptime o: Options) Node {
        return .{ .name = name, .kind = .overlay, .File = File, .options = o, .children = &.{} };
    }
};

/// One load of one node instance. A value of an older load never equals a newer one.
pub const Ticket = enum(u64) { none = 0, _ };

/// A weak name of an instance for things outside the pages (a process, a job).
pub const Ref = struct { node: u16, slot: u16, generation: u32 };

/// Text with a limit, stored in the value. It is JSON text on disk.
pub fn Text(comptime BYTES_MAX: u32) type {
    return struct {
        /// The bytes after `len` are zero, so equal texts are equal values.
        bytes: [BYTES_MAX]u8 = @splat(0),
        len: u32 = 0,

        const Self = @This();

        pub fn set(text: *Self, value: []const u8) error{TextTooLong}!void {
            if (value.len > BYTES_MAX) return error.TextTooLong;
            var next: Self = .{};
            @memcpy(next.bytes[0..value.len], value);
            next.len = @intCast(value.len);
            text.* = next;
        }

        pub fn slice(text: *const Self) []const u8 {
            return text.bytes[0..text.len];
        }

        pub fn jsonStringify(
            text: *const Self,
            json: *std.json.Stringify,
        ) std.json.Stringify.Error!void {
            try json.write(text.slice());
        }

        pub fn jsonParseFromValue(
            _: Allocator,
            source: std.json.Value,
            _: std.json.ParseOptions,
        ) std.json.ParseFromValueError!Self {
            var text: Self = .{};
            switch (source) {
                .string => |value| text.set(value) catch return error.LengthMismatch,
                // The JSON writer gives text that is not UTF-8 as a list of bytes.
                .array => |list| {
                    if (list.items.len > BYTES_MAX) return error.LengthMismatch;
                    for (list.items, text.bytes[0..list.items.len]) |item, *byte| {
                        if (item != .integer) return error.UnexpectedToken;
                        byte.* = std.math.cast(u8, item.integer) orelse return error.Overflow;
                    }
                    text.len = @intCast(list.items.len);
                },
                else => return error.UnexpectedToken,
            }
            return text;
        }

        pub fn change_for_test(text: *Self) void {
            text.* = .{ .len = 1 };
            text.bytes[0] = 'x';
        }
    };
}

pub const Detail = Text(DETAIL_BYTES_MAX);

/// The errors of the drawing context, from the function that each page drawing calls.
fn UiError(comptime Ui: type) type {
    if (!@hasDecl(Ui, "open_scope")) return error{};
    const result = @typeInfo(@TypeOf(Ui.open_scope)).@"fn".return_type.?;
    return @typeInfo(result).error_union.error_set;
}

/// One app: the services it has, the drawing context and the route tree.
///
/// `Ui` has `open_scope(node: u16, slot: u16, generation: u32)`, which returns an error union
/// with a mark, and `close_scope(mark)`. A page can return the errors of `open_scope`.
pub fn App(comptime ServicesType: type, comptime UiType: type, comptime root: Node) type {
    return struct {
        pub const Services = ServicesType;
        pub const Ui = UiType;
        pub const Store = store_file.Store(ServicesType, root);

        pub const NodeId = Store.NodeId;
        /// What the main area shows.
        pub const Route = Store.Route;
        /// What can open over a page.
        pub const Overlay = Store.Overlay;
        /// All the parameters that identify a node: its own and those of the nodes above it.
        pub const Key = Store.Key;
        /// What a layout can draw beside its outlet: its panels, and its own pages. The parameters
        /// are only those that the layout does not give.
        pub const Panel = Store.Panel;
        /// The bytes that `init` takes. The app can lock it with a comptime assert.
        pub const STORE_BYTES = @sizeOf(Store.Pools);

        pub const Error = DrawError || UiError(Ui);
        pub const Failure = struct { node: NodeId, err: LoadError, detail: Detail };

        const App_ = @This();
        const State = state_file.State(Store);
        const file = Store.file;
        const chain = Store.chain;
        const id_of = Store.id_of;
        const node_of = Store.node_of;
        const part_key = Store.part_key;

        // ---- What a page receives ----

        /// The context of `draw`: the page's own data, the layouts it names in `needs`, services
        /// and navigation. `handle` is opaque, so nothing in it leads to another page.
        pub fn Cx(comptime File: type) type {
            return struct {
                ui: *Ui,
                services: *Services,
                params: Key(id_of(File)),
                data: *const Store.DataOf(File),
                /// The last refresh failed; `data` is the value before it.
                stale: ?LoadError,
                refreshing: bool,
                ref: Ref,
                nav: Nav,
                handle: *Handle,

                const Self = @This();
                pub const Error = App_.Error;

                /// `loading` and `failed` get this: there is no data yet.
                pub const Early = struct {
                    ui: *Ui,
                    services: *Services,
                    params: Key(id_of(File)),
                    nav: Nav,
                };
                /// `depends` gets this.
                pub const Inputs = struct {
                    services: *const Services,
                    params: Key(id_of(File)),
                    handle: *Handle,

                    pub fn layout(in: Inputs, comptime Above: type) *const Store.DataOf(Above) {
                        return above_data(File, Above, in.handle, in.params);
                    }
                };
                /// `load` gets this. What it reads from above comes only through `depends`.
                pub const Load = struct {
                    services: *Services,
                    params: Key(id_of(File)),
                    depends: Store.DependsOf(File),
                    arena: Allocator,
                    ticket: Ticket,
                    /// True in the first call of this ticket: send the request now.
                    begin: bool,
                    detail: *Detail,
                };
                /// `receive` gets this.
                pub const Receive = Store.Receive(File);
                /// `deinit` gets this.
                pub const Deinit = Store.Deinit(File);

                pub fn layout(cx: *const Self, comptime Above: type) *const Store.DataOf(Above) {
                    return above_data(File, Above, cx.handle, cx.params);
                }

                /// Draws the page or layout below this layout.
                pub fn outlet(cx: *Self) App_.Error!void {
                    if (comptime Store.kind_of(id_of(File)) != .layout)
                        @compileError(@typeName(File) ++ " is a page, so it has no outlet. " ++
                            "Write it as .layout(...) in the route tree, with its pages in it.");
                    return router_of(cx.handle).draw_outlet(cx.ui, id_of(File));
                }

                /// Draws one panel of this node. Drawing it keeps it alive; no other list exists.
                /// With no free place it gives `error.NoPlace` before it draws anything.
                pub fn panel(cx: *Self, which: Panel(id_of(File))) App_.Error!void {
                    return router_of(cx.handle).draw_panel(cx.ui, id_of(File), cx.params, which);
                }
            };
        }

        const Handle = opaque {};

        fn router_of(handle: *Handle) *Router {
            return @ptrCast(@alignCast(handle));
        }

        fn above_data(
            comptime File: type,
            comptime Above: type,
            handle: *Handle,
            params: Key(id_of(File)),
        ) *const Store.DataOf(Above) {
            const id = comptime id_of(File);
            const up = comptime id_of(Above);
            comptime {
                if (id == up or !Store.in_chain(id, up)) @compileError(@typeName(File) ++
                    " asks for " ++ @typeName(Above) ++ ", which is not a layout above it. A " ++
                    "page reads its layouts only. Put shared data in a layout above both, or " ++
                    "in services.");
                if (!@hasDecl(Above, "Data")) @compileError(@typeName(Above) ++ " has no Data. " ++
                    "Write `pub const Data = struct { ... };` and `pub fn load` in it.");
                const named = if (@hasDecl(File, "needs")) for (File.needs) |Layout| {
                    if (Layout == Above) break true;
                } else false else false;
                if (!named) @compileError(@typeName(File) ++ " reads the data of " ++
                    @typeName(Above) ++ " and does not say so. Write in it: " ++
                    "pub const needs = .{" ++ @typeName(Above) ++ "};");
            }
            const store = &router_of(handle).store;
            const slot = store.find(up, part_key(up, id, params)).?;
            return &store.pool(up).slots[slot].data;
        }

        const RouteRequest = union(enum) { none, go: Route, replace: Route, back, forward };
        const OverlayRequest = union(enum) { none, open: Overlay, close };
        const Requests = struct {
            route: RouteRequest = .none,
            overlay: OverlayRequest = .none,
            prepare: ?Route = null,
            retry: bool = false,
        };

        /// Asks. The router acts between frames, so a frame never sees two routes. The last
        /// request of a frame wins; one route and one overlay request can be in the same frame.
        pub const Nav = struct {
            requests: *Requests,

            pub fn go(nav: Nav, route: Route) void {
                nav.requests.route = .{ .go = route };
            }
            pub fn replace(nav: Nav, route: Route) void {
                nav.requests.route = .{ .replace = route };
            }
            /// Closes the overlay on top, else goes to the route before this one.
            pub fn back(nav: Nav) void {
                nav.requests.route = .back;
            }
            pub fn forward(nav: Nav) void {
                nav.requests.route = .forward;
            }
            pub fn open(nav: Nav, overlay: Overlay) void {
                nav.requests.overlay = .{ .open = overlay };
            }
            pub fn close(nav: Nav) void {
                nav.requests.overlay = .close;
            }
            /// The user shows the intent to open `route`: start its load now. It uses only a free
            /// place, so it never puts a page out.
            pub fn prepare(nav: Nav, route: Route) void {
                nav.requests.prepare = route;
            }
            pub fn retry(nav: Nav) void {
                nav.requests.retry = true;
            }
        };

        pub const Router = struct {
            store: Store,
            route: Route,
            prepared: ?Route,
            overlays: [OVERLAYS_MAX]Overlay,
            overlay_count: u32,
            history: [HISTORY_MAX]Route,
            history_len: u32,
            history_at: u32,
            requests: Requests,
            serial: u64,
            draws: u64,
            /// The last navigation that had no free place; the route did not change.
            refused: bool,
            /// The user asked for a retry in this frame; a panel reads it when it is drawn.
            retrying: bool,
            /// An event or a new key came for the screen after the last draw.
            changed: bool,
            /// The panels that had no place in this frame.
            no_place: [NODES]bool,

            const NODES = @typeInfo(NodeId).@"enum".field_names.len;

            pub fn init(gpa: Allocator, services: *Services, first: Route) Allocator.Error!Router {
                comptime check.app(App_);
                var router: Router = .{
                    .store = try .init(gpa, services),
                    .route = first,
                    .prepared = null,
                    .overlays = undefined,
                    .overlay_count = 0,
                    .history = undefined,
                    .history_len = 1,
                    .history_at = 0,
                    .requests = .{},
                    .serial = 0,
                    .draws = 0,
                    .refused = false,
                    .retrying = false,
                    .changed = false,
                    .no_place = @splat(false),
                };
                router.history[0] = first;
                return router;
            }

            pub fn deinit(router: *Router) void {
                router.store.deinit();
                router.* = undefined;
            }

            pub fn nav(router: *Router) Nav {
                return .{ .requests = &router.requests };
            }

            /// True when the app must draw one more frame: a request waits for `step`, the screen
            /// is older than its data, or an instance on screen must load again. An instance off
            /// screen does not count: it loads when it returns. A load that runs does not count:
            /// the service wakes the app for the answer.
            pub fn pending(router: *Router) bool {
                const asked = &router.requests;
                if (asked.route != .none or asked.overlay != .none or asked.retry) return true;
                if (router.changed) return true;
                // A hover asks in each frame. Only a new wish needs a frame, or it never sleeps.
                if (asked.prepare) |next| {
                    if (!std.meta.eql(router.prepared, @as(?Route, next))) return true;
                }
                inline for (0..NODES) |i| {
                    const id: NodeId = comptime @fromBackingInt(i);
                    if (router.no_place[i] and router.store.has_place_next(id)) return true;
                    for (&router.store.pool(id).slots) |*slot| {
                        if (!slot.used or slot.wanted != router.store.frame) continue;
                        if (router.must_load(id, slot)) return true;
                    }
                }
                return false;
            }

            pub fn find(router: *Router, comptime id: NodeId, key: Key(id)) ?u16 {
                return router.store.find(id, key);
            }

            /// False when each place of `id` holds a page that must stay. Ask it before you start
            /// work for a new page, for example a program for a terminal.
            pub fn has_place(router: *Router, comptime id: NodeId, key: Key(id)) bool {
                return router.store.has_place(id, key);
            }

            pub fn alive(router: *Router, ref: Ref) bool {
                inline for (0..Store.flat.len) |i| {
                    const slots = &router.store.pools[i].slots;
                    if (ref.node == i and ref.slot < slots.len) {
                        const slot = &slots[ref.slot];
                        return slot.used and slot.generation == ref.generation;
                    }
                }
                return false;
            }

            // ---- One step between two frames ----

            /// Applies what the last frame asked for, then moves the loads. Call it before `draw`.
            pub fn step(router: *Router) void {
                router.store.frame += 1;
                const asked = router.requests;
                router.requests = .{};
                router.refused = false;
                router.retrying = asked.retry;
                switch (asked.route) {
                    .none => {},
                    .go => |next| router.go(next, .push),
                    .replace => |next| router.go(next, .swap),
                    .back => if (router.overlay_count != 0) {
                        router.overlay_count -= 1;
                    } else router.go_back(),
                    .forward => router.go_forward(),
                }
                switch (asked.overlay) {
                    .none => {},
                    .open => |overlay| router.open_overlay(overlay),
                    .close => router.overlay_count -|= 1,
                }
                router.advance_route(asked.retry);
                if (asked.prepare) |next| router.prepared = next;
                if (router.prepared) |next| router.advance_prepared(next);
                for (router.overlays[0..router.overlay_count]) |overlay|
                    router.advance_overlay(overlay, asked.retry);
                router.store.sweep();
            }

            fn go(router: *Router, next: Route, how: enum { push, swap }) void {
                if (!router.show(next)) return;
                if (std.meta.eql(next, router.history[router.history_at])) return;
                if (how == .push) {
                    if (router.history_at + 1 == HISTORY_MAX) {
                        @memmove(router.history[0 .. HISTORY_MAX - 1], router.history[1..]);
                        router.history_at -= 1;
                    }
                    router.history_at += 1;
                    router.history_len = router.history_at + 1;
                }
                router.history[router.history_at] = next;
            }

            /// `replace` and `rekey` can make two equal neighbours; Back goes over them.
            fn go_back(router: *Router) void {
                var at = router.history_at;
                while (at > 0) {
                    at -= 1;
                    if (std.meta.eql(router.history[at], router.route)) continue;
                    if (router.show(router.history[at])) router.history_at = at;
                    return;
                }
            }

            fn go_forward(router: *Router) void {
                for (router.history_at + 1..router.history_len) |at| {
                    if (std.meta.eql(router.history[at], router.route)) continue;
                    if (router.show(router.history[at])) router.history_at = @intCast(at);
                    return;
                }
            }

            /// Changes the route, if each node of its chain has a place: all or nothing.
            fn show(router: *Router, next: Route) bool {
                switch (next) {
                    inline else => |key, tag| {
                        const leaf = comptime node_of(Route, tag);
                        inline for (comptime chain(leaf)) |id| {
                            if (!router.store.has_place(id, part_key(id, leaf, key))) {
                                router.refused = true;
                                return false;
                            }
                        }
                    },
                }
                if (!std.meta.eql(next, router.route)) router.prepared = null;
                router.route = next;
                router.overlay_count = 0;
                return true;
            }

            /// An overlay of the same node goes away: one overlay node is open one time.
            fn open_overlay(router: *Router, overlay: Overlay) void {
                if (Overlay == Empty) return;
                const fits = switch (overlay) {
                    inline else => |key, tag| router.store.has_place(node_of(Overlay, tag), key),
                };
                const tag = std.meta.activeTag(overlay);
                var count: u32 = 0;
                for (router.overlays[0..router.overlay_count]) |other| {
                    if (std.meta.activeTag(other) != tag) count += 1;
                }
                if (!fits or count == OVERLAYS_MAX) {
                    router.refused = true;
                    return;
                }
                count = 0;
                for (router.overlays[0..router.overlay_count]) |other| {
                    if (std.meta.activeTag(other) == tag) continue;
                    router.overlays[count] = other;
                    count += 1;
                }
                router.overlays[count] = overlay;
                router.overlay_count = count + 1;
            }

            fn advance_route(router: *Router, retry: bool) void {
                switch (router.route) {
                    inline else => |key, tag| {
                        const leaf = comptime node_of(Route, tag);
                        inline for (comptime chain(leaf)) |id| {
                            // `show` found the place, and a live chain keeps its slots.
                            const at = router.store.ensure(id, part_key(id, leaf, key)) catch
                                unreachable;
                            router.advance(id, at, retry);
                        }
                    },
                }
            }

            fn advance_prepared(router: *Router, next: Route) void {
                switch (next) {
                    inline else => |key, tag| {
                        const leaf = comptime node_of(Route, tag);
                        inline for (comptime chain(leaf)) |id| {
                            const at = router.store.hint(id, part_key(id, leaf, key)) orelse return;
                            router.advance(id, at, false);
                        }
                    },
                }
            }

            fn advance_overlay(router: *Router, overlay: Overlay, retry: bool) void {
                if (Overlay == Empty) return;
                switch (overlay) {
                    inline else => |key, tag| {
                        const id = comptime node_of(Overlay, tag);
                        const at = router.store.ensure(id, key) catch unreachable; // as above
                        router.advance(id, at, retry);
                    },
                }
            }

            /// True when each layout that the instance needs has data.
            fn has_needs(router: *Router, comptime id: NodeId, slot: *Store.Slot(id)) bool {
                if (@hasDecl(file(id), "needs")) inline for (file(id).needs) |Above| {
                    const up = comptime id_of(Above);
                    const above = router.store.find(up, part_key(up, id, slot.key)) orelse
                        return false;
                    if (!router.store.pool(up).slots[above].has_data()) return false;
                };
                return true;
            }

            fn depends_now(
                router: *Router,
                comptime id: NodeId,
                slot: *Store.Slot(id),
            ) Store.DependsOf(file(id)) {
                if (!@hasDecl(file(id), "depends")) return {};
                return slot.page.depends(.{
                    .services = router.store.services,
                    .params = slot.key,
                    .handle = @ptrCast(router),
                });
            }

            /// True when the next step on screen starts the load of the instance: the first one,
            /// or one more because the inputs changed or an event was missed.
            fn must_load(router: *Router, comptime id: NodeId, slot: *Store.Slot(id)) bool {
                if (!@hasDecl(file(id), "load") or !router.has_needs(id, slot)) return false;
                return slot.status == .idle or slot.again or
                    !std.meta.eql(router.depends_now(id, slot), slot.depends);
            }

            /// Starts, restarts or polls the load of one instance. Nodes that do not need each
            /// other start in the same step.
            fn advance(router: *Router, comptime id: NodeId, at: u16, retry: bool) void {
                const File = file(id);
                const store = &router.store;
                const slot = &store.pool(id).slots[at];
                // A page without a load waits also: its `draw` can read the data of the layout.
                if (!router.has_needs(id, slot)) return;
                if (!@hasDecl(File, "load")) {
                    slot.status = .ready;
                    return;
                }
                const begin = router.must_load(id, slot) or
                    (retry and slot.err != null and !slot.in_flight());
                if (!begin and !slot.in_flight()) return;
                const back = slot.front +% 1;
                if (begin) {
                    if (slot.in_flight()) store.services.cancel(slot.ticket);
                    store.give_kept(id, slot);
                    router.serial += 1;
                    slot.ticket = @fromBackingInt(router.serial);
                    slot.status = if (slot.has_data()) .refreshing else .loading;
                    slot.again = false;
                    slot.missed = false;
                    slot.depends = router.depends_now(id, slot);
                    slot.err = null;
                    slot.detail = .{};
                    // False only says that the arena kept no memory for the next load.
                    _ = slot.arenas[back].reset(.retain_capacity);
                }
                const result = File.load(.{
                    .services = store.services,
                    .params = slot.key,
                    .depends = slot.depends,
                    .arena = slot.arenas[back].allocator(),
                    .ticket = slot.ticket,
                    .begin = begin,
                    .detail = &slot.detail,
                }) catch |err| {
                    slot.status = if (slot.status == .refreshing) .ready else .failed;
                    slot.err = err;
                    return store.give_kept(id, slot);
                };
                if (result) |data| {
                    slot.data = data;
                    slot.front = back;
                    slot.status = .ready;
                    store.give_kept(id, slot);
                }
            }

            /// Gives an event to the instance of `key`, on screen or not. While a load runs, the
            /// event waits for the end of it: each event goes to `receive` one time, in order.
            /// False: no such instance, or it has no data and no load runs. Its next load reads
            /// the present state.
            pub fn deliver(
                router: *Router,
                comptime id: NodeId,
                key: Key(id),
                event: file(id).Event,
            ) bool {
                if (!router.store.deliver(id, key, event)) return false;
                const slot = &router.store.pool(id).slots[router.store.find(id, key).?];
                // During a load the event waits, and the screen is not older than the data.
                if (slot.wanted == router.store.frame and !slot.in_flight()) router.changed = true;
                return true;
            }

            /// Gives a node and all nodes below it a new identity. The state stays in place, and
            /// each load runs again with the new key. A waiting request changes with it.
            pub fn rekey(
                router: *Router,
                comptime id: NodeId,
                old: Key(id),
                new: Key(id),
            ) RekeyError!void {
                try router.store.rekey(id, old, new);
                router.changed = true;
                Store.rekey_choice(id, Route, &router.route, old, new);
                for (router.history[0..router.history_len]) |*entry|
                    Store.rekey_choice(id, Route, entry, old, new);
                if (router.prepared) |*next| Store.rekey_choice(id, Route, next, old, new);
                for (router.overlays[0..router.overlay_count]) |*entry|
                    Store.rekey_choice(id, Overlay, entry, old, new);
                switch (router.requests.route) {
                    .go, .replace => |*next| Store.rekey_choice(id, Route, next, old, new),
                    .none, .back, .forward => {},
                }
                switch (router.requests.overlay) {
                    .open => |*next| Store.rekey_choice(id, Overlay, next, old, new),
                    .none, .close => {},
                }
                if (router.requests.prepare) |*next|
                    Store.rekey_choice(id, Route, next, old, new);
            }

            // ---- Drawing ----

            /// Draws the present route and its overlays. `step` must have run at least one time.
            pub fn draw(router: *Router, ui: *Ui) App_.Error!void {
                assert(router.store.frame > store_file.FRAME_FIRST);
                router.draws += 1;
                router.changed = false;
                router.no_place = @splat(false);
                const window: NodeId = comptime @fromBackingInt(0);
                try router.draw_node(ui, window, router.store.find(window, {}).?);
                if (Overlay == Empty) return;
                for (router.overlays[0..router.overlay_count]) |overlay| switch (overlay) {
                    inline else => |key, tag| {
                        const id = comptime node_of(Overlay, tag);
                        try router.draw_alone(ui, id, router.store.find(id, key).?);
                    },
                };
            }

            /// Draws an instance in its own id scope. If it has no data, it has the view for that.
            fn draw_node(router: *Router, ui: *Ui, comptime id: NodeId, at: u16) App_.Error!void {
                const File = file(id);
                const slot = &router.store.pool(id).slots[at];
                switch (slot.status) {
                    .ready, .refreshing => {},
                    .failed => if (@hasDecl(File, "failed"))
                        return router.draw_instead(ui, .failed, id, at, id, at)
                    else
                        unreachable, // The caller found the node that has the view.
                    .idle, .loading => if (@hasDecl(File, "loading"))
                        return router.draw_instead(ui, .loading, id, at, id, at)
                    else
                        unreachable, // The same.
                }
                // One instance is drawn once: a second `outlet` or `panel` of it adds nothing.
                if (slot.drawn == router.draws) return;
                slot.drawn = router.draws;
                const mark = try ui.open_scope(@backingInt(id), at, slot.generation);
                defer ui.close_scope(mark);
                var cx: Cx(File) = .{
                    .ui = ui,
                    .services = router.store.services,
                    .params = slot.key,
                    .data = &slot.data,
                    .stale = slot.err,
                    .refreshing = slot.status == .refreshing,
                    .ref = .{ .node = @backingInt(id), .slot = at, .generation = slot.generation },
                    .nav = router.nav(),
                    .handle = @ptrCast(router),
                };
                return slot.page.draw(&cx);
            }

            /// What is drawn for an instance that has no data. The names are the declarations.
            const View = enum { failed, loading };

            /// Draws the view of `above` for the instance `from`, in the id scope of `from`.
            fn draw_instead(
                router: *Router,
                ui: *Ui,
                comptime view: View,
                comptime above: NodeId,
                above_at: u16,
                comptime from: NodeId,
                from_at: u16,
            ) App_.Error!void {
                const slot = &router.store.pool(above).slots[above_at];
                const source = &router.store.pool(from).slots[from_at];
                if (source.drawn == router.draws) return; // As in `draw_node`.
                source.drawn = router.draws;
                const mark = try ui.open_scope(@backingInt(from), from_at, source.generation);
                defer ui.close_scope(mark);
                var cx: Cx(file(above)).Early = .{
                    .ui = ui,
                    .services = router.store.services,
                    .params = slot.key,
                    .nav = router.nav(),
                };
                switch (view) {
                    .loading => return slot.page.loading(&cx),
                    .failed => return slot.page.failed(&cx, .{
                        .node = from,
                        .err = source.err.?,
                        .detail = source.detail,
                    }),
                }
            }

            /// The depth of the nearest node at or above `path[depth]` that has the view. The
            /// root layout has both.
            fn boundary(
                comptime path: []const NodeId,
                comptime depth: usize,
                comptime view: View,
            ) usize {
                comptime {
                    var at = depth;
                    while (!@hasDecl(file(path[at]), @tagName(view))) at -= 1;
                    return at;
                }
            }

            fn draw_outlet(router: *Router, ui: *Ui, comptime id: NodeId) App_.Error!void {
                switch (router.route) {
                    inline else => |key, tag| {
                        const leaf = comptime node_of(Route, tag);
                        if (comptime leaf == id or !Store.in_chain(leaf, id)) return;
                        return router.draw_below(ui, id, leaf, key);
                    },
                }
            }

            /// Draws the node below `id` on the way to `leaf`, or the view of `id` when a node
            /// on this way has no data and no nearer node has the view.
            fn draw_below(
                router: *Router,
                ui: *Ui,
                comptime id: NodeId,
                comptime leaf: NodeId,
                key: Key(leaf),
            ) App_.Error!void {
                const store = &router.store;
                const path = comptime chain(leaf);
                const here = comptime std.mem.findScalar(NodeId, path, id).?;
                const own = store.find(id, part_key(id, leaf, key)).?;
                inline for (path[here + 1 ..], here + 1..) |below, depth| {
                    const at = store.find(below, part_key(below, leaf, key)).?;
                    switch (store.pool(below).slots[at].status) {
                        .ready, .refreshing => {},
                        .failed => {
                            if (comptime boundary(path, depth, .failed) == here)
                                return router.draw_instead(ui, .failed, id, own, below, at);
                            break;
                        },
                        .idle, .loading => {
                            if (comptime boundary(path, depth, .loading) == here)
                                return router.draw_instead(ui, .loading, id, own, below, at);
                            break;
                        },
                    }
                }
                const next = path[here + 1];
                return router.draw_node(ui, next, store.find(next, part_key(next, leaf, key)).?);
            }

            fn draw_panel(
                router: *Router,
                ui: *Ui,
                comptime host: NodeId,
                host_key: Key(host),
                which: Panel(host),
            ) App_.Error!void {
                if (Panel(host) == Empty) return;
                switch (which) {
                    inline else => |own, tag| {
                        const id = comptime node_of(Panel(host), tag);
                        const key = panel_key(host, id, host_key, own);
                        // The outlet draws this page: one instance is drawn once.
                        if (comptime Store.kind_of(id) == .page) {
                            const shown = @unionInit(Route, @tagName(tag), key);
                            if (std.meta.eql(router.route, shown)) return;
                        }
                        const at = router.store.ensure(id, key) catch |err| {
                            router.no_place[@backingInt(id)] = true;
                            return err;
                        };
                        router.advance(id, at, router.retrying);
                        return router.draw_alone(ui, id, at);
                    },
                }
            }

            fn panel_key(
                comptime host: NodeId,
                comptime id: NodeId,
                host_key: Key(host),
                own: if (check.has_params(file(id))) file(id).Params else void,
            ) Key(id) {
                if (Key(id) == void) return {};
                var key: Key(id) = undefined;
                if (Key(host) != void) {
                    inline for (@typeInfo(Key(host)).@"struct".field_names) |name|
                        @field(key, name) = @field(host_key, name);
                }
                if (@TypeOf(own) != void) {
                    inline for (@typeInfo(@TypeOf(own)).@"struct".field_names) |name|
                        @field(key, name) = @field(own, name);
                }
                return key;
            }

            /// An overlay or a panel: its own view, else the one of the nearest node above.
            fn draw_alone(router: *Router, ui: *Ui, comptime id: NodeId, at: u16) App_.Error!void {
                const path = comptime chain(id);
                const store = &router.store;
                const slot = &store.pool(id).slots[at];
                switch (slot.status) {
                    .ready, .refreshing => return router.draw_node(ui, id, at),
                    .failed => {
                        const above = path[comptime boundary(path, path.len - 1, .failed)];
                        const above_at = store.find(above, part_key(above, id, slot.key)).?;
                        return router.draw_instead(ui, .failed, above, above_at, id, at);
                    },
                    .idle, .loading => {
                        const above = path[comptime boundary(path, path.len - 1, .loading)];
                        const above_at = store.find(above, part_key(above, id, slot.key)).?;
                        return router.draw_instead(ui, .loading, above, above_at, id, at);
                    },
                }
            }

            // ---- Disk ----

            /// One record for each instance or saved value; each has its own version. A value that
            /// JSON cannot hold (a float that is not finite) loses its own record only. Over
            /// `STATE_BYTES_MAX` it writes nothing and gives `error.StateTooLarge`.
            pub fn write_state(router: *Router, w: *std.Io.Writer) state_file.WriteError!void {
                return State.write(&router.store, router.route, w);
            }

            /// Reads records into the saved values. Call it before the first `step`. A record that
            /// does not fit is counted and skipped; that page starts from its defaults.
            pub fn read_state(
                router: *Router,
                scratch: Allocator,
                bytes: []const u8,
            ) error{BadState}!u32 {
                assert(router.store.frame == store_file.FRAME_FIRST);
                const read = try State.read(&router.store, scratch, bytes);
                if (read.route) |route| {
                    router.route = route;
                    router.history[router.history_at] = route;
                }
                return read.skipped;
            }
        };
    };
}
