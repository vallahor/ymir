//! The native agent's tools seam over the harness: the catalog's schemas, its lanes (D11) and
//! its calls, with a call that a cancel reached ending as "interrupted".

const std = @import("std");
const catalog = @import("catalog.zig");
const Harness = @import("harness.zig").Harness;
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

fn lane(_: *anyopaque, name: []const u8) tools_module.Lane {
    const kind = catalog.kind_of(name) orelse return .read;
    return catalog.lane_of(kind);
}

fn run(context: *anyopaque, arena: std.mem.Allocator, call: tools_module.Call, stop: *const std.atomic.Value(bool)) tools_module.Result {
    const harness: *Harness = @ptrCast(@alignCast(context));
    const kind = catalog.kind_of(call.name) orelse return .{ .text = "no such tool", .is_error = true };
    const result = harness.run(arena, kind, call.args_json, false, stop);
    return .{ .text = result.text, .is_error = result.failed };
}
