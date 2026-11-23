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
            .continue_last => if (app.session_count() > 0) app.session_id(0) else null,
            .named => |id| id,
            .normal, .fresh => null,
        };
    }
};
