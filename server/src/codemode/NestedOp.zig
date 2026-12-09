//! Private transcript counters. No operation field can hold script or result text.
const std = @import("std");
const catalog = @import("catalog.zig");

pub const COUNT_MAX = 64;

tool: Tool,
outcome: enum(u8) { ok, failed, refused, interrupted },
duration_ms: u64,
bytes_in: u64,
bytes_out: u64,

pub const Tool = union(enum) {
    builtin: @import("../harness/catalog.zig").Kind,
    helper: @import("helpers.zig").Helper,
    subagent: @import("../subagent/tools.zig").Name,
    native: enum { skill, lsp, git_state, test_run, checkpoint, rewind },
    scout,
    mcp,
    other,

    pub fn from_call(target: catalog.CallName) Tool {
        return switch (target) {
            .builtin => |kind| .{ .builtin = kind },
            .scout => .scout,
            .mcp => .mcp,
            .other => |spelling| classify: {
                inline for (.{ .helper, .subagent, .native }) |tag| {
                    const T = @FieldType(Tool, @tagName(tag));
                    if (std.meta.stringToEnum(T, spelling)) |known|
                        break :classify @unionInit(Tool, @tagName(tag), known);
                }
                break :classify .other;
            },
        };
    }

    pub fn name(tool: Tool) []const u8 {
        return switch (tool) {
            inline .builtin, .helper, .subagent, .native => |named| @tagName(named),
            .scout, .mcp, .other => @tagName(tool),
        };
    }
};
