//! Common input for the testing renderer and the real offscreen renderer.
const std = @import("std");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;
const App = ymir_app.App;

const Input = struct {
    sessions: []const wire.SessionSummary,
    current: []const u8,
    project: []const u8,
    sidebar: ymir_app.sidebar.Fixture,
    snapshot: wire.Snapshot,
    settings: []const wire.SettingValue,
    commands: wire.CommandsListResult,
    stats: ?wire.SessionStats = null,
    focus: ymir_app.app.Pane,
    disk_free: u64,
    diff: struct { files: []const ymir_app.diff_view.FileInput, head: []const u8, base: []const u8 },
};

/// Load a fresh app. On success or error the caller deinitializes it before freeing arena.
/// Do not seed the draft: the slash menu must receive the same key event as the live app.
pub fn load(app: *App, arena: std.mem.Allocator) !void {
    const input = try std.json.parseFromSliceLeaky(Input, arena, @embedFile("inputs/snapshot.json"), .{ .ignore_unknown_fields = true });
    app.set_project(input.project);
    try app.set_sessions(input.sessions);
    try app.set_current(input.current);
    try ymir_app.sidebar.load_fixture(app, input.sidebar);
    try app.timeline.load(arena, input.snapshot);
    try app.palette.fill(app.gpa, input.commands, .{}, &.{});
    for (input.settings) |setting| app.take_setting(setting.key, setting.value);
    if (input.stats) |stats| app.status.set_stats(stats);
    try app.diff.load(input.diff.files, input.diff.head, input.diff.base);
    app.toasts.observe_disk(input.disk_free);
    app.focus = input.focus;
}
