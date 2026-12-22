//! The frame-level cache equivalence oracle. Two captures of one app state (a warm context
//! with its caches and a cold one, or two paint paths) must agree on what a person and the
//! platform see: the render commands, the hit zones, the tab stops and the accessibility nodes.
//! `expect_damage_equivalent` checks a damage-region redraw against a full redraw, and
//! `ConformanceTable` runs one check over a table of cases.

const std = @import("std");
const ymui = @import("ymui");
const diagnostics = @import("diagnostics.zig");
const query = @import("query.zig");

const Allocator = std.mem.Allocator;
const Frame = ymui.Frame;
const Context = ymui.Context;
const Command = ymui.command.Command;
const Rect = ymui.metrics.Rect;
const Diagnostics = diagnostics.Diagnostics;

/// One frame, the context that built it and its snapshot, valid for the call that receives
/// it. The snapshot holds the accessibility nodes: a context answers layout queries only
/// while its frame is the current one.
pub const Capture = struct {
    frame: *const Frame,
    ctx: *const Context,
    snapshot: *const query.FrameSnapshot,
};

pub const CacheLayers = ymui.context.CacheLayers;

/// Incremental cache layer presets checked against the cold pass (docs/design/levi.md §5.5).
pub const CACHE_LAYER_PROFILES = [_]CacheLayers{
    .{ .measure = true, .layout = false, .subtree = false },
    .{ .measure = true, .layout = true, .subtree = false },
    .{ .measure = true, .layout = true, .subtree = true },
};

pub const Aspects = struct {
    commands: bool = true,
    hit_zones: bool = true,
    tab_stops: bool = true,
    a11y: bool = true,
};

pub const Error = Allocator.Error || error{OracleMismatch};
pub const MismatchError = error{OracleMismatch};

pub fn expect_equivalent(
    a: Capture,
    b: Capture,
    aspects: Aspects,
    diag: *Diagnostics,
) MismatchError!void {
    if (aspects.commands) {
        try expect_commands(a.frame, b.frame, a.frame.commands, b.frame.commands, diag);
    }
    if (aspects.hit_zones) try expect_hit_zones(a.ctx, b.ctx, diag);
    if (aspects.tab_stops) try expect_tab_stops(a.ctx, b.ctx, diag);
    if (aspects.a11y) try expect_a11y(a.snapshot, b.snapshot, diag);
}

/// The commands that touch `damage` are the same in a partial redraw and in a full redraw.
pub fn expect_damage_equivalent(
    scratch: Allocator,
    full: *const Frame,
    partial: *const Frame,
    damage: Rect,
    diag: *Diagnostics,
) Error!void {
    const a = try touching(scratch, full.commands, damage);
    defer scratch.free(a);
    const b = try touching(scratch, partial.commands, damage);
    defer scratch.free(b);
    expect_commands(full, partial, a, b, diag) catch |err| switch (err) {
        error.OracleMismatch => {
            diag.field = .damage;
            return error.OracleMismatch;
        },
    };
}

fn touching(scratch: Allocator, commands: []const Command, damage: Rect) Allocator.Error![]Command {
    var out: std.ArrayList(Command) = .empty;
    errdefer out.deinit(scratch);
    for (commands) |item| {
        if (query.intersect(item.box, damage) == null) continue;
        try out.append(scratch, item);
    }
    return out.toOwnedSlice(scratch);
}

fn expect_commands(
    frame_a: *const Frame,
    frame_b: *const Frame,
    a: []const Command,
    b: []const Command,
    diag: *Diagnostics,
) error{OracleMismatch}!void {
    if (a.len != b.len) {
        count_mismatch(diag, "frame", .commands, a.len, b.len);
        return error.OracleMismatch;
    }
    for (a, b, 0..) |*x, *y, index| {
        if (same_command(frame_a, frame_b, x, y)) continue;
        var path_buffer: [48]u8 = undefined;
        const path = std.mem.print(&path_buffer, "command[{d}]", .{index}) catch "command";
        report_command(diag, path, frame_a, frame_b, x, y);
        return error.OracleMismatch;
    }
}

