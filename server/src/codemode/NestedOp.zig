//! Private transcript counters. No operation field can hold script or result text.
const std = @import("std");
const tool_names = @import("tool_names.zig");

pub const COUNT_MAX = 64;

tool: Tool,
outcome: enum(u8) { ok, failed, refused, interrupted },
duration_ms: u64,
bytes_in: u64,
bytes_out: u64,

pub const Tool = union(enum) {
    builtin: tool_names.BuiltinKind,
    helper: tool_names.Helper,
    subagent: tool_names.SubagentName,
    native: enum { skill, git_state, test_run },
    mcp,
    other,

    pub fn from_call(target: tool_names.CallName) Tool {
        return switch (target) {
            .builtin => |kind| .{ .builtin = kind },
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
            .mcp, .other => @tagName(tool),
        };
    }
};
