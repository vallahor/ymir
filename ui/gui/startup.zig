//! Session selection at GUI startup. A list cursor alone does not open a session.
const App = @import("ymir_app").App;

pub const Session = union(enum) {
    normal,
    fresh,
    named: []const u8,
    continue_last,

    /// The host orders the project page by last activity, then by id, both descending.
    /// A scripted fixture lists sessions in reverse order of first appearance, not by activity.
    pub fn requested(session: Session, app: *const App) ?[]const u8 {
        return switch (session) {
            .continue_last => app.project_session_id(0),
            .named => |id| id,
            .normal, .fresh => null,
        };
    }
};

test "startup continue_last: ignores foreign project groups and picks current project session" {
    const testing = @import("std").testing;
    var app: App = .init(testing.allocator);
    defer app.deinit();

    // Only another saved project (group 1) has sessions; the opened project (group 0) has none.
    try app.set_project_sessions(&.{
        .{ .id = "s_foreign", .title = "Foreign", .status = .idle },
    }, 1);
    try testing.expectEqual(@as(?[]const u8, null), Session.requested(.continue_last, &app));

    // When the opened project (group 0) also has sessions, continue_last picks its first one.
    try app.set_project_sessions(&.{
        .{ .id = "s_current_new", .title = "Current new", .status = .idle },
        .{ .id = "s_current_old", .title = "Current old", .status = .idle },
    }, 0);
    const chosen = Session.requested(.continue_last, &app) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("s_current_new", chosen);
    try testing.expectEqualStrings("s_named", Session.requested(.{ .named = "s_named" }, &app).?);
    try testing.expectEqual(@as(?[]const u8, null), Session.requested(.normal, &app));
    try testing.expectEqual(@as(?[]const u8, null), Session.requested(.fresh, &app));
}