fn same_command(fa: *const Frame, fb: *const Frame, x: *const Command, y: *const Command) bool {
    return std.meta.eql(x.box, y.box) and x.z == y.z and
        x.surface_distance == y.surface_distance and
        same_kind(fa, fb, x.kind, y.kind) and same_user_data(fa, fb, x, y);
}

/// Names the first difference: the kind, the box, the layer, the payload or the user data.
fn report_command(
    diag: *Diagnostics,
    path: []const u8,
    fa: *const Frame,
    fb: *const Frame,
    x: *const Command,
    y: *const Command,
) void {
    const tag_x = std.meta.activeTag(x.kind);
    const tag_y = std.meta.activeTag(y.kind);
    if (tag_x != tag_y) {
        diag.mismatch(path, .commands, .{ .text = @tagName(tag_x) }, .{ .text = @tagName(tag_y) });
    } else if (!std.meta.eql(x.box, y.box)) {
        diag.mismatch(path, .commands, .{ .rect = x.box }, .{ .rect = y.box });
    } else if (x.z != y.z) {
        diag.mismatch(path, .commands, .{ .integer = x.z }, .{ .integer = y.z });
    } else if (!same_kind(fa, fb, x.kind, y.kind)) {
        switch (x.kind) {
            .text => |p| {
                const ta = fa.bytes(p.text);
                const tb = fb.bytes(y.kind.text.text);
                if (std.mem.eql(u8, ta, tb)) {
                    diag.mismatch(
                        path,
                        .commands,
                        .{ .text = "text attributes" },
                        .{ .text = "other text attributes" },
                    );
                } else {
                    diag.mismatch(path, .commands, .{ .text = ta }, .{ .text = tb });
                }
            },
            else => diag.mismatch(
                path,
                .commands,
                .{ .text = @tagName(tag_x) },
                .{ .text = "other payload" },
            ),
        }
    } else {
        diag.mismatch(path, .commands, .{ .text = "same user data" }, .{ .text = "other" });
    }
}

/// The payloads match: colors, radii, widths, flags, and the bytes and points that their
/// spans and indices name (each frame resolves its own spans).
fn same_kind(fa: *const Frame, fb: *const Frame, x: Command.Kind, y: Command.Kind) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .text => |p| {
            const q = y.text;
            var p_rest = p;
            p_rest.text = q.text;
            if (!std.meta.eql(p_rest, q)) return false;
            return std.mem.eql(u8, fa.bytes(p.text), fb.bytes(q.text));
        },
        .image => |p| return same_image(fa, fb, p, y.image),
        .shape => |index| return same_shape(fa, fb, fa.shape(index), fb.shape(y.shape)),
        .custom => |p| switch (p) {
            .shimmer => |s| {
                if (y.custom != .shimmer) return false;
                const t = y.custom.shimmer;
                var s_rest = s;
                s_rest.text = t.text;
                if (!std.meta.eql(s_rest, t)) return false;
                return std.mem.eql(u8, fa.bytes(s.text), fb.bytes(t.text));
            },
            .color, .popup_shadow, .composer_hill => return std.meta.eql(x, y),
        },
        .rectangle,
        .border,
        .scissor_start,
        .scissor_end,
        .overlay_start,
        .overlay_end,
        => return std.meta.eql(x, y),
    }
}

fn same_image(
    fa: *const Frame,
    fb: *const Frame,
    p: ymui.command.Image,
    q: ymui.command.Image,
) bool {
    var p_rest = p;
    if (p.fallback) |pf| {
        const qf = q.fallback orelse return false;
        if (!std.mem.eql(u8, fa.bytes(pf.text), fb.bytes(qf.text))) return false;
        p_rest.fallback.?.text = qf.text;
    }
    return std.meta.eql(p_rest, q);
}

