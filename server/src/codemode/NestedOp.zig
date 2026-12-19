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
    /// Whether this tool represents an action beyond read-only exploration (edit, write, run,
    /// verification, delegation, user prompt, or state mutation) and thus resets a read-only streak.
    pub fn breaks_read_streak(tool: Tool) bool {
        return switch (tool) {
            .builtin => |kind| switch (kind) {
                .edit, .write, .bash, .powershell => true,
                .read, .grep, .find, .ls => false,
            },
            .helper => |h| switch (h) {
                .fmt,
                .check,
                .tests,
                .gate,
                .wait_for,
                .remove,
                .headless,
                .lesson,
                .wait,
                .subagent,
                .agent,
                .subagent_cancel,
                .subagent_wait,
                .subagent_handoff,
                .subagent_cleanup,
                .msg,
                .claim,
                .decision,
                .done,
                .ask_user,
                .backlog,
                .branch,
                .request,
                .workflow,
                .commitment,
                .plan,
                => true,
                .pick,
                .lines,
                .signature,
                .contract,
                .steps,
                .procs,
                .disk,
                .stacks,
                .git,
                .search,
                .lessons,
                .outcome,
                .subagent_list,
                .subagent_status,
                .files,
                .symbols,
                .changes,
                .me,
                .parent,
                .siblings,
                .db,
                .transcript,
                => false,
            },
            .subagent => |s| switch (s) {
                .subagent,
                .plan,
                .msg,
                .wait,
                .agent,
                .handoff,
                .approval,
                .claim,
                .decisions,
                .ask_user,
                .lesson_store,
                .coord,
                .workflow,
                => true,
                .query,
                .changes,
                .db_query,
                .search_index,
                .proc_stack,
                .read_link,
                => false,
            },
            .native => |n| switch (n) {
                .test_run => true,
                .skill, .git_state => false,
            },
            .mcp => true,
            .other => false,
        };
    }
};
