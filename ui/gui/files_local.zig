//! The window and offscreen runner use the same reader for their local project.
const std = @import("std");
const App = @import("ymir_app").App;
const Files = @FieldType(App, "files");
const confine = @import("project_paths");

const LIST_BYTES_MAX = 1 << 20;
const WALK_ENTRIES_MAX = 2048;
const WALK_DEPTH_MAX = 16;
const GIT_TIMEOUT_MS = 1000;

/// Reads only when the pane asks. True when it received a result and needs a new frame.
pub fn perform(app: *App, io: std.Io, arena: std.mem.Allocator, root: []const u8) bool {
    if (app.files.backend != .local or app.diff.surface != .files) return false;
    if (!app.panels.shown(.right) or app.composer.image_preview.shown) return false;
    const files = &app.files;
    if (files.wanted_path()) |path| {
        const source = read(io, arena, root, path) catch |err| {
            std.log.debug("Cannot read project file: {t}", .{err});
            files.missing();
            return true;
        };
        files.receive_source(app.gpa, source.bytes, source.size) catch |err| switch (err) {
            error.OutOfMemory => files.missing(),
        };
    } else if (files.result == .loading and files.open_len == 0) {
        const paths = list(io, arena, root) catch |err| {
            std.log.debug("Cannot list project files: {t}", .{err});
            files.result = .{ .failed = .unavailable };
            return true;
        };
        files.receive(paths);
    } else return false;
    return true;
}

/// Resolve a reveal request only while the path is still a regular project file.
pub fn reveal_path(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    relative: []const u8,
) (std.mem.Allocator.Error || std.Io.Dir.OpenError || confine.OpenError)![]const u8 {
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    if (try confine.kind_of(io, dir, relative) != .file) return error.Skipped;
    return std.fs.path.join(arena, &.{ root, relative });
}

fn list(io: std.Io, arena: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = try .initCapacity(arena, Files.PATHS_MAX);
    const run = std.process.run(arena, io, .{
        .argv = &.{ "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" },
        .cwd = .{ .dir = dir },
        .stdout_limit = .limited(LIST_BYTES_MAX),
        .stderr_limit = .limited(4096),
        .timeout = @import("ymir_client").discover.timeout_of(io, GIT_TIMEOUT_MS),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null, // No Git listing: use the bounded walk.
    };
    if (run) |result| {
        if (result.term.success()) {
            var names = std.mem.tokenizeScalar(u8, result.stdout, 0);
            while (names.next()) |name| {
                if (paths.items.len == Files.PATHS_MAX) break;
                if (admit(io, dir, name)) paths.appendAssumeCapacity(name);
            }
            return paths.items;
        }
    }
    var walker = try dir.walk(arena);
    defer walker.deinit();
    // std's walker leaves open ancestors when iteration ends early. Leave them first.
    var depth: usize = 0;
    defer for (0..depth) |_| walker.leave(io);
    for (0..WALK_ENTRIES_MAX) |_| {
        const entry = (walker.next(io) catch |err| {
            depth = walker.inner.stack.items.len;
            return err;
        }) orelse {
            depth = 0;
            break;
        };
        depth = entry.depth();
        if (entry.kind == .directory) {
            depth += 1;
            if (depth > WALK_DEPTH_MAX or entry.basename[0] == '.') {
                walker.leave(io);
                depth -= 1;
            }
        } else if (entry.kind == .file and admit(io, dir, entry.path)) {
            paths.appendAssumeCapacity(try arena.dupe(u8, entry.path));
            if (paths.items.len == Files.PATHS_MAX) break;
        }
    }
    return paths.items;
}

fn admit(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    const kind = confine.kind_of(io, dir, name) catch return false;
    return kind == .file;
}

const Source = struct { bytes: []const u8, size: u64 };
const ReadError = std.mem.Allocator.Error || confine.OpenError || std.Io.Dir.OpenError ||
    std.Io.File.StatError || std.Io.File.ReadPositionalError;

fn read(io: std.Io, arena: std.mem.Allocator, root: []const u8, path: []const u8) ReadError!Source {
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    const file = try confine.open_file(io, dir, path);
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const buffer = try arena.alloc(u8, @intCast(@min(size, Files.SOURCE_BYTES_MAX)));
    const count = try file.readPositionalAll(io, buffer, 0);
    return .{ .bytes = buffer[0..count], .size = size };
}