fn same_shape(
    fa: *const Frame,
    fb: *const Frame,
    p: ymui.command.Shape,
    q: ymui.command.Shape,
) bool {
    const pp = fa.points(p.points);
    const qp = fb.points(q.points);
    if (pp.len != qp.len) return false;
    for (pp, qp) |m, n| {
        if (!std.meta.eql(m, n)) return false;
    }
    var p_rest = p;
    p_rest.points = q.points;
    return std.meta.eql(p_rest, q);
}

fn same_user_data(fa: *const Frame, fb: *const Frame, x: *const Command, y: *const Command) bool {
    const da = fa.user_data(x);
    const db = fb.user_data(y);
    if (da == null or db == null) return da == null and db == null;
    const p = da.?;
    const q = db.?;
    if (!std.mem.eql(u8, fa.bytes(p.label), fb.bytes(q.label))) return false;
    if (!std.mem.eql(u8, fa.bytes(p.value), fb.bytes(q.value))) return false;
    if (!std.mem.eql(u8, fa.bytes(p.contents), fb.bytes(q.contents))) return false;
    if (!std.mem.eql(u8, fa.bytes(p.link), fb.bytes(q.link))) return false;
    if (!std.mem.eql(u8, fa.bytes(p.marks), fb.bytes(q.marks))) return false;
    if (!std.mem.eql(u8, fa.bytes(p.tag), fb.bytes(q.tag))) return false;
    var p_rest = p.*;
    p_rest.label = q.label;
    p_rest.value = q.value;
    p_rest.contents = q.contents;
    p_rest.link = q.link;
    p_rest.marks = q.marks;
    p_rest.tag = q.tag;
    return std.meta.eql(p_rest, q.*);
}

fn expect_rects(
    name: []const u8,
    a: []const Rect,
    b: []const Rect,
    diag: *Diagnostics,
) error{OracleMismatch}!void {
    if (a.len == b.len) {
        for (a, b) |x, y| {
            if (std.meta.eql(x, y)) continue;
            diag.mismatch(name, .hit_zones, .{ .rect = x }, .{ .rect = y });
            return error.OracleMismatch;
        }
        return;
    }
    count_mismatch(diag, name, .hit_zones, a.len, b.len);
    return error.OracleMismatch;
}

fn expect_hit_zones(
    a: *const Context,
    b: *const Context,
    diag: *Diagnostics,
) error{OracleMismatch}!void {
    try expect_rects("hover", a.hover_rects_buf.items, b.hover_rects_buf.items, diag);
    try expect_rects("track", a.track_rects_buf.items, b.track_rects_buf.items, diag);
    const oa = a.occluders.items;
    const ob = b.occluders.items;
    if (oa.len != ob.len) {
        count_mismatch(diag, "occluders", .hit_zones, oa.len, ob.len);
        return error.OracleMismatch;
    }
    for (oa, ob) |x, y| {
        if (std.meta.eql(x, y)) continue;
        diag.mismatch("occluders", .hit_zones, .{ .rect = x.box }, .{ .rect = y.box });
        return error.OracleMismatch;
    }
}

fn expect_tab_stops(
    a: *const Context,
    b: *const Context,
    diag: *Diagnostics,
) error{OracleMismatch}!void {
    const sa = a.tabs.stops.items;
    const sb = b.tabs.stops.items;
    if (sa.len != sb.len) {
        count_mismatch(diag, "tabs", .tab_stops, sa.len, sb.len);
        return error.OracleMismatch;
    }
    for (sa, sb, 0..) |x, y, index| {
        if (same_tab_stop(x, y)) continue;
        diag.mismatch(
            "tabs",
            .tab_stops,
            .{ .integer = @intCast(index) },
            .{ .text = "other stop" },
        );
        return error.OracleMismatch;
    }
    if (a.tabs.visible != b.tabs.visible) {
        const want: diagnostics.Value = .{ .boolean = a.tabs.visible };
        diag.mismatch("tabs.visible", .tab_stops, want, .{ .boolean = b.tabs.visible });
        return error.OracleMismatch;
    }
    if (a.focus != b.focus) {
        diag.mismatch("focus", .focused, .{ .text = "same focus" }, .{ .text = "other focus" });
        return error.OracleMismatch;
    }
}

