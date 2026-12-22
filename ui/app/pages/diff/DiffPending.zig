//! Identity of the Git result the panel can install, independent of frame storage.
const std = @import("std");
const view = @import("diff_view.zig");
const Id = @import("../../state/session_views.zig").Id;
const App = @import("../../app.zig").App;
const DiffPending = @This();

id: i64,
session: Id,
subagent: ?Id,
pick: view.Pick,
base: [view.BRANCH_BYTES_MAX]u8,
base_len: u8,
refresh_again: bool = false,

pub fn init(app: *const App, id: i64) DiffPending {
    return .{
        .id = id,
        .session = .of(app.current().?),
        .subagent = if (app.active_subagent_tab()) |tab| .of(app.subagent_tab_id(tab)) else null,
        .pick = app.diff.pick,
        .base = app.diff.base_bytes,
        .base_len = app.diff.base_len,
    };
}

pub fn current(request: *const DiffPending, app: *const App) bool {
    const session = app.current() orelse return false;
    if (!std.mem.eql(u8, session, request.session.text())) return false;
    if (app.diff.pick != request.pick) return false;
    const base = app.diff.base_bytes[0..app.diff.base_len];
    if (!std.mem.eql(u8, base, request.base[0..request.base_len])) return false;
    const tab = app.active_subagent_tab() orelse return request.subagent == null;
    const subagent = request.subagent orelse return false;
    return std.mem.eql(u8, app.subagent_tab_id(tab), subagent.text());
}
