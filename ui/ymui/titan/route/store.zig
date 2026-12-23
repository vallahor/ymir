//! The memory of a route tree: the live instances of each node and the saved values of the
//! instances that went out. All of it is one allocation; only a load and a page allocate more.
const std = @import("std");
const Allocator = std.mem.Allocator;
const route = @import("route.zig");
const check = @import("check.zig");
const Kind = route.Kind;
const LoadError = route.LoadError;
const Ticket = route.Ticket;

/// The frame number before the first step. Zero means "never".
pub const FRAME_FIRST = 1;

/// A choice with nothing to choose, for a tree with no overlay or a layout with no panel.
pub const Empty = union(enum) { none };

pub const Status = enum { idle, loading, ready, refreshing, failed };

/// The events that one instance keeps while its load runs. With one more, the load runs again.
pub const EVENTS_KEPT_MAX = 32;

pub fn Store(comptime ServicesType: type, comptime root: route.Node) type {
    return struct {
        gpa: Allocator,
        /// The app owns the services. They stay at one address while the router lives.
        services: *Services,
        frame: u64,
        pools: *Pools,

        const Self = @This();
        pub const Services = ServicesType;
        pub const flat = check.flatten(root);

        // ---- The types that come from the tree ----

        pub const NodeId = blk: {
            var names: [flat.len][]const u8 = undefined;
            var values: [flat.len]u16 = undefined;
            for (flat, 0..) |entry, i| {
                names[i] = @tagName(entry.node.name);
                values[i] = i;
            }
            break :blk @Enum(u16, .exhaustive, &names, &values);
        };

        pub fn file(comptime id: NodeId) type {
            return flat[@backingInt(id)].node.File;
        }

        pub fn kind_of(comptime id: NodeId) Kind {
            return flat[@backingInt(id)].node.kind;
        }

        pub fn id_of(comptime File: type) NodeId {
            comptime {
                for (flat, 0..) |entry, i| {
                    if (entry.node.File == File) return @fromBackingInt(i);
                }
                @compileError(@typeName(File) ++ " is not in the route tree. Add one line to " ++
                    "it, in the layout that must contain it: " ++
                    ".page(.name, @import(\"file.zig\"), .{}),");
            }
        }

        /// The node of one tag of `Route`, `Overlay` or a `Panel`.
        pub fn node_of(comptime Set: type, comptime tag: std.meta.Tag(Set)) NodeId {
            return @field(NodeId, @tagName(tag));
        }

        /// The nodes from the root down to `id`.
        pub fn chain(comptime id: NodeId) []const NodeId {
            comptime {
                var list: []const NodeId = &.{id};
                var at: u16 = @backingInt(id);
                while (flat[at].parent) |up| {
                    list = &[_]NodeId{@fromBackingInt(up)} ++ list;
                    at = up;
                }
                return list;
            }
        }

        pub fn in_chain(comptime id: NodeId, comptime above: NodeId) bool {
            return comptime std.mem.findScalar(NodeId, chain(id), above) != null;
        }

        /// All the parameters that identify a node: its own and those of the nodes above it.
        pub fn Key(comptime id: NodeId) type {
            const parts = comptime chain(id);
            var count: usize = 0;
            var last: type = void;
            for (parts) |part| {
                if (!check.has_params(file(part))) continue;
                count += @typeInfo(file(part).Params).@"struct".field_names.len;
                last = file(part).Params;
            }
            if (count == 0) return void;
            if (@typeInfo(last).@"struct".field_names.len == count) return last;
            var names: [count][]const u8 = undefined;
            var types: [count]type = undefined;
            var at: usize = 0;
            for (parts) |part| {
                if (!check.has_params(file(part))) continue;
                const info = @typeInfo(file(part).Params).@"struct";
                for (info.field_names, info.field_types) |name, F| {
                    for (names[0..at]) |used| {
                        if (std.mem.eql(u8, used, name)) @compileError("The parameter `" ++ name ++
                            "` of " ++ @typeName(file(part)) ++ " is already a parameter of a " ++
                            "layout above it. Remove it from Params: cx.params has it.");
                    }
                    names[at] = name;
                    types[at] = F;
                    at += 1;
                }
            }
            return @Struct(.auto, null, &names, &types, &@splat(.{}));
        }

        /// The key of a node above, from the key of a node below it.
        pub fn part_key(
            comptime above: NodeId,
            comptime below: NodeId,
            key: Key(below),
        ) Key(above) {
            if (Key(above) == void) return {};
            var out: Key(above) = undefined;
            inline for (@typeInfo(Key(above)).@"struct".field_names) |name| {
                @field(out, name) = @field(key, name);
            }
            return out;
        }

        fn change_key(
            comptime id: NodeId,
            comptime below: NodeId,
            key: *Key(below),
            old: Key(id),
            new: Key(id),
        ) bool {
            if (Key(id) == void) return false;
            if (!std.meta.eql(part_key(id, below, key.*), old)) return false;
            inline for (@typeInfo(Key(id)).@"struct".field_names) |name| {
                @field(key, name) = @field(new, name);
            }
            return true;
        }

        pub const Route = Choice(.page, null);
        pub const Overlay = Choice(.overlay, null);

        pub fn Panel(comptime host: NodeId) type {
            return Choice(.panel, @backingInt(host));
        }

        fn Choice(comptime kind: Kind, comptime parent: ?u16) type {
            var names: []const []const u8 = &.{};
            var types: []const type = &.{};
            for (flat, 0..) |entry, i| {
                const beside = kind == .panel and entry.node.kind == .page;
                if (entry.node.kind != kind and !beside) continue;
                if (parent != null and entry.parent != parent) continue;
                const Own = if (check.has_params(entry.node.File)) entry.node.File.Params else void;
                names = names ++ &[_][]const u8{@tagName(entry.node.name)};
                types = types ++ &[_]type{if (kind == .page) Key(@fromBackingInt(i)) else Own};
            }
            if (names.len == 0) return Empty;
            var values: [names.len]u16 = undefined;
            for (&values, 0..) |*value, i| value.* = i;
            const Tag = @Enum(u16, .exhaustive, names, &values);
            return @Union(.auto, Tag, names, types[0..names.len], &@splat(.{}));
        }

        pub fn DataOf(comptime File: type) type {
            return if (@hasDecl(File, "Data")) File.Data else void;
        }

        pub fn DependsOf(comptime File: type) type {
            return if (@hasDecl(File, "Depends")) File.Depends else void;
        }

        pub fn EventOf(comptime File: type) type {
            return if (@hasDecl(File, "Event")) File.Event else void;
        }

        /// What `receive` gets: one event, and the data that it can change.
        pub fn Receive(comptime File: type) type {
            return struct {
                services: *Services,
                params: Key(id_of(File)),
                data: *DataOf(File),
                /// Memory for `data`. The next load that answers frees it.
                arena: Allocator,
                event: EventOf(File),
            };
        }

        /// What `deinit` gets. The services are alive until the router is gone.
        pub fn Deinit(comptime File: type) type {
            return struct {
                gpa: Allocator,
                services: *Services,
                params: Key(id_of(File)),
            };
        }

        // ---- What returns after an eviction or a restart ----

        pub fn SavedOf(comptime File: type) type {
            if (@hasDecl(File, "Saved")) return File.Saved;
            if (!@hasDecl(File, "saved")) return struct {};
            check.saved_fields(flat[@backingInt(id_of(File))].node);
            const count = File.saved.len;
            var names: [count][]const u8 = undefined;
            var types: [count]type = undefined;
            for (File.saved, 0..) |field, i| {
                names[i] = @tagName(field);
                types[i] = @FieldType(File, @tagName(field));
            }
            return @Struct(.auto, null, &names, &types, &@splat(.{}));
        }

        pub fn keeps_saved(comptime File: type) bool {
            if (@hasDecl(File, "Saved")) return true;
            return @typeInfo(SavedOf(File)).@"struct".field_names.len != 0;
        }

        pub fn saved_version(comptime File: type) u32 {
            return if (@hasDecl(File, "saved_version")) File.saved_version else 1;
        }

        pub fn save_page(comptime File: type, page: *const File) SavedOf(File) {
            if (@hasDecl(File, "Saved")) return page.save();
            var value: SavedOf(File) = undefined;
            inline for (@typeInfo(SavedOf(File)).@"struct".field_names) |name| {
                @field(value, name) = @field(page, name);
            }
            return value;
        }

        fn restore_page(comptime File: type, page: *File, value: SavedOf(File)) void {
            if (@hasDecl(File, "Saved")) return page.restore(value);
            inline for (@typeInfo(SavedOf(File)).@"struct".field_names) |name| {
                @field(page, name) = @field(value, name);
            }
        }

        // ---- The memory ----

        pub fn Slot(comptime id: NodeId) type {
            return struct {
                used: bool,
                generation: u32,
                /// The last frame that showed the instance. Such a frame protects it.
                wanted: u64,
                /// The last frame that only prepared it. Its load goes on, but it can be evicted.
                hinted: u64,
                /// The last draw that drew it.
                drawn: u64,
                key: Key(id),
                page: file(id),
                status: Status,
                /// The next step must load again: a stopped refresh, or another key.
                again: bool,
                ticket: Ticket,
                err: ?LoadError,
                detail: route.Detail,
                depends: DependsOf(file(id)),
                data: DataOf(file(id)),
                /// One arena holds `data`, the other one the load in flight.
                arenas: [2]std.heap.ArenaAllocator,
                front: u1,
                /// The events that came while a load ran. They go to the data of its answer.
                kept: [if (@hasDecl(file(id), "Event")) EVENTS_KEPT_MAX else 0]EventOf(file(id)),
                kept_count: u32,
                /// An event came when `kept` was full.
                missed: bool,

                pub fn has_data(slot: *const @This()) bool {
                    return slot.status == .ready or slot.status == .refreshing;
                }

                pub fn in_flight(slot: *const @This()) bool {
                    return slot.status == .loading or slot.status == .refreshing;
                }

                fn last(slot: *const @This()) u64 {
                    return @max(slot.wanted, slot.hinted);
                }
            };
        }

        pub fn SavedRow(comptime id: NodeId) type {
            return struct {
                /// The last frame of the instance. Zero: the row is free.
                used: u64,
                key: Key(id),
                value: SavedOf(file(id)),
            };
        }

        fn Pool(comptime id: NodeId) type {
            const options = flat[@backingInt(id)].node.options;
            const rows = if (keeps_saved(file(id))) options.saved else 0;
            return struct { slots: [options.contexts]Slot(id), saved: [rows]SavedRow(id) };
        }

        pub const Pools = blk: {
            var types: [flat.len]type = undefined;
            for (&types, 0..) |*T, i| T.* = Pool(@fromBackingInt(i));
            break :blk @Tuple(&types);
        };

        pub fn init(gpa: Allocator, services: *Services) Allocator.Error!Self {
            const pools = try gpa.create(Pools);
            inline for (0..flat.len) |i| {
                for (&pools[i].slots) |*slot| {
                    slot.used = false;
                    slot.generation = 0;
                }
                for (&pools[i].saved) |*row| row.used = 0;
            }
            return .{ .gpa = gpa, .services = services, .frame = FRAME_FIRST, .pools = pools };
        }

        pub fn deinit(store: *Self) void {
            inline for (0..flat.len) |i| {
                for (0..store.pools[i].slots.len) |at|
                    store.release(comptime @fromBackingInt(i), @intCast(at));
            }
            store.gpa.destroy(store.pools);
            store.* = undefined;
        }

        pub fn pool(store: *Self, comptime id: NodeId) *Pool(id) {
            return &store.pools[@backingInt(id)];
        }

        pub fn find(store: *Self, comptime id: NodeId, key: Key(id)) ?u16 {
            for (&store.pool(id).slots, 0..) |*slot, i| {
                if (slot.used and std.meta.eql(slot.key, key)) return @intCast(i);
            }
            return null;
        }

        /// True when `ensure` can give a slot to `key`. It changes nothing.
        pub fn has_place(store: *Self, comptime id: NodeId, key: Key(id)) bool {
            return store.find(id, key) != null or store.place(id) != null;
        }

        /// True when a slot that is not on screen in this frame can go out in the next one.
        pub fn has_place_next(store: *Self, comptime id: NodeId) bool {
            for (&store.pool(id).slots) |*slot| {
                if (!slot.used) return true;
                if (slot.wanted != store.frame and !is_pinned(id, slot)) return true;
            }
            return false;
        }

        /// The instance of `key`: the live one, or a new one from its saved value.
        pub fn ensure(
            store: *Self,
            comptime id: NodeId,
            key: Key(id),
        ) error{NoPlace}!u16 {
            const at = store.find(id, key) orelse at: {
                const free = store.place(id) orelse return error.NoPlace;
                store.evict(id, free);
                store.make(id, free, key);
                break :at free;
            };
            const slot = &store.pool(id).slots[at];
            // A page that failed loads again when it returns to the screen.
            if (slot.err != null and slot.wanted + 1 < store.frame) slot.again = true;
            slot.wanted = store.frame;
            return at;
        }

        /// The instance of `key` for an early load. A hint never evicts a page.
        pub fn hint(store: *Self, comptime id: NodeId, key: Key(id)) ?u16 {
            const at = store.find(id, key) orelse at: {
                const free = for (&store.pool(id).slots, 0..) |*slot, i| {
                    if (!slot.used) break i;
                } else return null;
                store.make(id, @intCast(free), key);
                break :at @as(u16, @intCast(free));
            };
            store.pool(id).slots[at].hinted = store.frame;
            return at;
        }

        fn make(store: *Self, comptime id: NodeId, at: u16, key: Key(id)) void {
            const slot = &store.pool(id).slots[at];
            const generation = slot.generation +% 1;
            slot.* = .{
                .used = true,
                .generation = generation,
                .wanted = 0,
                .hinted = 0,
                .drawn = 0,
                .key = key,
                .page = .{},
                .status = .idle,
                .again = false,
                .ticket = .none,
                .err = null,
                .detail = .{},
                .depends = undefined,
                .data = undefined,
                .arenas = .{ .init(store.gpa), .init(store.gpa) },
                .front = 0,
                .kept = undefined,
                .kept_count = 0,
                .missed = false,
            };
            for (&store.pool(id).saved) |*row| {
                if (row.used == 0 or !std.meta.eql(row.key, key)) continue;
                return restore_page(file(id), &slot.page, row.value);
            }
        }

        /// A slot that was on screen in this frame or the last one stays, and a pinned one also.
        fn stays(store: *Self, comptime id: NodeId, at: u16) bool {
            const slot = &store.pool(id).slots[at];
            return slot.wanted + 1 >= store.frame or is_pinned(id, slot);
        }

        fn is_pinned(comptime id: NodeId, slot: *const Slot(id)) bool {
            return @hasDecl(file(id), "pinned") and slot.page.pinned();
        }

        /// A free slot, else the one that was not used for the longest time.
        fn place(store: *Self, comptime id: NodeId) ?u16 {
            const slots = &store.pool(id).slots;
            var oldest: ?u16 = null;
            for (slots, 0..) |*slot, i| {
                if (!slot.used) return @intCast(i);
                if (store.stays(id, @intCast(i))) continue;
                if (oldest == null or slot.last() < slots[oldest.?].last()) oldest = @intCast(i);
            }
            return oldest;
        }

        fn evict(store: *Self, comptime id: NodeId, at: u16) void {
            if (!store.pool(id).slots[at].used) return;
            store.keep_saved(id, at);
            store.release(id, at);
        }

        /// Writes the saved value of a live instance to its row, or over the oldest row. The row
        /// of another live instance is never taken: `check` gives one row for each slot or more.
        fn keep_saved(store: *Self, comptime id: NodeId, at: u16) void {
            if (comptime !keeps_saved(file(id))) return;
            const slot = &store.pool(id).slots[at];
            const rows = &store.pool(id).saved;
            const own = for (rows, 0..) |*row, i| {
                if (row.used != 0 and std.meta.eql(row.key, slot.key)) break i;
            } else null;
            const target = own orelse target: {
                // `find` reads each slot, so ask it only for a row that is older.
                var oldest: ?usize = null;
                for (rows, 0..) |*row, i| {
                    if (oldest != null and row.used >= rows[oldest.?].used) continue;
                    if (row.used != 0 and store.find(id, row.key) != null) continue;
                    oldest = i;
                }
                break :target oldest.?;
            };
            rows[target] = .{
                .used = slot.last(),
                .key = slot.key,
                .value = save_page(file(id), &slot.page),
            };
        }

        /// Brings the rows of all live instances up to date.
        pub fn keep_all(store: *Self) void {
            inline for (0..flat.len) |i| {
                for (0..store.pools[i].slots.len) |at| {
                    if (store.pools[i].slots[at].used)
                        store.keep_saved(comptime @fromBackingInt(i), @intCast(at));
                }
            }
        }

        fn release(store: *Self, comptime id: NodeId, at: u16) void {
            const slot = &store.pool(id).slots[at];
            if (!slot.used) return;
            if (slot.in_flight()) store.services.cancel(slot.ticket);
            if (@hasDecl(file(id), "deinit")) slot.page.deinit(.{
                .gpa = store.gpa,
                .services = store.services,
                .params = slot.key,
            });
            for (&slot.arenas) |*arena| arena.deinit();
            slot.used = false;
        }

        /// Stops the loads that nobody waits for, and drops the oldest data over `loaded`.
        pub fn sweep(store: *Self) void {
            inline for (0..flat.len) |i| {
                if (@hasDecl(flat[i].node.File, "load")) {
                    store.stop_loads(comptime @fromBackingInt(i));
                    store.drop_data(comptime @fromBackingInt(i));
                }
            }
        }

        fn stop_loads(store: *Self, comptime id: NodeId) void {
            for (&store.pool(id).slots) |*slot| {
                if (!slot.used or !slot.in_flight()) continue;
                if (slot.last() + 1 >= store.frame) continue;
                store.services.cancel(slot.ticket);
                slot.ticket = .none;
                // The data before a refresh stays, but it never matched the present inputs.
                slot.again = slot.status == .refreshing;
                slot.status = if (slot.status == .refreshing) .ready else .idle;
                store.give_kept(id, slot);
            }
        }

        fn drop_data(store: *Self, comptime id: NodeId) void {
            const slots = &store.pool(id).slots;
            for (0..slots.len) |_| {
                var loaded: u32 = 0;
                var oldest: ?usize = null;
                for (slots, 0..) |*slot, at| {
                    if (!slot.used or !slot.has_data()) continue;
                    loaded += 1;
                    if (slot.last() + 1 >= store.frame) continue;
                    if (oldest == null or slot.last() < slots[oldest.?].last()) oldest = at;
                }
                if (loaded <= flat[@backingInt(id)].node.options.loaded) return;
                const slot = &slots[oldest orelse return];
                slot.status = .idle;
                slot.again = false;
                // `free_all` always succeeds.
                for (&slot.arenas) |*arena| _ = arena.reset(.free_all);
            }
        }
        /// True when the instance has the event, or gets it with the data that is on its way.
        pub fn deliver(
            store: *Self,
            comptime id: NodeId,
            key: Key(id),
            event: file(id).Event,
        ) bool {
            const slot = &store.pool(id).slots[store.find(id, key) orelse return false];
            if (slot.in_flight()) {
                if (slot.kept_count < slot.kept.len) {
                    slot.kept[slot.kept_count] = event;
                    slot.kept_count += 1;
                } else slot.missed = true;
                return true;
            }
            if (!slot.has_data()) return false;
            store.receive(id, slot, event);
            return true;
        }

        /// Gives the events of the time of a load to the data that is there, in their order. It
        /// runs when the load ends, and before another one starts: that one reads the state with
        /// these events in it. With no data they go out, for the same reason.
        pub fn give_kept(store: *Self, comptime id: NodeId, slot: *Slot(id)) void {
            if (!@hasDecl(file(id), "Event")) return;
            const count = slot.kept_count;
            slot.kept_count = 0;
            if (!slot.has_data()) return;
            for (slot.kept[0..count]) |event| store.receive(id, slot, event);
            // There was no place for one more: a load that starts now has it in its answer.
            if (slot.missed) slot.again = true;
        }

        /// An event that the page cannot take starts the load again, for the same reason.
        fn receive(
            store: *Self,
            comptime id: NodeId,
            slot: *Slot(id),
            event: file(id).Event,
        ) void {
            slot.page.receive(.{
                .services = store.services,
                .params = slot.key,
                .data = &slot.data,
                .arena = slot.arenas[slot.front].allocator(),
                .event = event,
            }) catch |err| {
                slot.err = err;
                slot.again = true;
            };
        }

        /// Gives a node and all nodes below it a new identity. The state and the old data stay,
        /// and each load runs again with the new key. A page of the new key that was never on
        /// screen (a hover prepared it) gives way.
        pub fn rekey(
            store: *Self,
            comptime id: NodeId,
            old: Key(id),
            new: Key(id),
        ) route.RekeyError!void {
            if (store.find(id, old) == null) return error.UnknownKey;
            if (std.meta.eql(old, new)) return error.KeyInUse;
            inline for (0..flat.len) |i| {
                const below: NodeId = comptime @fromBackingInt(i);
                if (comptime in_chain(below, id)) for (&store.pools[i].slots) |*slot| {
                    if (slot.used and slot.wanted != 0 and
                        std.meta.eql(part_key(id, below, slot.key), new)) return error.KeyInUse;
                };
            }
            inline for (0..flat.len) |i| {
                const below: NodeId = comptime @fromBackingInt(i);
                if (comptime in_chain(below, id)) {
                    for (&store.pools[i].slots, 0..) |*slot, at| {
                        if (!slot.used) continue;
                        if (std.meta.eql(part_key(id, below, slot.key), new)) {
                            store.release(below, @intCast(at));
                        } else if (change_key(id, below, &slot.key, old, new)) {
                            slot.again = slot.status != .idle;
                        }
                    }
                    for (&store.pools[i].saved) |*row| {
                        if (row.used == 0) continue;
                        // The live state wins over an older record of the new identity.
                        if (std.meta.eql(part_key(id, below, row.key), new)) row.used = 0;
                        _ = change_key(id, below, &row.key, old, new);
                    }
                }
            }
        }

        /// The same change in one value of `Route`, `Overlay` or a request.
        pub fn rekey_choice(
            comptime id: NodeId,
            comptime Set: type,
            choice: *Set,
            old: Key(id),
            new: Key(id),
        ) void {
            if (Set == Empty) return;
            switch (choice.*) {
                inline else => |*key, tag| {
                    const below = comptime node_of(Set, tag);
                    if (comptime in_chain(below, id)) _ = change_key(id, below, key, old, new);
                },
            }
        }
    };
}