/// The id, the group path up to its depth and the trap that holds the stop.
fn same_tab_stop(x: ymui.focus.TabStop, y: ymui.focus.TabStop) bool {
    if (x.id != y.id or x.depth != y.depth or x.trap != y.trap) return false;
    return std.mem.eql(u16, x.path[0..x.depth], y.path[0..y.depth]);
}

fn expect_a11y(
    a: *const query.FrameSnapshot,
    b: *const query.FrameSnapshot,
    diag: *Diagnostics,
) error{OracleMismatch}!void {
    if (a.nodes.len != b.nodes.len) {
        count_mismatch(diag, "a11y", .a11y, a.nodes.len, b.nodes.len);
        return error.OracleMismatch;
    }
    for (0..a.nodes.len) |index| {
        const node_index: query.NodeIndex = @fromBackingInt(@as(u32, @intCast(index)));
        const x = a.view(node_index);
        const y = b.view(node_index);
        const path = x.id_path;
        if (!std.mem.eql(u8, x.id_path, y.id_path)) {
            diag.mismatch(path, .a11y, .{ .text = x.id_path }, .{ .text = y.id_path });
            return error.OracleMismatch;
        }
        if (x.role != y.role) {
            diag.mismatch(path, .role, .{ .role = x.role }, .{ .role = y.role });
            return error.OracleMismatch;
        }
        if (!std.mem.eql(u8, x.name, y.name)) {
            diag.mismatch(path, .name, .{ .text = x.name }, .{ .text = y.name });
            return error.OracleMismatch;
        }
        if (!std.mem.eql(u8, x.value, y.value)) {
            diag.mismatch(path, .value, .{ .text = x.value }, .{ .text = y.value });
            return error.OracleMismatch;
        }
        if (@as(u8, @bitCast(x.state)) != @as(u8, @bitCast(y.state))) {
            diag.mismatch(path, .a11y, .{ .text = "same state" }, .{ .text = "other state" });
            return error.OracleMismatch;
        }
        const parent_x = a.nodes[index].parent;
        const parent_y = b.nodes[index].parent;
        if (parent_x != parent_y) {
            const want: diagnostics.Value = .{ .integer = node_index_value(parent_x) };
            diag.mismatch(path, .a11y, want, .{ .integer = node_index_value(parent_y) });
            return error.OracleMismatch;
        }
        if (!std.meta.eql(x.rect, y.rect)) {
            diag.mismatch(path, .a11y, .{ .rect = x.rect }, .{ .rect = y.rect });
            return error.OracleMismatch;
        }
    }
}
/// The parent index, or -1 for none.
fn node_index_value(index: query.NodeIndex) i64 {
    if (index == .none) return -1;
    return @backingInt(index);
}

fn count_mismatch(
    diag: *Diagnostics,
    name: []const u8,
    field: diagnostics.Field,
    expected: usize,
    actual: usize,
) void {
    const want: diagnostics.Value = .{ .integer = @intCast(expected) };
    diag.mismatch(name, field, want, .{ .integer = @intCast(actual) });
}

/// Runs one check over each case of a table; the report names the first failing case.
pub fn ConformanceTable(comptime Case: type, comptime CheckError: type) type {
    return struct {
        pub const Check = *const fn (case: *const Case, diag: *Diagnostics) CheckError!void;
        pub const Report = struct {
            passed: u32 = 0,
            failed: u32 = 0,
            first_failed: ?u32 = null,
        };

        pub fn run(cases: []const Case, check: Check, diag: *Diagnostics) Report {
            var report: Report = .{};
            for (cases, 0..) |*case, index| {
                if (check(case, diag)) |_| {
                    report.passed += 1;
                } else |_| {
                    report.failed += 1;
                    if (report.first_failed == null) report.first_failed = @intCast(index);
                }
            }
            return report;
        }
    };
}

