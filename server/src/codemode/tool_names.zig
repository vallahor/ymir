//! Leaf enum and call-name types shared across harness, codemode, subagent, providers, and syntax.
//! Kept free of runtime imports so leaf test roots compile without pulling agent/runner/host.

const std = @import("std");

/// The harness tools, in catalog order.
pub const BuiltinKind = enum(u8) { read, write, edit, bash, grep, find, ls, powershell };

pub fn kind_of(name: []const u8) ?BuiltinKind {
    return std.meta.stringToEnum(BuiltinKind, name);
}

pub const CallName = union(enum) {
    builtin: BuiltinKind,
    mcp: []const u8,
    other: []const u8,

    pub fn decode(text: []const u8) CallName {
        if (kind_of(text)) |kind| return .{ .builtin = kind };
        if (std.mem.startsWith(u8, text, "mcp__")) return .{ .mcp = text };
        return .{ .other = text };
    }

    pub fn spelling(name: CallName) []const u8 {
        return switch (name) {
            .builtin => |kind| @tagName(kind),
            .mcp, .other => |open_name| open_name,
        };
    }

    /// The name a script calls the tool by, for text the model reads: a script runs the shell
    /// tools as `run{}`. Comparisons and records keep `spelling`.
    pub fn shown(name: CallName) []const u8 {
        return switch (name) {
            .builtin => |kind| switch (kind) {
                .bash, .powershell => "run",
                .read, .write, .edit, .grep, .find, .ls => @tagName(kind),
            },
            .mcp, .other => |open_name| open_name,
        };
    }

    pub fn is_patch(name: CallName) bool {
        return switch (name) {
            .builtin => |kind| switch (kind) {
                .edit, .write => true,
                .read, .bash, .powershell, .grep, .find, .ls => false,
            },
            .mcp, .other => false,
        };
    }
};

pub const NestedStatus = enum { ok, @"error" };

pub const Helper = enum {
    // data
    pick,
    lines,
    fmt,
    signature,
    contract,
    // processes and checks
    check,
    tests,
    gate,
    steps,
    wait_for,
    procs,
    disk,
    remove,
    headless,
    stacks,
    // the repository and the project's knowledge
    git,
    search,
    lessons,
    lesson,
    // flow
    outcome,
    // coordination (the Coordination interface)
    wait,
    subagent,
    agent,
    subagent_list,
    subagent_status,
    subagent_cancel,
    subagent_wait,
    subagent_handoff,
    subagent_cleanup,
    msg,
    query,
    files,
    symbols,
    changes,
    me,
    parent,
    siblings,
    db,
    transcript,
    claim,
    decision,
    done,
    ask_user,
    backlog,
    branch,
    request,
    workflow,
    commitment,
    plan,
};

pub const SubagentName = enum {
    subagent,
    plan,
    msg,
    wait,
    agent,
    query,
    changes,
    handoff,
    approval,
    claim,
    decisions,
    ask_user,
    db_query,
    search_index,
    lesson_store,
    proc_stack,
    coord,
    read_link,
    workflow,
};

/// The tool name of codemode as exposed to the model and transcripts.
pub const CODEMODE_NAME = "codemode";

/// The result text of a call that a cancel stopped while it ran.
pub const INTERRUPTED = "interrupted";

/// The scheduling lane of a tool call in a native agent batch.
pub const Lane = enum {
    /// Native reads wait only for earlier writes or edits.
    read,
    /// Writes and edits: one at a time, in call order, inside a write batch.
    write,
    /// Shell commands: one at a time, in call order.
    bash,
};
