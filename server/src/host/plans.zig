//! Reads the project's plans from the state folder without opening a writer.
const std = @import("std");
const host = @import("host.zig");
const store = @import("../store/store.zig");
const planner = @import("../workers/planner.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");

const PLANS_MAX = 100;
const ReadError = store.OpenError || planner.Error || host.paths.Error || codec.EncodeError;

pub fn serve(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    params: []const host.Member,
    known: ?u32,
) void {
    const project = host.string_member(h, params, "project") orelse "";
    const index = known orelse host.project_of_id(h, project) orelse
        return host.reply_error(h, ref, id, .not_found, "no such project");
    const plan = host.int_member(params, "plan");
    if (host.members_module.find(params, "plan")) |member| {
        if (member.kind != .null) {
            if ((plan orelse 0) < 1) {
                return host.reply_error(h, ref, id, .invalid_params, "plan: a positive integer");
            }
        }
    }
    const arena = h.arena.allocator();
    const root = h.projects.items[index].root;
    const rows = read(arena, h.config.state_root, root, plan) catch |err| {
        std.log.warn("host: the plans were not read: {t}", .{err});
        return host.reply_error(h, ref, id, .internal, "the plans were not read");
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, protocol.PlanReadResult{ .plans = rows }) catch
        return host.reply_error(h, ref, id, .internal, "the plans were not encoded");
    host.reply_raw(h, ref, id, .result, out.written());
}

fn read(
    arena: std.mem.Allocator,
    state: []const u8,
    root: []const u8,
    plan: ?i64,
) ReadError![]const protocol.Plan {
    if (state.len == 0) return &.{};
    const file = try host.paths.join(arena, .native, &.{ state, "planner.db" });
    const path = try arena.dupeSentinel(u8, file, 0);
    var refusal: store.Refusal = .{};
    var db = store.open(.planner, path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => return &.{},
        else => |other| return other,
    };
    defer db.close();
    var ids = try db.prepare(
        \\SELECT id FROM plan WHERE cwd = ?1 AND (?2 IS NULL OR id = ?2)
        \\ ORDER BY updated DESC, id DESC LIMIT ?3
    );
    defer ids.finalize();
    try ids.bind_text(1, root);
    if (plan) |selected| try ids.bind_int(2, selected) else try ids.bind_null(2);
    try ids.bind_int(3, PLANS_MAX);
    var rows: std.ArrayList(protocol.Plan) = .empty;
    while (try ids.step()) {
        const record = (try planner.load(db, arena, ids.column_int(0))) orelse continue;
        const steps = try arena.alloc(protocol.PlanStep, record.steps.len);
        for (record.steps, steps) |source, *dest| {
            dest.* = .{
                .step = source.n,
                .title = source.title,
                .state = @tagName(source.state),
                .worker = if (std.mem.startsWith(u8, source.who, "yw_")) source.who else null,
                .brief = source.brief,
                .notes = source.notes,
                .needs = source.needs,
                .uses = source.uses,
            };
        }
        try rows.append(arena, .{
            .id = record.id,
            .title = record.title,
            .state = @tagName(record.state),
            .session = record.session,
            .summary = record.summary,
            .steps = steps,
        });
    }
    return rows.items;
}
