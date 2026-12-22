//! Session preferences use wire ids, never positions in a project page or subagent roster.
const std = @import("std");
const ID_MAX = @import("ymir_client").client.SESSION_ID_BYTES_MAX;
const Tabs = @import("../pages/chat/subagents/subagent_tabs.zig").Tabs;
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

/// `release_tick` marks inactive views not viewed for this long (app_sessions.odin:303). The
/// app keeps no timeline of an inactive session: a switch back loads the subscribe snapshot.
pub const RELEASE_IDLE_MS: u64 = 10 * 60 * 1000;
/// Most recently viewed open sessions kept warm (including the current one).
pub const RELEASE_KEEP: u32 = 8;
/// Maximum open sessions saved and reopened at next launch.
pub const REOPEN_MAX: u32 = RELEASE_KEEP;

pub const Tab = struct { id: Id, pinned: bool };
pub const View = struct {
    session: Id,
    visited: bool = false,
    /// Monotonic view timestamp (ms) for MRU ordering and idle release.
    viewed_ms: u64 = 0,
    /// Per-session right-panel visibility saved on leave and restored on return.
    panel_seen: bool = false,
    panel_hidden: bool = false,
    /// True once `release_tick` marked this inactive view. The view holds no timeline.
    released: bool = false,
    /// Per-session Full-access warning highlight timer.
    mode_highlight: @import("../layouts/status/status.zig").ModeHighlight = .{},
    order: std.ArrayList(Tab) = .empty,
    dismissed: @import("../pages/chat/subagents/subagent_tabs.zig").Dismissals = .{},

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
