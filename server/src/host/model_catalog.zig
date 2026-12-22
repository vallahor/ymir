//! Model discovery runs off the host loop: a provider can take a timed network read. The host
//! keeps the last list of each project for `CACHE_TTL_NS`, so a list (also of a session with no
//! live runner) does not start a read or a cold runner again.

const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig");
const methods = @import("../wire/methods.zig");
const runner = @import("../runner/process.zig");
const skills = @import("../runner/skills.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");

/// How long the host serves a project's list without a new read.
pub const CACHE_TTL_NS: u64 = 5 * std.time.ns_per_min;
pub const READ_SLOT: u16 = 0;
pub const REFRESH_SLOT: u16 = 1;
/// The encoded `model/list` result of one project and the monotonic time of its read.
pub const Cached = struct {
    project: u32,
    at_ns: u64,
    /// Owned by the host's gpa.
    result: []u8,
};

/// A client that asked for the list of the project while its read runs.
const Waiter = struct {
    client: host.Ref,
    /// Owned by the host's gpa.
    id: []u8,
};

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: host.Ref,
    id: []const u8,
    io: std.Io,
    project: u32,
    options: runner.ProjectModels,
    /// Where the user's own skills are.
    home: []const u8,
    result: ?[]const u8 = null,
    needs_refresh: bool = false,
    /// More clients of the same project; touched on the loop only. Owned by the host's gpa.
    waiters: std.ArrayList(Waiter) = .empty,
    /// A change came during the read: its list is replied but not kept.
    stale: bool = false,
};

pub const RefreshJob = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: runner.ProjectModels,
};

/// What `submit` did: `busy` when a read of another project runs, and nothing was replied.
pub const Admit = enum { taken, busy };

/// Answers from the cache, joins the read of the same project, or starts a read.
pub fn submit(h: *host.Host, ref: host.Ref, id: []const u8, project: u32) Admit {
    if (serve_cached(h, ref, id, project)) return .taken;
    if (h.catalog_job) |*job| {
        if (job.project != project) return .busy;
        const id_copy = h.gpa.dupe(u8, id) catch {
            host.reply_error(h, ref, id, .internal, "cannot wait for the model catalog read");
            return .taken;
        };
        job.waiters.append(h.gpa, .{ .client = ref, .id = id_copy }) catch {
            h.gpa.free(id_copy);
            host.reply_error(h, ref, id, .internal, "cannot wait for the model catalog read");
        };
        return .taken;
    }
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    const id_copy = arena.allocator().dupe(u8, id) catch {
        arena.deinit();
        host.reply_error(h, ref, id, .internal, "cannot start model catalog read");
        return .taken;
    };
    h.catalog_job = .{
        .arena = arena,
        .client = ref,
        .id = id_copy,
        .io = h.io,
        .project = project,
        .options = .{
            .root = h.projects.items[project].root,
            .state = h.config.state_root,
            .clock = h.config.clock,
            .env = h.config.subagent_env,
        },
        .home = h.config.home,
    };
    h.pool.submit(.{
        .run = read,
        .context = &h.catalog_job.?,
        .token = host.token(.model_catalog, READ_SLOT, 0, 0),
    }) catch {
        release_read(h);
        host.reply_overloaded(h, ref, id, "cannot queue model catalog read");
    };
    return .taken;
}

/// Replies with the project's list when the host read it less than `CACHE_TTL_NS` ago.
pub fn serve_cached(h: *host.Host, ref: host.Ref, id: []const u8, project: u32) bool {
    const now = h.config.clock.monotonic_ns();
    for (h.catalog_cache.items) |entry| {
        if (entry.project != project) continue;
        if (now -| entry.at_ns >= CACHE_TTL_NS) return false;
        host.reply_raw(h, ref, id, .result, entry.result);
        return true;
    }
    return false;
}

/// Keeps `result` as the project's list (a copy).
pub fn remember(h: *host.Host, project: u32, result: []const u8) std.mem.Allocator.Error!void {
    const copy = try h.gpa.dupe(u8, result);
    const now = h.config.clock.monotonic_ns();
    for (h.catalog_cache.items) |*entry| {
        if (entry.project != project) continue;
        h.gpa.free(entry.result);
        entry.result = copy;
        entry.at_ns = now;
        return;
    }
    const entry: Cached = .{ .project = project, .at_ns = now, .result = copy };
    h.catalog_cache.append(h.gpa, entry) catch |err| {
        h.gpa.free(copy);
        return err;
    };
}

