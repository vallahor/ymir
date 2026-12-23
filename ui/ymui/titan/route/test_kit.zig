//! The checks that each app gets from its route tree, with no code for a page:
//! `_ = try route.test_kit.check_pages(app, testing.allocator, no_setup);`.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

pub const CheckError = Allocator.Error || std.Io.Writer.Error ||
    error{ BadState, StateTooLarge, NoPlace, TestExpectedEqual, TestUnexpectedResult };

/// Changes a value to a different value of its type.
pub fn change(comptime T: type, value: *T) void {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "change_for_test"))
        return value.change_for_test();
    switch (@typeInfo(T)) {
        .bool => value.* = !value.*,
        .int => value.* +%= 1,
        .float => value.* += 1,
        .@"enum" => |info| if (info.mode == .nonexhaustive) {
            value.* = @fromBackingInt(@backingInt(value.*) +% 1);
        } else inline for (info.field_names) |name| {
            if (value.* != @field(T, name)) {
                value.* = @field(T, name);
                return;
            }
        },
        .array => |info| if (info.len != 0) change(info.child, &value[0]),
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, F| {
            change(F, &@field(value, name));
        },
        .@"union" => |info| {
            switch (value.*) {
                inline else => |*payload| if (@TypeOf(payload.*) != void)
                    return change(@TypeOf(payload.*), payload),
            }
            inline for (info.field_names, info.field_types) |name, F| {
                if (value.* != @field(std.meta.Tag(T), name)) {
                    value.* = @unionInit(T, name, zero(F));
                    return;
                }
            }
        },
        .optional => |info| value.* = if (value.* == null) zero(info.child) else null,
        .void => {},
        else => @compileError("The test cannot change a value of type " ++ @typeName(T) ++
            ". Put it in a struct with: pub fn change_for_test(value: *@This()) void { ... }"),
    }
}

/// Runs these checks for each layout, page, panel and overlay, and returns their number:
/// - all the state is the same after another instance was open;
/// - a new instance starts from its defaults, also after the first one changed;
/// - what the node saves returns after an eviction, and after a restart.
/// `ready` prepares the services.
pub fn check_pages(
    comptime app: type,
    gpa: Allocator,
    comptime ready: fn (*app.Services) void,
) CheckError!u32 {
    inline for (@typeInfo(app.NodeId).@"enum".field_names) |name|
        try check_node(app, gpa, ready, @field(app.NodeId, name));
    return @typeInfo(app.NodeId).@"enum".field_names.len;
}

fn check_node(
    comptime app: type,
    gpa: Allocator,
    comptime ready: fn (*app.Services) void,
    comptime id: app.NodeId,
) CheckError!void {
    const Store = app.Store;
    const File = Store.file(id);
    const Key = app.Key(id);
    const key = zero(Key);
    var services: app.Services = .{};
    ready(&services);
    var router: app.Router = try .init(gpa, &services, first_route(app));
    defer router.deinit();
    const store = &router.store;
    const slots = &store.pool(id).slots;

    const first = &slots[try store.ensure(id, key)].page;
    change(File, first);
    const expected = first.*;
    const saved = Store.save_page(File, first);
    if (Key == void) {
        store.frame += 2;
        store.sweep();
        try testing.expectEqual(expected, slots[try store.ensure(id, key)].page);
    } else {
        var other = key;
        // An instance that is pinned from the start never leaves: its pool can only be filled.
        const leaves = !@hasDecl(File, "pinned") or !(File{}).pinned();
        for (0..if (leaves) slots.len else slots.len - 1) |visit| {
            change(Key, &other);
            store.frame += 2;
            // A small enum has fewer values than the pool has slots.
            if (store.find(id, other) != null) continue;
            try testing.expectEqual(File{}, slots[try store.ensure(id, other)].page);
            if (visit != 0) continue;
            const back = store.find(id, key) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(expected, slots[back].page);
        }
        if (leaves) {
            store.frame += 2;
            const again = &slots[try store.ensure(id, key)].page;
            try testing.expectEqual(saved, Store.save_page(File, again));
        }
    }
    if (!Store.keeps_saved(File)) return;

    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    try router.write_state(&bytes.writer);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var restarted: app.Router = try .init(gpa, &services, first_route(app));
    defer restarted.deinit();
    try testing.expectEqual(0, try restarted.read_state(arena.allocator(), bytes.written()));
    const at = try restarted.store.ensure(id, key);
    const page = &restarted.store.pool(id).slots[at].page;
    try testing.expectEqual(saved, Store.save_page(File, page));
}

fn first_route(comptime app: type) app.Route {
    const info = @typeInfo(app.Route).@"union";
    return @unionInit(app.Route, info.field_names[0], zero(info.field_types[0]));
}

/// The first value of a type: 0, the first variant, no value.
fn zero(comptime T: type) T {
    switch (@typeInfo(T)) {
        .void => return {},
        .array => |info| return @splat(zero(info.child)),
        .@"struct" => |info| {
            var value: T = undefined;
            inline for (info.field_names, info.field_types) |name, F| @field(value, name) = zero(F);
            return value;
        },
        .@"union" => |info| return @unionInit(T, info.field_names[0], zero(info.field_types[0])),
        else => return std.mem.zeroes(T),
    }
}
