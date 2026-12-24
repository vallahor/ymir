//! Own the loaded state for one window. The frame arena resets after each draw;
//! these values must survive until the last session and draft have been saved.
const std = @import("std");
const paths = @import("state_paths");
const storage = @import("state_store.zig");
const draft_images = @import("draft_images.zig");
const queue_rows = @import("queue_rows.zig");
const state_db = @import("state_db");
const App = @import("ymir_app").App;
const subagents = @import("ymir_app").subagents;
const Io = std.Io;
const Dir = Io.Dir;

const Allocator = std.mem.Allocator;
const OpenError = storage.OpenError || storage.Error || paths.Error || Io.RandomSecureError ||
    Dir.CreateDirError || Dir.RealPathError;

/// The pasted texts that one Delete looks at.
const PASTES_MAX = 100_000;
/// The app that holds the lock on this file owns the waiting prompts and saves while it runs.
/// A second app would send them again. The system drops the lock when the process ends.
const LOCK_FILE = "gui.lock";
/// The layout and the drafts are saved this long after the first change.
const SAVE_DELAY_MS = 2_000;
/// The wait after a save that failed while the app runs.
const SAVE_RETRY_MS = 10_000;
/// The frame loop does not wait longer than this for another writer of the database.
const RUNNING_BUSY_MS = 20;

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
    lock: ?Io.File = null,
    queues: queue_rows.Saved = .{},
    /// The memory of `state` after the first save; before it, `arena` holds the state.
    saved_arena: ?std.heap.ArenaAllocator = null,
    /// What the last save wrote. The images of the drafts are written only for a new draft.
    written: ?struct { state: u64, drafts: u64 } = null,
    save_at_ms: ?u64 = null,
    queue_retry_ms: u64 = 0,
    warned: bool = false,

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
        p.lock = p.store.?.dir.createFile(io, LOCK_FILE, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| blk: {
            std.log.warn("Waiting prompts are not saved in this window ({t})", .{err});
            break :blk null;
        };
    }

    pub fn close(p: *Persistence, io: Io) void {
        if (p.lock) |file| file.close(io);
        if (p.store) |*store| store.close(io);
        clean(io, p.temporary);
        p.queues.deinit(p.arena.child_allocator);
        if (p.saved_arena) |*arena| arena.deinit();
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
            const entry = (iterator.next(io) catch |err| {
                std.log.warn("Cannot list the pasted texts: {t}", .{err});
                break;
            }) orelse break;
            const stat = pastes.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                continue;
            if (stat.mtime.nanoseconds >= day_ago) continue;
            try old.append(arena, try arena.dupe(u8, entry.name));
        }
        for (old.items) |name| pastes.deleteTree(io, name) catch |err| {
            std.log.warn("Cannot delete the pasted text {s}: {t}", .{ name, err });
        };
    }

    /// Brings the waiting prompts of the last run back. Call it after `restore`.
    pub fn restore_queues(p: *Persistence, io: Io, app: *App) Allocator.Error!void {
        const db = p.queue_db() orelse return;
        const now = Io.Timestamp.now(io, .real).toMilliseconds();
        p.queues.load(p.arena.child_allocator, db, app, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.log.warn("The waiting prompts did not come back: {t}", .{err}),
        };
    }

    fn queue_db(p: *const Persistence) ?state_db.Db {
        if (p.lock == null) return null;
        return if (p.store) |store| store.db else null;
    }

    pub fn save(
        p: *Persistence,
        io: Io,
        gpa: Allocator,
        app: *const App,
        project: []const u8,
    ) storage.Error!void {
        const queues = p.save_queues(io, app);
        try p.save_state(io, gpa, app, project);
        return queues;
    }

    fn save_queues(p: *Persistence, io: Io, app: *const App) storage.Error!void {
        const db = p.queue_db() orelse return;
        const now = Io.Timestamp.now(io, .real).toMilliseconds();
        p.queues.save(p.arena.child_allocator, db, app, now) catch |err| return save_error(err);
    }

    fn save_state(
        p: *Persistence,
        io: Io,
        gpa: Allocator,
        app: *const App,
        project: []const u8,
    ) storage.Error!void {
        const store = if (p.store) |*found| found else return;
        const now = Io.Timestamp.now(io, .real).toMilliseconds();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var next = p.state;
        try storage.bridge.capture(arena, &next, app, project, now);
        const bytes = try storage.encode(arena, &next);
        const state_hash = std.hash.Wyhash.hash(0, bytes);
        const drafts_hash = hash_drafts(app);
        const drafts_changed = if (p.written) |old| old.drafts != drafts_hash else true;
        if (!drafts_changed and p.written.?.state == state_hash) return;
        var kept: std.heap.ArenaAllocator = .init(p.arena.child_allocator);
        errdefer kept.deinit();
        const state = try storage.parse(kept.allocator(), bytes);
        if (store.db) |db| {
            db.begin_immediate() catch return error.StateWriteFailed;
            errdefer db.rollback();
            if (drafts_changed) {
                p.save_images(db, arena, app, now) catch |err| return save_error(err);
            }
            try store.write(io, bytes);
            db.commit() catch return error.StateWriteFailed;
        } else {
            try store.write(io, bytes);
        }
        if (p.saved_arena) |*old| old.deinit();
        p.saved_arena = kept;
        p.state = state;
        p.written = .{ .state = state_hash, .drafts = drafts_hash };
    }

    fn save_images(
        p: *const Persistence,
        db: state_db.Db,
        arena: Allocator,
        app: *const App,
        now: i64,
    ) draft_images.StoreError!void {
        const pos = draft_images.DRAFT_POS;
        for (p.state.drafts) |old| try draft_images.clear(db, old.key.bytes, pos);
        const composer = &app.composer;
        for (composer.drafts.items) |draft| {
            const key = composer.draft_bytes.items[draft.key.start..][0..draft.key.len];
            const body = composer.draft_bytes.items[draft.text.start..][0..draft.text.len];
            try draft_images.save(db, arena, app, key, pos, body, now);
        }
        const live_key = app.current() orelse app.new_draft_key;
        if (live_key.len == 0) return;
        try draft_images.save(db, arena, app, live_key, pos, composer.own_draft().text, now);
    }

    /// Saves while the app runs, so that a crash loses little: the waiting prompts at once, the
    /// rest `SAVE_DELAY_MS` after a change. Returns the wait for the next call that has work.
    pub fn save_running(
        p: *Persistence,
        io: Io,
        gpa: Allocator,
        app: *const App,
        changed: bool,
        now_ms: u64,
    ) ?u32 {
        const store = if (p.store) |*found| found else return null;
        if (p.lock == null) return null;
        if (store.db) |db| db.busy_timeout(RUNNING_BUSY_MS) catch |err|
            std.log.debug("GUI state: no short wait: {t}", .{err});
        defer if (store.db) |db| db.busy_timeout(state_db.BUSY_TIMEOUT_MS) catch |err|
            std.log.debug("GUI state: no long wait: {t}", .{err});
        if (now_ms >= p.queue_retry_ms) p.save_queues(io, app) catch |err| {
            p.queue_retry_ms = now_ms + SAVE_DELAY_MS;
            p.save_at_ms = @min(p.save_at_ms orelse p.queue_retry_ms, p.queue_retry_ms);
            p.warn_running(err);
        };
        if (changed and p.save_at_ms == null) p.save_at_ms = now_ms + SAVE_DELAY_MS;
        const at_ms = p.save_at_ms orelse return null;
        if (now_ms < at_ms) return @intCast(at_ms - now_ms);
        p.save_at_ms = null;
        if (p.save_state(io, gpa, app, app.project_root())) {
            if (p.queue_retry_ms <= now_ms) p.warned = false;
        } else |err| {
            p.save_at_ms = now_ms + SAVE_RETRY_MS;
            p.warn_running(err);
        }
        // A queue that failed in this call has its own, earlier time.
        if (p.queue_retry_ms > now_ms) p.save_at_ms = p.queue_retry_ms;
        return if (p.save_at_ms) |next_ms| @intCast(next_ms - now_ms) else null;
    }

    /// One line for a row of failures, not one for each try.
    fn warn_running(p: *Persistence, err: storage.Error) void {
        if (!p.warned) std.log.warn("GUI state not saved while running: {t}", .{err});
        p.warned = true;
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

/// The text in the box and in the kept drafts, with the ids of their images.
fn hash_drafts(app: *const App) u64 {
    const composer = &app.composer;
    var hasher: std.hash.Wyhash = .init(0);
    queue_rows.hash_text(&hasher, app.current() orelse app.new_draft_key);
    queue_rows.hash_text(&hasher, composer.own_draft().text);
    for (composer.drafts.items) |draft| {
        const key = composer.draft_bytes.items[draft.key.start..][0..draft.key.len];
        const body = composer.draft_bytes.items[draft.text.start..][0..draft.text.len];
        queue_rows.hash_text(&hasher, key);
        queue_rows.hash_text(&hasher, body);
    }
    return hasher.final();
}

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
