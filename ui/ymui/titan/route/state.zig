//! The state file of a route tree: the route and one record for each saved value. Each record
//! has the version of its page, so a changed page loses only its own records.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const STATE_VERSION = 1;
/// `write` refuses to make a larger file, and `read` refuses it before it parses a byte of it.
pub const STATE_BYTES_MAX = 8 * 1024 * 1024;
pub const WriteError = std.Io.Writer.Error || error{StateTooLarge};
/// `Store` is the store type of the app.
pub fn State(comptime Store: type) type {
    return struct {
        const NodeId = Store.NodeId;
        const file = Store.file;

        pub const Read = struct {
            /// Null when the record of the route did not fit.
            route: ?Store.Route,
            skipped: u32,
        };

        pub fn write(store: *Store, route: Store.Route, w: *std.Io.Writer) WriteError!void {
            store.keep_all();
            // Count first: at the limit the caller gets an error and no part of a file.
            var buffer: [256]u8 = undefined;
            var counter: std.Io.Writer.Discarding = .init(&buffer);
            try write_records(store, route, &counter.writer);
            if (counter.fullCount() > STATE_BYTES_MAX) return error.StateTooLarge;
            try write_records(store, route, w);
        }

        fn write_records(
            store: *Store,
            route: Store.Route,
            w: *std.Io.Writer,
        ) std.Io.Writer.Error!void {
            var json: std.json.Stringify = .{ .writer = w };
            try json.beginObject();
            try json.objectField("version");
            try json.write(STATE_VERSION);
            try json.objectField("route");
            try json.write(route);
            try json.objectField("pages");
            try json.beginArray();
            inline for (0..Store.flat.len) |i| {
                const id: NodeId = comptime @fromBackingInt(i);
                for (&store.pool(id).saved) |*row| {
                    if (row.used == 0 or !is_finite(@TypeOf(row.value), &row.value)) continue;
                    try write_record(id, row, &json);
                }
            }
            try json.endArray();
            try json.endObject();
        }

        fn write_record(
            comptime id: NodeId,
            row: *const Store.SavedRow(id),
            json: *std.json.Stringify,
        ) std.Io.Writer.Error!void {
            try json.beginObject();
            try json.objectField("page");
            try json.write(@tagName(id));
            try json.objectField("version");
            try json.write(Store.saved_version(file(id)));
            if (Store.Key(id) != void) {
                try json.objectField("key");
                try json.write(row.key);
            }
            try json.objectField("saved");
            try json.write(row.value);
            try json.endObject();
        }

        pub fn read(
            store: *Store,
            scratch: Allocator,
            bytes: []const u8,
        ) error{BadState}!Read {
            if (bytes.len > STATE_BYTES_MAX) return error.BadState;
            const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{}) catch
                return error.BadState;
            if (value != .object) return error.BadState;
            const version = value.object.get("version") orelse return error.BadState;
            if (version != .integer or version.integer != STATE_VERSION) return error.BadState;
            const pages = value.object.get("pages") orelse return error.BadState;
            if (pages != .array) return error.BadState;
            var result: Read = .{ .route = null, .skipped = 0 };
            for (pages.array.items) |item| {
                if (!read_record(store, scratch, item)) result.skipped += 1;
            }
            if (value.object.get("route")) |where| {
                if (std.json.parseFromValueLeaky(Store.Route, scratch, where, .{})) |route| {
                    result.route = route;
                } else |_| result.skipped += 1;
            }
            return result;
        }

        /// False: the page is not in the tree, its version or its shape is another one, or its
        /// pool has no free row.
        fn read_record(store: *Store, scratch: Allocator, item: std.json.Value) bool {
            if (item != .object) return false;
            const name = item.object.get("page") orelse return false;
            const version = item.object.get("version") orelse return false;
            const saved = item.object.get("saved") orelse return false;
            if (name != .string or version != .integer) return false;
            const node = std.meta.stringToEnum(NodeId, name.string) orelse return false;
            switch (node) {
                inline else => |id| {
                    if (version.integer != Store.saved_version(file(id))) return false;
                    const Key = Store.Key(id);
                    const key: Key = if (Key == void) {} else std.json.parseFromValueLeaky(
                        Key,
                        scratch,
                        item.object.get("key") orelse return false,
                        .{},
                    ) catch return false;
                    const row = for (&store.pool(id).saved) |*row| {
                        if (row.used == 0 or std.meta.eql(row.key, key)) break row;
                    } else return false;
                    const parsed = std.json.parseFromValueLeaky(
                        Store.SavedOf(file(id)),
                        scratch,
                        saved,
                        .{},
                    ) catch return false;
                    row.* = .{ .used = 1, .key = key, .value = parsed };
                    return true;
                },
            }
        }
    };
}

/// JSON has no text for a float that is not finite. `check.plain` gives the other kinds.
fn is_finite(comptime T: type, value: *const T) bool {
    switch (@typeInfo(T)) {
        .float => return std.math.isFinite(value.*),
        .optional => |info| return if (value.*) |*child| is_finite(info.child, child) else true,
        .array => |info| {
            if (info.child != u8) for (value) |*item| {
                if (!is_finite(info.child, item)) return false;
            };
            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (!is_finite(Field, &@field(value, name))) return false;
            }
            return true;
        },
        .@"union" => switch (value.*) {
            inline else => |*payload| return is_finite(@TypeOf(payload.*), payload),
        },
        else => return true,
    }
}
