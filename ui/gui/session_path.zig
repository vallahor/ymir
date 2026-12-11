//! Find the local file of the open session, without reading its contents.
const std = @import("std");
const App = @import("ymir_app").App;

pub const Source = union(enum) {
    project: []const u8,
    fixture: []const u8,
};

/// Check once per session switch. No file is a normal result, such as before the first prompt.
pub fn find(app: *App, io: std.Io, origin: Source) void {
    const id = app.current() orelse return;
    if (app.session_path_checked) return;
    app.session_path_checked = true;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return;
    }
    const sep = std.fs.path.sep_str;
    const bytes = &app.session_path;
    const path = switch (origin) {
        .project => |root| std.mem.print(bytes, "{s}" ++ sep ++ ".ymir" ++ sep ++
            "local" ++ sep ++ "sessions" ++ sep ++ "{s}" ++ sep ++ "session.db", .{ root, id }),
        .fixture => |file| std.mem.print(bytes, "{s}" ++ sep ++ "sessions" ++ sep ++ "{s}.jsonl", .{
            std.fs.path.dirname(file) orelse ".", id,
        }),
    } catch return;
    const info = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
        if (err != error.FileNotFound) std.log.warn("Cannot find the session file: {t}", .{err});
        return;
    };
    if (info.kind == .file) app.session_path_len = @intCast(path.len);
}