/// Drops every kept list: a key, a sign-in, a plugin or a setting can change the models.
pub fn forget(h: *host.Host) void {
    for (h.catalog_cache.items) |entry| h.gpa.free(entry.result);
    h.catalog_cache.clearRetainingCapacity();
    if (h.catalog_job) |*job| job.stale = true;
}

/// True for the requests after which a kept list can be wrong.
pub fn changes_models(index: methods.Index) bool {
    return switch (index) {
        .@"settings/write",
        .@"x-ymir/settings/reload",
        .@"x-ymir/providers/key",
        .@"x-ymir/providers/signin",
        .@"x-ymir/providers/custom",
        .@"x-ymir/providers/models",
        .@"x-ymir/providers/pool",
        .@"x-ymir/plugin/set",
        .@"x-ymir/plugin/reload",
        => true,
        else => false,
    };
}

/// Frees the kept lists at the host's end.
pub fn deinit_cache(h: *host.Host) void {
    for (h.catalog_cache.items) |entry| h.gpa.free(entry.result);
    h.catalog_cache.deinit(h.gpa);
}

fn read(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    const arena = job.arena.allocator();
    const res = runner.project_models_checked(arena, job.io, job.options) catch return;
    var out: std.Io.Writer.Allocating = .init(arena);
    // Too many skills: the models still go out.
    const listed: []const protocol.SkillInfo =
        skills.list(arena, job.io, job.options.root, job.home) catch &.{};
    codec.encode(&out.writer, protocol.ModelListResult{
        .models = res.models,
        .skills = listed,
    }) catch return;
    job.result = out.written();
    job.needs_refresh = res.refresh_due;
}

fn run_refresh(context: *anyopaque) void {
    const job: *RefreshJob = @ptrCast(@alignCast(context));
    runner.refresh_project_catalogs(job.gpa, job.io, job.options);
}

pub fn complete(h: *host.Host) void {
    const job = if (h.catalog_job) |*entry| entry else return;
    const should_refresh = job.needs_refresh and !job.stale and !builtin.is_test;
    const refresh_options = job.options;
    defer release_read(h);
    if (job.result) |result| if (!job.stale) remember(h, job.project, result) catch |err|
        std.log.warn("model catalog: the list was not kept: {t}", .{err});
    answer(h, job.client, job.id, job.result);
    for (job.waiters.items) |waiter| answer(h, waiter.client, waiter.id, job.result);
    if (should_refresh and h.catalog_refresh_job == null) {
        h.catalog_refresh_job = .{
            .gpa = h.gpa,
            .io = h.io,
            .options = refresh_options,
        };
        h.pool.submit(.{
            .run = run_refresh,
            .context = &h.catalog_refresh_job.?,
            .token = host.token(.model_catalog, REFRESH_SLOT, 0, 0),
            .class = .background,
        }) catch {
            h.catalog_refresh_job = null;
        };
    }
}

pub fn complete_refresh(h: *host.Host) void {
    h.catalog_refresh_job = null;
    // Drop the host's in-memory cache so the next `model/list` reads the refreshed disk catalogs.
    forget(h);
}

fn answer(h: *host.Host, ref: host.Ref, id: []const u8, result: ?[]const u8) void {
    if (h.client(ref) == null) return;
    if (result) |value| {
        host.reply_raw(h, ref, id, .result, value);
    } else {
        host.reply_error(h, ref, id, .internal, "model catalog read failed");
    }
    host.flush(h, ref.slot);
}

fn release_read(h: *host.Host) void {
    if (h.catalog_job) |*job| {
        for (job.waiters.items) |waiter| h.gpa.free(waiter.id);
        job.waiters.deinit(h.gpa);
        job.arena.deinit();
    }
    h.catalog_job = null;
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release(h: *host.Host) void {
    release_read(h);
    h.catalog_refresh_job = null;
}