/// Runs a multi-frame scene once with all caches bypassed (`cache_bypass = true`, cold reference)
/// and once for each candidate `CacheLayers` profile (`L1`, `L1+L2`, `L1+L2+L3`), asserting on
/// every frame that render commands, hit zones, focus tab stops, and a11y nodes are bit-equal.
pub fn expect_cache_layers_equivalent(
    gpa: Allocator,
    comptime Scene: type,
    comptime init_scene: fn (gpa: Allocator) anyerror!Scene,
    comptime deinit_scene: fn (*Scene, Allocator) void,
    comptime step_frame: fn (*Scene, *Context, u32) anyerror!void,
    frame_count: u32,
    metrics_init: ymui.metrics.Metrics,
    options: ymui.context.Options,
) !void {
    for (CACHE_LAYER_PROFILES) |layers| {
        var cold_scene = try init_scene(gpa);
        defer deinit_scene(&cold_scene, gpa);
        var warm_scene = try init_scene(gpa);
        defer deinit_scene(&warm_scene, gpa);

        var cold_r: ymui.testing.Testing = .init(gpa, metrics_init);
        defer cold_r.deinit();
        var warm_r: ymui.testing.Testing = .init(gpa, metrics_init);
        defer warm_r.deinit();

        const cold_ctx = try Context.create(gpa, options);
        defer cold_ctx.destroy(gpa);
        cold_ctx.set_cache_bypass(true);

        const warm_ctx = try Context.create(gpa, options);
        defer warm_ctx.destroy(gpa);
        warm_ctx.set_cache_layers(layers);

        var events_empty: ymui.EventList = .empty;
        var diag: Diagnostics = .{};

        for (0..frame_count) |frame_idx_usize| {
            const frame_idx: u32 = @intCast(frame_idx_usize);
            const now_ms: u64 = 1000 + @as(u64, frame_idx) * 16;

            try ymui.begin(cold_ctx, .{
                .metrics = cold_r.frame_metrics,
                .measure = .of(&cold_r),
                .events = &events_empty,
                .now_ms = now_ms,
                .support_hover = true,
            });
            try step_frame(&cold_scene, cold_ctx, frame_idx);
            const cold_frame = try ymui.end(cold_ctx);
            var snap_arena: std.heap.ArenaAllocator = .init(gpa);
            defer snap_arena.deinit();
            const cold_snap = try query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &cold_frame,
                cold_ctx,
            );

            try ymui.begin(warm_ctx, .{
                .metrics = warm_r.frame_metrics,
                .measure = .of(&warm_r),
                .events = &events_empty,
                .now_ms = now_ms,
                .support_hover = true,
            });
            try step_frame(&warm_scene, warm_ctx, frame_idx);
            const warm_frame = try ymui.end(warm_ctx);
            const warm_snap = try query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &warm_frame,
                warm_ctx,
            );

            errdefer std.debug.print(
                "oracle mismatch: layers=({},{},{}) frame={} field={?t} diag={s}\n",
                .{
                    layers.measure,
                    layers.layout,
                    layers.subtree,
                    frame_idx,
                    diag.field,
                    diag.message(),
                },
            );
            try expect_equivalent(
                .{ .frame = &cold_frame, .ctx = cold_ctx, .snapshot = &cold_snap },
                .{ .frame = &warm_frame, .ctx = warm_ctx, .snapshot = &warm_snap },
                .{},
                &diag,
            );
        }
    }
}

