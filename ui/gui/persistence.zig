//! Own the loaded state for one window. The frame arena resets after each draw;
//! these values must survive until the last session and draft have been saved.
const std = @import("std");
const paths = @import("state_paths");
const storage = @import("state_store.zig");
const App = @import("ymir_app").App;
const Io = std.Io;
const Dir = Io.Dir;

const Allocator = std.mem.Allocator;
const OpenError = storage.OpenError || storage.Error || paths.Error || Io.RandomSecureError ||
    Dir.CreateDirError || Dir.RealPathError;

pub const Persistence = struct {
    arena: std.heap.ArenaAllocator,
    root: ?[]const u8 = null,
    store: ?storage.Store = null,
    state: storage.schema.State = .{},
    temporary: ?[]const u8 = null,

    pub fn open(
        gpa: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        headless: bool,
    ) Allocator.Error!Persistence {
        var p: Persistence = .{ .arena = .init(gpa) };
        p.start(io, env, headless) catch |err| {
            if (err == error.OutOfMemory) {
                p.close(io);
                return error.OutOfMemory;
            }
            if (p.store) |*store| store.close(io);
            p.store = null;
            std.log.warn("GUI state unavailable ({t}); changes will not be saved", .{err});
        };
        return p;
    }

    fn start(
        p: *Persistence,
        io: Io,
        env: *const std.process.Environ.Map,
        headless: bool,
    ) OpenError!void {
        const arena = p.arena.allocator();
        const path = if (headless) blk: {
            // A headless run never shares a database, even with a state override.
            const parent = paths.temp_folder(arena, .native, env, .{ .home = "" }) catch |err|
                switch (err) {
                    error.NoLocalAppData => try paths.temp_folder(
                        arena,
                        .native,
                        env,
                        try paths.native_folders(arena, env),
                    ),
                    else => |rest| return rest,
                };
            var nonce: [8]u8 = undefined;
            try io.randomSecure(&nonce);
            const name = try arena.print("ymir-h-{x}", .{&nonce});
            const path = try paths.join(arena, .native, &.{ parent, name });
            try Dir.cwd().createDir(io, path, storage.PRIVATE_DIR);
            p.temporary = path;
            break :blk path;
        } else blk: {
            const override = paths.state_override(null, env);
            const folders: paths.Folders = if (override == null)
                try paths.native_folders(arena, env)
            else
                .{ .home = "" };
            const cwd = if (override != null and !paths.is_absolute(.native, override.?))
                try Dir.cwd().realPathFileAlloc(io, ".", arena)
            else
                "";
            break :blk (try paths.state_layout(arena, .native, folders, override, cwd)).root;
        };
        p.root = path;
        p.store = try storage.Store.open(io, path);
        p.state = try p.store.?.load(io, arena);
    }

    pub fn close(p: *Persistence, io: Io) void {
        if (p.store) |*store| store.close(io);
        clean(io, p.temporary);
        p.arena.deinit();
        p.* = undefined;
    }

    pub fn restore(p: *const Persistence, app: *App, project: []const u8) Allocator.Error!void {
        try storage.bridge.restore(app, &p.state, project);
        if (p.root != null and p.store == null) {
            app.composer.set_notice(.failure, "Storage unavailable; state not saved.", .{});
        }
    }

    pub fn save(
        p: *Persistence,
        io: Io,
        gpa: std.mem.Allocator,
        app: *const App,
        project: []const u8,
    ) storage.Error!void {
        if (p.store == null) return;
        const now = Io.Timestamp.now(io, .real).toMilliseconds();
        try storage.bridge.capture(p.arena.allocator(), &p.state, app, project, now);
        try p.store.?.save(io, gpa, &p.state);
    }

    /// A save failure must not interrupt the final frame report.
    pub fn save_on_exit(
        p: *Persistence,
        io: Io,
        gpa: Allocator,
        app: *const App,
        project: []const u8,
    ) void {
        p.save(io, gpa, app, project) catch |err| std.log.warn("GUI state not saved: {t}", .{err});
    }
};

fn clean(io: Io, path: ?[]const u8) void {
    if (path) |temporary| Dir.cwd().deleteTree(io, temporary) catch |err|
        std.log.warn("cannot remove private GUI directory {s}: {t}", .{ temporary, err });
}
