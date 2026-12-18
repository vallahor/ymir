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
        const same_shape = std.meta.activeTag(x.kind) == std.meta.activeTag(y.kind) and
            std.meta.eql(x.box, y.box) and x.z == y.z;
        const same_data = same_user_data(frame_a, frame_b, x, y);
        if (same_shape and same_data) continue;
        var path_buffer: [48]u8 = undefined;
        const path = std.mem.print(&path_buffer, "command[{d}]", .{index}) catch "command";
        const expected: diagnostics.Value = .{ .text = @tagName(x.kind) };
        diag.mismatch(path, .commands, expected, .{ .text = @tagName(y.kind) });
        if (same_shape) {
            diag.mismatch(path, .commands, .{ .text = "user data" }, .{ .text = "other" });
        }
        return error.OracleMismatch;
    }
}

fn same_user_data(fa: *const Frame, fb: *const Frame, x: *const Command, y: *const Command) bool {
    const da = fa.user_data(x);
    const db = fb.user_data(y);
    if (da == null or db == null) return da == null and db == null;
    const p = da.?;
    const q = db.?;
    return p.id == q.id and p.parent == q.parent and p.semantic == q.semantic and
        @as(u8, @bitCast(p.semantic_state)) == @as(u8, @bitCast(q.semantic_state)) and
        std.mem.eql(u8, fa.bytes(p.label), fb.bytes(q.label)) and
        std.mem.eql(u8, fa.bytes(p.value), fb.bytes(q.value)) and
        std.mem.eql(u8, fa.bytes(p.tag), fb.bytes(q.tag));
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
        if (x.id == y.id) continue;
        diag.mismatch("tabs", .tab_stops, .{ .integer = @intCast(index) }, .{ .text = "other id" });
        return error.OracleMismatch;
    }
    if (a.focus != b.focus) {
        diag.mismatch("focus", .focused, .{ .text = "same focus" }, .{ .text = "other focus" });
        return error.OracleMismatch;
    }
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
        if (!std.meta.eql(x.rect, y.rect)) {
            diag.mismatch(path, .a11y, .{ .rect = x.rect }, .{ .rect = y.rect });
            return error.OracleMismatch;
        }
    }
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