test "oracle: Layer 1/2/3 caches match cold pass across idle, hover, version, and state" {
    const testing = std.testing;
    const cached_mod = @import("../layout/cached.zig");
    const Scene = struct {
        row_versions: [4]u64 = .{ 1, 1, 1, 1 },
        fn init(_: Allocator) !@This() {
            return .{};
        }
        fn deinit(_: *@This(), _: Allocator) void {}
        fn draw_row(ctx: *Context, idx: usize, ver: u64) ymui.context.Error!void {
            const st = try ctx.state(u32, try ctx.make_id(@src(), .{ .number = idx }), 0, 7);
            const open = ymui.elements.open(ctx);
            const row_id = try ctx.make_id(@src(), .{ .number = idx });
            const t = try open.begin_and_close(
                ctx,
                ymui.elements.div().with_id(row_id).w(.{ .fixed = 300 }).h(.{ .fixed = 28 })
                    .bg(.surface).semantic(.button).label("Cached row"),
            );
            defer t.end(ctx);
            _ = try ctx.tab_stop(row_id, .stop, @intCast(idx));
            if (ctx.target_of(row_id)) |target| {
                _ = ctx.hovered(target);
            }
            var buf: [48]u8 = undefined;
            const txt = std.mem.print(&buf, "Row {d} v{d} state={d}", .{
                idx, ver, st.*,
            }) catch "Row";
            var text_tree = ymui.elements.open(ctx);
            defer text_tree.close();
            try text_tree.lower(ctx, ymui.elements.text(txt).key(idx));
        }
        fn step(self: *@This(), ctx: *Context, frame_idx: u32) !void {
            // Mutate row 2 on frame 3; hover row 1 on frame 4 and leave on frame 5.
            if (frame_idx == 3) self.row_versions[2] += 1;
            if (frame_idx == 4) ctx.pointer_position = .{ .x = 40, .y = 40 };
            if (frame_idx == 5) ctx.pointer_position = .{ .x = -1, .y = -1 };
            const root = try ymui.elements.open(ctx).begin_and_close(
                ctx,
                ymui.elements.div().at(@src()).flex_col().w(.{ .fixed = 320 }).h(.{ .fixed = 200 }),
            );
            defer root.end(ctx);
            for (0..self.row_versions.len) |i| {
                const key_id = try ctx.make_id(@src(), .{ .number = i });
                try cached_mod.cached(ctx, .{
                    .id = key_id,
                    .version = self.row_versions[i],
                    .constraints = .{
                        .avail_width = .{ .definite = 300 },
                        .avail_height = .max_content,
                    },
                }, draw_row, .{ i, self.row_versions[i] });
            }
        }
    };

    try expect_cache_layers_equivalent(
        testing.allocator,
        Scene,
        Scene.init,
        Scene.deinit,
        Scene.step,
        7,
        .pixels(.{ .width = 320, .height = 200 }, 1.0),
        .{ .elements_max = 256, .commands_max = 512, .text_bytes_max = 16 * 1024 },
    );

    // Also confirm warm L3 hits actually occur on steady frames and retain state across sweep.
    var r: ymui.testing.Testing = .init(
        testing.allocator,
        .pixels(.{ .width = 320, .height = 200 }, 1.0),
    );
    defer r.deinit();
    const ctx = try Context.create(testing.allocator, .{
        .elements_max = 256,
        .commands_max = 512,
        .text_bytes_max = 16 * 1024,
        .state_keep_frames = 0,
    });
    defer ctx.destroy(testing.allocator);
    var s: Scene = .{};
    var events_empty: ymui.EventList = .empty;
    for (0..6) |f| {
        try ymui.begin(ctx, .{
            .metrics = r.frame_metrics,
            .measure = .of(&r),
            .events = &events_empty,
            .now_ms = 1000 + @as(u64, @intCast(f)) * 16,
            .support_hover = true,
        });
        try s.step(ctx, 0);
        _ = try ymui.end(ctx);
    }
    const st = ctx.subtree_cache_stats();
    try testing.expect(st.hits >= 16);
    try testing.expectEqual(@as(u32, 4), ctx.store.count());
}
