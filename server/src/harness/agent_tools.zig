//! The native agent's tools seam over the harness: the catalog's schemas, its lanes (D11) and
//! its calls, with a call that a cancel reached ending as "interrupted".

const std = @import("std");
const catalog = @import("catalog.zig");
const Harness = @import("harness.zig");
const types = @import("../providers/types.zig");
const tools_module = @import("../agent/tools.zig");
const Tools = tools_module.Tools;

pub fn of(harness: *Harness) Tools {
    return .{ .context = harness, .vtable = &VTABLE };
}

const VTABLE: Tools.VTable = .{ .schemas = schemas, .lane = lane, .run = run };

fn schemas(_: *anyopaque) []const types.ToolSchema {
    return &catalog.SCHEMAS;
}

fn lane(_: *anyopaque, kind: catalog.Kind) tools_module.Lane {
    return catalog.lane_of(kind);
}

fn run(
    context: *anyopaque,
    arena: std.mem.Allocator,
    call: tools_module.Call,
    stop: *const std.atomic.Value(bool),
) tools_module.Result {
    const harness: *Harness = @ptrCast(@alignCast(context));
    const kind = catalog.kind_of(
        call.name,
    ) orelse return .{ .text = "no such tool", .is_error = true };
    // A write and an edit give their details: the call's tool item shows their patch.
    const structured = switch (kind) {
        .write, .edit => true,
        .read, .bash, .grep, .find, .ls => false,
    };
    const result = if (call.mention_source_left) |source_left| result: {
        std.debug.assert(kind == .read);
        break :result harness.run_mention(arena, call.args_json, source_left, stop);
    } else harness.run(arena, kind, call.args_json, structured, stop, .direct);
    const details = if (structured) result.details_json else "";
    if (result.nav.len == 0) {
        return .{ .text = result.text, .is_error = result.failed, .details = details };
    }
    // Without memory for the navigation line, the text goes without it.
    const text = std.mem.concat(
        arena,
        u8,
        &.{ std.mem.trimEnd(u8, result.text, "\n"), "\n", result.nav },
    ) catch result.text;
    return .{ .text = text, .is_error = result.failed, .details = details };
}
