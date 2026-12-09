//! Own the loaded state for one window. The frame arena resets after each draw;
//! these values must survive until the last session and draft have been saved.
const std = @import("std");
const paths = @import("state_paths");
const storage = @import("state_store.zig");
const draft_images = @import("draft_images.zig");
const DRAFTS_MAX = @import("ymir_app").composer.DRAFTS_MAX;
const App = @import("ymir_app").App;
const subagents = @import("ymir_app").subagents;
const storage_scan = @import("storage_scan.zig");
const Io = std.Io;
const Dir = Io.Dir;

const Allocator = std.mem.Allocator;
const OpenError = storage.OpenError || storage.Error || paths.Error || Io.RandomSecureError ||
    Dir.CreateDirError || Dir.RealPathError;

/// The pasted texts that one Delete looks at.
const PASTES_MAX = 100_000;

pub const StateRootError = paths.Error || Dir.RealPathFileAllocError;

pub fn state_root(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
) StateRootError![]const u8 {
    const override = paths.state_override(null, env);
    const folders: paths.Folders = if (override == null)
        try paths.native_folders(arena, env)
    else
        .{ .home = "" };
    const cwd = if (override != null and !paths.is_absolute(.native, override.?))
        try Dir.cwd().realPathFileAlloc(io, ".", arena)
    else
        "";
    return (try paths.state_layout(arena, .native, folders, override, cwd)).root;
}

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
        } else try state_root(arena, io, env);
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
        const db = if (p.store) |store| store.db else null;
        try storage.bridge.restore_with_images(app, &p.state, project, db);
        if (p.root != null and p.store == null) {
            app.composer.set_notice(.failure, "Storage unavailable; state not saved.", .{});
        }
    }

    pub fn directory(p: *const Persistence) ?Dir {
        return if (p.store) |store| store.dir else null;
    }

    pub fn restore_subagents(p: *const Persistence, io: Io, app: *App) Allocator.Error!void {
        const dir = p.directory() orelse return;
        try subagents.load(&app.subagent_profiles.config, io, dir, subagents.FILE);
    }

    pub fn refresh_storage(io: Io, app: *App, directory_handle: ?Dir) bool {
        if (app.storage_page.state != .requested) return false;
        app.storage_page.state = .{ .ready = if (directory_handle) |dir| .{
            .state = storage_scan.measure(io, dir, "."),
            .pastes = storage_scan.measure(io, dir, "pastes"),
        } else .{ .state = .unreadable, .pastes = .unreadable } };
        return true;
    }

    /// reference: src/gui/app_storage.odin:44 (storage_drop_pastes): the pasted texts older than
    /// a day go (a queued or drafted prompt may still cite a newer one). The names are read
    /// first, then removed. An entry that fails stays.
    pub fn drop_pastes(io: Io, arena: Allocator, dir: Dir, now: Io.Timestamp) Allocator.Error!void {
        var pastes = dir.openDir(io, "pastes", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |rest| return std.log.warn("Cannot open the pasted texts: {t}", .{rest}),
        };
        defer pastes.close(io);
        const day_ago = now.nanoseconds - std.time.ns_per_day;
        var old: std.ArrayList([]const u8) = .empty;
        var iterator = pastes.iterate();
        for (0..PASTES_MAX) |_| {
            const entry = iterator.next(io) catch |err| {
                std.log.warn("Cannot list the pasted texts: {t}", .{err});
                break;
            } orelse break;
            const stat = pastes.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                continue;
            if (stat.mtime.nanoseconds >= day_ago) continue;
            try old.append(arena, try arena.dupe(u8, entry.name));
        }
        for (old.items) |name| pastes.deleteTree(io, name) catch |err| {
            std.log.warn("Cannot delete the pasted text {s}: {t}", .{ name, err });
        };
    }

    pub fn save(
        p: *Persistence,
        io: Io,
        gpa: std.mem.Allocator,
        app: *const App,
        project: []const u8,
    ) storage.Error!void {
        const store = if (p.store) |*found| found else return;
        const now = Io.Timestamp.now(io, .real).toMilliseconds();
        const arena = p.arena.allocator();
        var next = p.state;
        try storage.bridge.capture(arena, &next, app, project, now);
        if (store.db) |db| {
            db.begin_immediate() catch return error.StateWriteFailed;
            errdefer db.rollback();
            const first = p.state.drafts.len -| DRAFTS_MAX;
            for (p.state.drafts[first..]) |old| {
                draft_images.clear(db, old.key.bytes) catch return error.StateWriteFailed;
            }
            const composer = &app.composer;
            const live_key = app.current() orelse app.new_draft_key;
            for (composer.drafts.items) |draft| {
                const key = composer.draft_bytes.items[draft.key.start..][0..draft.key.len];
                const body = composer.draft_bytes.items[draft.text.start..][0..draft.text.len];
                draft_images.save(db, arena, app, key, body, now) catch |err|
                    return save_error(err);
            }
            const live = if (composer.history_cursor != null) composer.draft.items else composer.text();
            if (live_key.len > 0) draft_images.save(db, arena, app, live_key, live, now) catch |err|
                return save_error(err);
            try store.save(io, gpa, &next);
            db.commit() catch return error.StateWriteFailed;
        } else {
            try store.save(io, gpa, &next);
        }
        p.state = next;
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
        if (app.subagent_profiles.changed) {
            const dir = p.directory() orelse return;
            if (!subagents.save(&app.subagent_profiles.config, io, dir)) {
                std.log.warn("Subagent profiles not saved.", .{});
            }
        }
    }
};

fn save_error(err: draft_images.StoreError) storage.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.StateWriteFailed,
    };
}

fn clean(io: Io, path: ?[]const u8) void {
    if (path) |temporary| Dir.cwd().deleteTree(io, temporary) catch |err|
        std.log.warn("cannot remove private GUI directory {s}: {t}", .{ temporary, err });
}
