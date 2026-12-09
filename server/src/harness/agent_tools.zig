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

fn schemas(context: *anyopaque) []const types.ToolSchema {
    const harness: *Harness = @ptrCast(@alignCast(context));
    return catalog.schemas_for(harness.powershell_version());
}

fn lane(_: *anyopaque, kind: catalog.Kind) tools_module.Lane {
    return catalog.lane_of(kind);
}

/// A call of a name the harness does not know: Ymir's own tools (msg, plan, subagent...) run
/// only inside codemode, so the text names that way.
fn unknown_tool(arena: std.mem.Allocator, name: []const u8) tools_module.Result {
    const prefix = "mcp__ymir__";
    const shown = if (std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name;
    const text = arena.print(
        "no tool \"{s}\"; Ymir tools (msg, plan, subagent...) run inside codemode as " ++
            "bare globals (NAME{{...}})",
        .{shown},
    ) catch return .{ .text = "no such tool", .is_error = true };
    return .{ .text = text, .is_error = true };
}

fn run(
    context: *anyopaque,
    arena: std.mem.Allocator,
    call: tools_module.Call,
    stop: *const std.atomic.Value(bool),
) tools_module.Result {
    const harness: *Harness = @ptrCast(@alignCast(context));
    const kind = catalog.kind_of(call.name) orelse return unknown_tool(arena, call.name);
    if (!harness.has_tool(kind)) return unknown_tool(arena, call.name);
    // A native tool item shows the command facts or the file patch.
    const structured = switch (kind) {
        .bash, .powershell, .write, .edit => true,
        .read, .grep, .find, .ls => false,
    };
    const result = if (call.mention_source_left) |source_left| result: {
        std.debug.assert(kind == .read);
        break :result harness.run_mention(arena, call.args_json, source_left, stop);
    } else harness.run_with(arena, kind, call.args_json, .{
        .structured = structured,
        .parent_call_id = call.id,
        .status = call.status,
        .write_target = call.write_target,
        .bound_mode = call.bound_mode,
    }, stop, .direct);
    // An image refusal keeps its details: the agent sends the image to a model that takes one.
    // A read item shows only the details its result names for the wire (an incomplete search).
    const shown = structured or kind == .grep or kind == .find or result.image;
    const details = if (shown) result.details_json else result.wire_details;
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
