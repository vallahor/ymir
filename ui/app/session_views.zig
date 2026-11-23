//! Session preferences use wire ids, never positions in a project page or worker roster.
const std = @import("std");
const ID_MAX = @import("ymir_client").client.SESSION_ID_BYTES_MAX;
const Tabs = @import("worker_tabs.zig").Tabs;
const Allocator = std.mem.Allocator;

pub const Id = struct {
    bytes: [ID_MAX]u8 = undefined,
    len: u8,

    pub fn of(value: []const u8) Id {
        std.debug.assert(value.len > 0 and value.len <= ID_MAX);
        var id: Id = .{ .len = @intCast(value.len) };
        @memcpy(id.bytes[0..id.len], value);
        return id;
    }

    pub fn text(id: *const Id) []const u8 {
        return id.bytes[0..id.len];
    }
};

pub const Tab = struct { id: Id, pinned: bool };
pub const View = struct {
    session: Id,
    visited: bool = false,
    order: std.ArrayList(Tab) = .empty,
    dismissed: @import("worker_tabs.zig").Dismissals = .{},

    pub fn deinit(view: *View, gpa: Allocator) void {
        view.order.deinit(gpa);
        view.dismissed.deinit(gpa);
    }

    pub fn keep(view: *View, gpa: Allocator, tabs: *const Tabs) Allocator.Error!void {
        try view.order.ensureTotalCapacity(gpa, tabs.open_count);
        view.order.clearRetainingCapacity();
        for (0..tabs.open_count) |i| {
            const id = tabs.session_id(tabs.index_at(@intCast(i)));
            view.order.appendAssumeCapacity(.{
                .id = .of(id),
                .pinned = tabs.is_pinned(@intCast(i)),
            });
        }
    }
};
