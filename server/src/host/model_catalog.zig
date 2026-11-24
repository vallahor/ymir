//! Model discovery runs off the host loop: a provider can take a timed network read.

const std = @import("std");
const host = @import("host.zig");
const runner = @import("../runner/process.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: host.Ref,
    id: []const u8,
    io: std.Io,
    options: runner.ProjectModels,
    result: ?[]const u8 = null,
};

pub fn submit(h: *host.Host, ref: host.Ref, id: []const u8, project: u32) void {
    if (h.catalog_job != null) {
        return host.reply_overloaded(h, ref, id, "a model catalog read is in progress");
    }
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    const id_copy = arena.allocator().dupe(u8, id) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "cannot start model catalog read");
    };
    h.catalog_job = .{
        .arena = arena,
        .client = ref,
        .id = id_copy,
        .io = h.io,
        .options = .{
            .root = h.projects.items[project].root,
            .state = h.config.state_root,
            .clock = h.config.clock,
            .env = h.config.worker_env,
        },
    };
    h.pool.submit(.{
        .run = read,
        .context = &h.catalog_job.?,
        .token = host.token(.model_catalog, 0, 0, 0),
    }) catch {
        release(h);
        return host.reply_overloaded(h, ref, id, "cannot queue model catalog read");
    };
}

fn read(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    const arena = job.arena.allocator();
    const models = runner.project_models(arena, job.io, job.options) catch return;
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, protocol.ModelListResult{ .models = models }) catch return;
    job.result = out.written();
}

pub fn complete(h: *host.Host) void {
    const job = if (h.catalog_job) |*entry| entry else return;
    defer release(h);
    if (h.client(job.client) == null) return;
    if (job.result) |result| {
        host.reply_raw(h, job.client, job.id, .result, result);
    } else {
        host.reply_error(h, job.client, job.id, .internal, "model catalog read failed");
    }
    host.flush(h, job.client.slot);
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release(h: *host.Host) void {
    if (h.catalog_job) |*job| job.arena.deinit();
    h.catalog_job = null;
}
