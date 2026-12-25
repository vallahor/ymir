//! One check for every route. Every route (a direct tool call, a nested codemode call, a
//! helper, an MCP or plugin tool, ymir's own actions for the agent) calls `check` before the
//! tool runs. The call becomes its actions first; a tool without an actions entry is denied,
//! so a new tool cannot ship without a decision. The call's decision is the strongest of its
//! actions: one deny or ask is enough, and allow needs every action allowed.

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const layers = @import("layers.zig");
const sandbox_level = @import("../sandbox/level.zig");
const bash = @import("bash.zig");
const shell_hygiene = @import("shell_hygiene.zig");
const platform_paths = @import("../platform/paths.zig");
const inline_code = @import("inline_code.zig");
const audit = @import("audit.zig");
const rules = @import("rules.zig");
const Document = @import("../wire/document.zig");
const Index = @import("../wire/document.zig").Index;
const plugin_registry = @import("../plugin/registry.zig");
const run_module = @import("../subagent/run.zig");
const write_target = @import("../platform/write_target.zig");
const git_ops = @import("../git/ops.zig");
pub const Action = action.Action;
pub const Decision = action.Decision;
pub const Policy = layers.Policy;
pub const Verdict = layers.Verdict;

pub const Error = std.mem.Allocator.Error;

/// The most actions of one call.
pub const CALL_ACTIONS_MAX: u32 = bash.ACTIONS_MAX + 8;

pub const Call = struct {
    tool: []const u8,
    /// The arguments as a JSON object.
    args: []const u8,
    id: []const u8 = "",
    /// The caller's model and the run rows that the coordination actions read.
    runs: Runs = .{},
    /// A codemode helper's call: an `action` field does not pick a native tool's action, as
    /// the helper that runs ignores it.
    helper: bool = false,
};

/// A run row as a coordination action reads it.
pub const RunFacts = struct {
    /// The run's own id: a child's name resolves to it.
    id: []const u8,
    role: run_module.Role,
    /// Empty: the run has no model of its own.
    model: []const u8,
    worktree: bool,
    state: run_module.State,
    /// Run is sleeping with `wait_kind == .paused`.
    paused: bool = false,
    /// The caller started the run.
    child: bool,
};

/// What the coordination actions read beside the call, as the tools read it: the caller's
/// model (a start without a model runs on it), the worktree default of a start, and the run
/// rows (a resume runs on the run's own agent, model and worktree). The default has no caller
/// model, no worktree default and no rows.
pub const Runs = struct {
    context: ?*anyopaque = null,
    vtable: ?*const VTable = null,

    pub const VTable = struct {
        /// `provider/id`; empty: none, the host's default.
        caller_model: *const fn (context: ?*anyopaque, arena: std.mem.Allocator) Error![]const u8,
        /// A start in the caller's folder gets a worktree when the call gives none.
        worktree_default: *const fn (context: ?*anyopaque, arena: std.mem.Allocator) Error!bool,
        /// Run `name`: an id, or the name of the caller's child. Null: no such run, or the
        /// rows did not read (the tool then finds no run either).
        run: *const fn (
            context: ?*anyopaque,
            arena: std.mem.Allocator,
            name: []const u8,
        ) Error!?RunFacts,
    };

    fn caller_model(runs: Runs, arena: std.mem.Allocator) Error![]const u8 {
        const vtable = runs.vtable orelse return "";
        return vtable.caller_model(runs.context, arena);
    }

    fn worktree_default(runs: Runs, arena: std.mem.Allocator) Error!bool {
        const vtable = runs.vtable orelse return false;
        return vtable.worktree_default(runs.context, arena);
    }

    fn run(runs: Runs, arena: std.mem.Allocator, name: []const u8) Error!?RunFacts {
        if (name.len == 0) return null;
        const vtable = runs.vtable orelse return null;
        return vtable.run(runs.context, arena, name);
    }
};

/// Who makes the call. A subagent cannot ask the user yet: its ask is a deny with the rule's
/// reason (until approvals go up the chain).
pub const Session = enum { main, subagent };

/// The real path of a path: symlinks resolved, so a link cannot lead out of a check. With
/// `io`, the file system's real path (the gate's); else `real_path` (a test's own); else the
/// lexical path.
pub const Resolver = struct {
    io: ?std.Io = null,
    context: ?*anyopaque = null,
    real_path: ?*const fn (context: ?*anyopaque, arena: std.mem
        .Allocator, path: []const u8) Error![]const u8 = null,

    fn resolve(resolver: Resolver, arena: std.mem.Allocator, path: []const u8) Error![]const u8 {
        if (resolver.io) |io| return bash.real_path(arena, io, path);
        const real_path = resolver.real_path orelse return path;
        return real_path(resolver.context, arena, path);
    }
};

/// The asked actions that the user allowed for the session or the project (the
/// `policy_grants` that an `allow_session` or `allow_project` answer writes). A grant turns
/// only an ask into allow, never a deny. The default has no grant. A test passes its own.
pub const Grants = struct {
    context: ?*const anyopaque = null,
    granted_fn: ?*const fn (context: ?*const anyopaque, item: Action) bool = null,

    pub fn granted(grants: Grants, item: Action) bool {
        const granted_fn = grants.granted_fn orelse return false;
        return granted_fn(grants.context, item);
    }
};

/// The most grants of one list that are read.
pub const GRANTS_MAX: u32 = 4096;

/// A grant list in the form of `policy_grants`: each entry is the exact `<kind> <target>`.
pub const GrantList = struct {
    items: []const []const u8,

    /// The seam of the list; valid while the list lives.
    pub fn grants(list: *const GrantList) Grants {
        return .{ .context = list, .granted_fn = granted };
    }

    fn granted(context: ?*const anyopaque, item: Action) bool {
        const list: *const GrantList = @ptrCast(@alignCast(context.?));
        const kind = action.kind_word(item.kind);
        const count = @min(list.items.len, GRANTS_MAX);
        for (list.items[0..count]) |entry| {
            if (entry.len != kind.len + 1 + item.target.len) continue;
            if (!std.mem.startsWith(u8, entry, kind)) continue;
            if (entry[kind.len] != ' ') continue;
            if (std.mem.eql(u8, entry[kind.len + 1 ..], item.target)) return true;
        }
        return false;
    }
};

pub const Outcome = struct {
    decision: Decision,
    /// The verdict that decides: the strongest, of those the longest rule.
    verdict: Verdict,
    /// The action that the verdict is about; empty target when the call has no action.
    subject: Action = .{ .kind = .exec, .target = "" },
    /// The text the model gets on a deny, or the card's question on an ask; empty on allow.
    text: []const u8 = "",
    actions: []const Action = &.{},
    /// The verdict of each action, in the order of `actions`; a granted ask is an allow.
    verdicts: []const Verdict = &.{},
    /// Bound write handle when `check_bound` / `check_call_bound` admitted a native write.
    write_target: ?write_target.WriteTarget = null,
};

/// How the check turns a call of a named tool into actions. MCP and plugin tools are an open
/// set: they are not in `TOOL_CLASSES`.
const ToolClass = enum {
    /// No action of its own: pure helpers, runners whose commands go through bash (`tests{}`,
    /// `steps{}`), so `exec` covers them there, and `codemode`, whose nested calls each pass
    /// this check.
    free,
    read,
    write,
    bash,
    powershell,
    git,
    /// `git_op`: native `git{args}` call (argv in `args`; a typed verb in `verb`).
    git_op,
    /// `msg`: the verb is the `action` argument; without one, the codemode helper
    /// `msg{to?, text, call?, reply?}`.
    msg,
    /// `plan`: the verb is the `action` argument; without one, the codemode helper
    /// `plan{title, steps}`, `plan{step, ...}` or `plan{}`.
    plan,
    /// The other plan tools: one verb each (`PLAN_VERBS`).
    plan_verb,
    /// `subagent.cancel{id}`: sends a signal to a subagent run.
    subagent_cancel,
    /// `subagent.handoff{id, model?, effort?, limit?, give?, restart?}`: read packet or
    /// mutate lifetime (`restart`, or `model` on an ended run, spawns).
    subagent_handoff,
    /// `subagent.cleanup{ids?|filters?, dry?, expect?, discard?}`: worktree and branch
    /// housekeeping (`dry=true` reads; non-dry removes worktrees and branches).
    subagent_cleanup,
    /// `subagent`: start a subagent run.
    start,
    /// Native `agent` tool (`orchestrator`, `oracle`, `summarize`, `status`).
    agent,
    /// `http{}`: one net action, the host of its `url` (lowercase, decoded).
    http,
    /// `workflow`: the verb is the `action` argument (the helpers `workflow.start`, `.run`,
    /// `.resume` and `.patch` give it too). Each verb spawns a workflow run: a start or a run
    /// (an inline one too) spawns a new one, a resume or a patch runs one again (C18).
    workflow,
    /// Native filesystem mutation helpers (`mv`, `cp`, `mkdir`, `rm`, `fs_write`):
    /// enforce full file.write policy rules and locks without single-file `keep_handle`
    /// directory/broken-symlink refusals.
    fs_write,
};

/// The `action` words of the msg tool that send; the others read or answer.
const MsgVerb = enum { send, call, progress, forward };
/// The `action` words of the plan tool that change the plan; `show`/`list` read.
const PlanVerb = enum { create, step, entry, decide, drop };
/// The argument words that change a plan verb: a step `state` and an entry `kind`.
const PlanWord = enum { done, review };
/// The `action` words of the workflow tool; each one spawns.
const WorkflowVerb = enum { start, run, @"resume", patch };
const PLAN_VERBS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "decide", "decide" }, .{ "decision", "decide" }, .{ "done", "done" },
});

/// Whether `tool` runs shell commands (its class is bash).
pub fn is_bash(tool: []const u8) bool {
    return TOOL_CLASSES.get(tool) == .bash;
}

const TOOL_CLASSES = std.StaticStringMap(ToolClass).initComptime(.{
    .{ "ask_user", .free },
    .{ "skill", .free },
    .{ "db_query", .free },
    .{ "lesson_store", .free },
    .{ "lesson", .free },
    .{ "lessons", .free },
    .{ "search_index", .free },
    .{ "claim", .free },
    .{ "store", .free },
    .{ "load", .free },
    .{ "pick", .free },
    .{ "json", .free },
    .{ "fmt", .free },
    .{ "text", .free },
    .{ "tests", .free },
    .{ "gate", .free },
    .{ "steps", .free },
    .{ "headless", .free },
    .{ "test_run", .free },
    .{ "query", .free },
    // The outline receiver admits every candidate through the search read scope.
    .{ "code_outline", .free },
    // The checker asks the gate for each path, command and formatter write.
    .{ "check", .free },
    .{ "transcript", .free },
    .{ "wait", .free },
    .{ "wait_for", .free },
    .{ "procs", .free },
    .{ "me", .free },
    .{ "parent", .free },
    .{ "siblings", .free },
    .{ "checkpoint", .free },
    .{ "rewind", .free },
    .{ "decisions", .free },
    .{ "codemode", .free },
    .{ "read", .read },
    .{ "grep", .read },
    .{ "find", .read },
    .{ "ls", .read },
    .{ "scout", .read },
    .{ "search", .read },
    .{ "write", .write },
    .{ "edit", .write },
    .{ "fs_write", .fs_write },
    .{ "mv", .fs_write },
    .{ "cp", .fs_write },
    .{ "mkdir", .fs_write },
    .{ "rm", .fs_write },
    .{ "powershell", .powershell },
    .{ "bash", .bash },
    .{ "git", .git },
    .{ "git_state", .git },
    .{ "git_op", .git_op },
    .{ "msg", .msg },
    .{ "plan", .plan },
    .{ "decide", .plan_verb },
    .{ "done", .plan_verb },
    .{ "decision", .plan_verb },
    .{ "subagent", .start },
    .{ "subagent_cancel", .subagent_cancel },
    .{ "subagent_handoff", .subagent_handoff },
    .{ "subagent_cleanup", .subagent_cleanup },
    .{ "agent", .agent },
    .{ "approval", .free },
    .{ "proc_stack", .free },
    .{ "reload_settings", .free },
    .{ "read_link", .free },
    .{ "workflow", .workflow },
    .{ "http", .http },
});

/// The actions of a call; or why the call is refused before any rule (an unknown tool,
/// arguments that are not an object, a hard lock of the bash parse).
pub const Actions = struct {
    actions: []const Action = &.{},
    refusal: ?Refusal = null,
    write_target: ?write_target.WriteTarget = null,
    needs_handle: bool = false,
    target_is_dir: bool = false,
};

const UNRESOLVED_LINK_LOCK: Refusal = .{
    .rule = "symlink",
    .why = "cannot resolve link target (link loop or too many links)",
    .lock = true,
    .unseen = "cannot resolve link target (link loop or too many links)",
};

const CANNOT_BIND_LOCK: Refusal = .{
    .rule = "write_target",
    .why = "cannot bind write target to its parent folder",
    .lock = true,
    .unseen = "cannot bind write target to its parent folder",
};

const BAD_PATH_REFUSAL: Refusal = .{
    .rule = "path",
    .why = "invalid file path",
};

const PATH_TOO_DEEP_REFUSAL: Refusal = .{
    .rule = "path",
    .why = "file path is too long or too deep",
};

const IS_DIR_REFUSAL: Refusal = .{
    .rule = "path",
    .why = "target path is a folder, not a file",
};

/// `lock`: a hard lock of the bash parse; its deny text is the hard-lock text with `why`.
pub const Refusal = struct {
    rule: []const u8,
    why: []const u8,
    lock: bool = false,
    /// Why the check could not see every action of the call; null: it saw all. Sandbox level
    /// off keeps such a refusal, with this text: the user's rules cannot decide unseen actions.
    unseen: ?[]const u8 = null,
    /// Closed shell-boundary reason when a runtime shadow attempt caused the refusal.
    shadow_reason: ?shell_hygiene.ShadowReason = null,
};

/// The refusal that holds at the floor locks `locks`: with none (sandbox level off) a hard
/// lock goes, unless the check could not see the whole call; any other refusal stays.
fn refusal_at(refusal: Refusal, locks: sandbox_level.FloorLocks) ?Refusal {
    if (locks.count() > 0 or !refusal.lock) return refusal;
    const why = refusal.unseen orelse return null;
    return .{
        .rule = refusal.rule,
        .why = why,
        .lock = true,
        .unseen = why,
        .shadow_reason = refusal.shadow_reason,
    };
}
const ROOT: Index = @fromBackingInt(0);

fn string_member(document: *const Document, name: []const u8) ?[]const u8 {
    return string_in(document, ROOT, name);
}

fn string_in(document: *const Document, object: Index, name: []const u8) ?[]const u8 {
    const value = document.find(object, name) orelse return null;
    if (document.tag(value) != .string) return null;
    return document.string(value);
}

/// True only for a JSON `true`.
fn true_in(document: *const Document, object: Index, name: []const u8) bool {
    const value = document.find(object, name) orelse return false;
    return document.tag(value) == .true;
}

/// The text; null when it is empty or absent.
fn given(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

/// Policy actions and hard locks for a `git_op` call (a typed verb, or the argv of `git{args}`).
/// Matches `policy/bash.zig`'s `git_action` and `git_lock` semantics 1-to-1.
fn git_op_actions(
    arena: std.mem.Allocator,
    policy: *const Policy,
    document: *const Document,
    out: *std.ArrayList(Action),
) Error!Actions {
    const raw_verb = given(string_member(document, "verb")) orelse {
        if (document.find(ROOT, "args")) |args_node| {
            return git_args_actions(arena, policy, document, args_node, out);
        }
        return .{ .refusal = .{
            .rule = "arguments",
            .why = "git_op requires a known verb",
        } };
    };
    const verb = std.meta.stringToEnum(git_ops.Verb, raw_verb) orelse return .{ .refusal = .{
        .rule = "arguments",
        .why = try arena.print("git_op: unknown verb \"{s}\"", .{raw_verb}),
    } };
    var path_list: std.ArrayList([]const u8) = .empty;
    if (document.find(ROOT, "paths")) |paths_node| switch (document.tag(paths_node)) {
        .string => try path_list.append(arena, document.string(paths_node)),
        .array => {
            const count = @min(document.len(paths_node), CALL_ACTIONS_MAX);
            for (0..count) |i| {
                const elem = document.element(paths_node, @intCast(i));
                if (document.tag(elem) == .string) {
                    try path_list.append(arena, document.string(elem));
                }
            }
        },
        else => {},
    };
    var flag_list: std.ArrayList([]const u8) = .empty;
    if (document.find(ROOT, "flags")) |flags_node| switch (document.tag(flags_node)) {
        .string => try flag_list.append(arena, document.string(flags_node)),
        .array => {
            const count = @min(document.len(flags_node), CALL_ACTIONS_MAX);
            for (0..count) |i| {
                const elem = document.element(flags_node, @intCast(i));
                if (document.tag(elem) == .string) {
                    try flag_list.append(arena, document.string(elem));
                }
            }
        },
        else => {},
    };
    const spec = git_ops.classify_policy(.{
        .verb = verb,
        .mode = string_member(document, "mode") orelse "",
        .action = string_member(document, "action") orelse "",
        .name = string_member(document, "name") orelse "",
        .paths = path_list.items,
        .source = string_member(document, "source") orelse "",
        .destination = string_member(document, "destination") orelse "",
        .staged = true_in(document, ROOT, "staged"),
        .worktree = true_in(document, ROOT, "worktree"),
        .refspec = string_member(document, "refspec") orelse "",
        .no_verify = true_in(document, ROOT, "no_verify"),
        .flags = flag_list.items,
    });
    try out.append(arena, .{ .kind = .exec, .target = spec.exec_target });
    if (spec.git_target) |target| {
        try out.append(arena, .{ .kind = .git, .target = target });
    }
    const refusal: ?Refusal = if (spec.hard_lock) |why|
        refusal_at(.{ .rule = "hard lock", .why = why, .lock = true }, policy.floor_locks)
    else
        null;
    return .{ .actions = out.items, .refusal = refusal };
}

/// Policy actions and hard locks for a `git_op` call with an argv (`git{args={...}}`): the
/// class that `git_ops.classify_args` gives the whole argv. An argv that it refuses, or that
/// is not a list of strings within its limit, is refused here.
fn git_args_actions(
    arena: std.mem.Allocator,
    policy: *const Policy,
    document: *const Document,
    args_node: Document.Index,
    out: *std.ArrayList(Action),
) Error!Actions {
    const not_a_list: Actions = .{ .refusal = .{
        .rule = "arguments",
        .why = "git_op: args is a list of strings, the git subcommand first",
    } };
    if (document.tag(args_node) != .array) return not_a_list;
    const count = document.len(args_node);
    // Every item counts for the class: a cut list is refused, not classified.
    if (count > git_ops.ARGS_MAX) return not_a_list;
    const argv = try arena.alloc([]const u8, count);
    for (argv, 0..) |*slot, i| {
        const elem = document.element(args_node, @intCast(i));
        if (document.tag(elem) != .string) return not_a_list;
        slot.* = document.string(elem);
    }
    const spec = switch (try git_ops.classify_args(arena, argv)) {
        .ok => |class| class.policy,
        .err => |why| return .{ .refusal = .{ .rule = "arguments", .why = why } },
    };
    try out.append(arena, .{ .kind = .exec, .target = spec.exec_target });
    if (spec.git_target) |target| {
        try out.append(arena, .{ .kind = .git, .target = target });
    }
    const refusal: ?Refusal = if (spec.hard_lock) |why|
        refusal_at(.{ .rule = "hard lock", .why = why, .lock = true }, policy.floor_locks)
    else
        null;
    return .{ .actions = out.items, .refusal = refusal };
}

/// The git sub-command of a git_state call, as the tool runs it: `show`, `blame`, `status`
/// for an audit, `log`, else `diff`.
fn git_command(document: *const Document) []const u8 {
    if (given(string_member(document, "show")) != null) return "git show";
    if (document.find(ROOT, "blame") != null) return "git blame";
    if (true_in(document, ROOT, "audit")) return "git status";
    if (document.find(ROOT, "log")) |log| switch (document.tag(log)) {
        .integer, .float => if (document.number(log) >= 1) return "git log",
        .null, .false, .true, .string, .array, .object => {},
    };
    return "git diff";
}

/// The actions of a coordination call (`verb`: a native tool's `action`; null: a codemode
/// helper or a coord verb, which run without one): a start, a resume and a consult a spawn, a
/// cancel a signal, a msg one msg per recipient (and the spawn of the resume of an ended child
/// it wakes), the plan verbs a plan. Reads, waits and replies make none.
fn coordination_actions(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    document: *const Document,
    class: ToolClass,
    verb: ?[]const u8,
    out: *std.ArrayList(Action),
) Error!void {
    const runs = call.runs;
    switch (class) {
        .agent => {
            const subagent_module = @import("../subagent/subagent.zig");
            const action_word = given(trimmed(string_member(document, "action"))) orelse return;
            const agent_action = subagent_module.AgentAction.parse(action_word) catch return;
            switch (agent_action) {
                .status => {},
            }
        },
        .start => {
            // As a consultant's consult: the tool refuses a consultant's start.
            if (policy.role == .consultant) return;
            try start_spawn(arena, out, runs, call.tool, document, ROOT);
        },
        .subagent_cancel => {
            const id = string_member(document, "id") orelse "";
            try out.append(arena, .{ .kind = .signal, .target = id });
        },
        .subagent_handoff => {
            const id = trimmed(string_member(document, "id")) orelse "";
            const restart = if (document.find(ROOT, "restart")) |node| switch (document.tag(node)) {
                .true => true,
                .string => document.string(node).len > 0,
                else => false,
            } else false;
            const model = given(trimmed(string_member(document, "model")));
            if (restart) {
                try run_spawn(arena, out, runs, try runs.run(arena, id), model orelse "");
            } else if (model) |new_model| {
                // An ended run's next start runs on the new model; a live run's switch
                // starts nothing.
                const found = try runs.run(arena, id) orelse return;
                if (found.state.live()) return;
                try run_spawn(arena, out, runs, found, new_model);
            }
        },
        .subagent_cleanup => {
            // dry=true only previews and deletes nothing.
            if (true_in(document, ROOT, "dry")) return;
            try out.append(arena, .{ .kind = .git, .target = "worktree.remove" });
            try out.append(arena, .{ .kind = .git, .target = "branch.delete" });
        },
        .msg => {
            if (verb) |word| {
                _ = std.meta.stringToEnum(MsgVerb, word) orelse return;
                return msg_recipients(arena, document, out);
            }
            // msg{to?, text, call?, reply?}: a reply sends no new message.
            if (document.find(ROOT, "reply") != null) return;
            try msg_recipients(arena, document, out);
            if (true_in(document, ROOT, "call")) return;
            // A msg to an ended or paused child of the caller resumes it.
            const found = try runs.run(arena, string_member(document, "to") orelse "") orelse
                return;
            if (!found.child or (found.state.live() and !found.paused)) return;
            try run_spawn(arena, out, runs, found, "");
        },
        .plan => {
            if (verb) |word| {
                const target = switch (std.meta.stringToEnum(PlanVerb, word) orelse return) {
                    .create => "create",
                    .drop => "drop",
                    .step => if (plan_word(document, "state") == .done) "close" else "step",
                    .entry => if (plan_word(document, "kind") == .review) "review" else "step",
                    .decide => "decide",
                };
                return out.append(arena, .{ .kind = .plan, .target = target });
            }
            // plan{title, steps}: create; plan{step}: step/close; plan{}: read.
            if (document.find(ROOT, "title") != null or document.find(ROOT, "steps") != null) {
                try out.append(arena, .{ .kind = .plan, .target = "create" });
            } else if (document.find(ROOT, "step") != null) {
                const target = if (plan_word(document, "state") == .done) "close" else "step";
                try out.append(arena, .{ .kind = .plan, .target = target });
            }
        },
        .plan_verb => {
            const target = PLAN_VERBS.get(call.tool).?;
            try out.append(arena, .{ .kind = .plan, .target = target });
        },
        .workflow => {
            const word = verb orelse string_member(document, "action") orelse return;
            _ = std.meta.stringToEnum(WorkflowVerb, word) orelse return;
            try append_spawn(arena, out, .workflow, try runs.caller_model(arena), false, false);
        },
        .free, .read, .write, .fs_write, .bash, .powershell, .git, .git_op, .http => unreachable,
    }
}

fn trimmed(text: ?[]const u8) ?[]const u8 {
    return std.mem.trim(u8, text orelse return null, " \t\r\n");
}

fn plan_word(document: *const Document, name: []const u8) ?PlanWord {
    return std.meta.stringToEnum(PlanWord, string_member(document, name) orelse return null);
}

/// A msg to each recipient as given: `to`, one or a list; none: the orchestrator (msg's
/// default).
fn msg_recipients(
    arena: std.mem.Allocator,
    document: *const Document,
    out: *std.ArrayList(Action),
) Error!void {
    if (document.find(ROOT, "to")) |to| switch (document.tag(to)) {
        .string => return out.append(arena, .{ .kind = .msg, .target = document.string(to) }),
        .array => if (document.len(to) > 0) {
            for (0..document.len(to)) |position| {
                const item = document.element(to, @intCast(position));
                if (document.tag(item) != .string) continue;
                const name = document.string(item);
                if (name.len == 0) continue;
                if (out.items.len > CALL_ACTIONS_MAX) return;
                try out.append(arena, .{ .kind = .msg, .target = name });
            }
            return;
        },
        .null, .false, .true, .integer, .float, .object => {},
    };
    try out.append(arena, .{ .kind = .msg, .target = "orchestrator" });
}

const SubagentTool = enum { subagent };

fn spawn_role_of(
    tool_name: []const u8,
    document: *const Document,
    object: Index,
) run_module.Role {
    if (std.meta.stringToEnum(SubagentTool, tool_name) != null) {
        const raw = given(string_in(document, object, "role")) orelse return .subagent;
        const sub = run_module.SubagentRole.parse(raw) catch {
            // subagent.orchestrator{} is a subagent start with role orchestrator.
            const role = run_module.Role.parse(raw) catch return .subagent;
            return switch (role) {
                .orchestrator => .orchestrator,
                .main,
                .oracle,
                .subagent,
                .reviewer,
                .specialist,
                .consultant,
                .workflow,
                => .subagent,
            };
        };
        return sub.to_role();
    }
    if (given(string_in(document, object, "of")) != null) return .reviewer;
    if (given(string_in(document, object, "kind"))) |kind_word| {
        const parsed = run_module.TaskKind.parse(kind_word) catch null;
        if (parsed == .review or parsed == .eval or parsed == .summarize) return .reviewer;
    }
    if (document.find(object, "metadata")) |meta| {
        if (document.tag(meta) == .object) {
            if (given(string_in(document, meta, "role"))) |meta_role| {
                if (run_module.Role.parse(meta_role) catch null) |parsed| {
                    if (parsed != .subagent) return parsed;
                }
            }
        }
    }
    if (given(string_in(document, object, "agent"))) |agent_word| {
        if (run_module.Role.parse(agent_word) catch null) |parsed| return parsed;
    }
    return .subagent;
}

/// The spawn of a start, from the object at `object` (the call, or a plan step): the decoded
/// role's policy word, model and worktree (none for a reviewer).
fn start_spawn(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Action),
    runs: Runs,
    tool_name: []const u8,
    document: *const Document,
    object: Index,
) Error!void {
    const role = spawn_role_of(tool_name, document, object);
    const model = given(string_in(document, object, "model")) orelse
        try runs.caller_model(arena);
    const worktree = if (role == .reviewer)
        false
    else if (document.find(object, "worktree")) |value| switch (document.tag(value)) {
        .true => true,
        .false => false,
        .null, .integer, .float, .string, .array, .object => try runs.worktree_default(arena),
    } else try runs.worktree_default(arena);
    // The subagent tools are new: no rule named their starts "subagent".
    const was_subagent = role != .subagent and
        std.meta.stringToEnum(SubagentTool, tool_name) == null;
    try append_spawn(arena, out, role, model, worktree, was_subagent);
}

/// The spawn of a run's resume: the run's own role policy word, model and worktree; `model`,
/// when set, in place of its own. No run: a subagent on the caller's model (the resume then fails).
fn run_spawn(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Action),
    runs: Runs,
    found: ?RunFacts,
    model: []const u8,
) Error!void {
    const run = found orelse {
        const caller_model = given(model) orelse try runs.caller_model(arena);
        return out.append(arena, try spawn_action(arena, "subagent", caller_model, false));
    };
    const run_model = given(model) orelse given(run.model) orelse try runs.caller_model(arena);
    try append_spawn(arena, out, run.role, run_model, run.worktree, run.role == .orchestrator);
}

/// A role's spawn action, plus a `subagent` action when `was_subagent`: before the role split a
/// start without an explicit agent (also with of=, kind=review or a metadata role) and the
/// resume of a orchestrator run were "spawn subagent ...", so an existing `deny spawn subagent *`
/// rule keeps refusing them. The strongest verdict wins.
fn append_spawn(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Action),
    role: run_module.Role,
    model: []const u8,
    worktree: bool,
    was_subagent: bool,
) Error!void {
    const word = role.policy_spawn_word();
    try out.append(arena, try spawn_action(arena, word, model, worktree));
    if (was_subagent) {
        try out.append(arena, try spawn_action(arena, "subagent", model, worktree));
    }
}

fn spawn_action(
    arena: std.mem.Allocator,
    agent: []const u8,
    model: []const u8,
    worktree: bool,
) Error!Action {
    return .{ .kind = .spawn, .target = try arena.print(
        "{s} model={s} worktree={s}",
        .{ agent, model, if (worktree) "yes" else "no" },
    ) };
}

/// Why `policy` stops the start of a child that no tool call names, as the host starts a
/// workflow's children itself; null: it may start. There is no user to ask, so an ask refuses.
pub fn spawn_refusal(
    arena: std.mem.Allocator,
    policy: *const Policy,
    role: run_module.Role,
    model: []const u8,
    worktree: bool,
) Error!?[]const u8 {
    var found: std.ArrayList(Action) = .empty;
    try append_spawn(arena, &found, role, model, worktree, role == .orchestrator);
    for (found.items) |subject| {
        const verdict = policy.decide(subject);
        switch (verdict.decision) {
            .allow => {},
            .deny => return try deny_text(arena, verdict),
            .ask => return try subagent_ask_text(arena, verdict, subject),
        }
    }
    return null;
}

/// A path tool's path as the tools take it: the spaces around it trimmed, `~` the home, and
/// `$HOME` or `$PWD` a folder of that name (only bash expands them).
fn path_target(arena: std.mem.Allocator, policy: *const Policy, path: []const u8) Error![]const u8 {
    return platform_paths.tool_path(arena, policy.roots.workspace, policy.roots.home, path);
}

pub fn actions_of(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    resolver: Resolver,
) Error!Actions {
    return actions_of_bound(arena, policy, call, resolver, false);
}

pub fn actions_of_bound(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    resolver: Resolver,
    keep_handle: bool,
) Error!Actions {
    const tool = call.tool;
    if (std.mem.eql(u8, tool, "coord")) return coord_actions(arena, policy, call);
    // Null: an MCP or a plugin tool, or an unknown tool.
    const class = TOOL_CLASSES.get(tool);
    if (class == .free) return .{};
    var document = Document.parse(
        arena,
        if (call.args.len == 0) "{}" else call.args,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refusal = .{
            .rule = "arguments",
            .why = "the arguments are not JSON",
        } },
    };
    if (document.tag(@fromBackingInt(0)) != .object) {
        return .{ .refusal = .{ .rule = "arguments", .why = "the arguments are not an object" } };
    }
    var out: std.ArrayList(Action) = .empty;
    // The home as the targets are: its real path when the targets are real.
    const home = try resolver.resolve(arena, policy.roots.home);
    const account = if (std.mem.eql(u8, policy.roots.home, policy.roots.account_home))
        home
    else if (policy.roots.account_home.len != 0)
        try resolver.resolve(arena, policy.roots.account_home)
    else
        "";
    const other_home = account.len != 0 and !std.mem.eql(u8, home, account);
    if (class) |known| switch (known) {
        .free => unreachable,
        .read, .write, .fs_write => {
            const kind: action.Kind = if (known == .read) .file_read else .file_write;
            const path = string_member(&document, "path") orelse ".";
            const lexical = try path_target(arena, policy, path);
            var target: []const u8 = "";
            var bound_target: ?write_target.WriteTarget = null;
            var target_is_dir = false;
            var target_handed_off = false;
            defer if (!target_handed_off) {
                if (bound_target) |*bt| if (resolver.io) |io| bt.deinit(io);
            };
            if (kind == .file_write and resolver.io != null) {
                const io = resolver.io.?;
                const resolved = try write_target.resolve(
                    arena,
                    io,
                    lexical,
                    .{ .keep_handle = keep_handle },
                );
                switch (resolved) {
                    .unresolved_link => if (known == .fs_write) {
                        target = try resolver.resolve(arena, lexical);
                    } else return .{ .refusal = UNRESOLVED_LINK_LOCK },
                    .cannot_bind => return .{ .refusal = CANNOT_BIND_LOCK },
                    .bad_path => return .{ .refusal = BAD_PATH_REFUSAL },
                    .path_too_deep => return .{ .refusal = PATH_TOO_DEEP_REFUSAL },
                    .is_dir => |vol| {
                        target = vol;
                        target_is_dir = true;
                    },
                    .bound => |info| {
                        target = info.real_path;
                        bound_target = info.target;
                    },
                }
            } else {
                target = try resolver.resolve(arena, lexical);
            }
            const item: Action = .{ .kind = kind, .target = target };
            try out.append(arena, item);
            if (kind == .file_write and in_git(target)) {
                return .{ .actions = out.items, .refusal = GIT_LOCK };
            }
            if (kind == .file_write) {
                const protected = try RootsProtection.init(arena, policy, resolver);
                if (try protected.matches(arena, lexical, target))
                    return .{ .actions = out.items, .refusal = ROOTS_LOCK };
            }
            const refusal = try path_refusal(arena, home, tool, known, item, resolver.io) orelse
                if (other_home)
                    try path_refusal(arena, account, tool, known, item, null)
                else
                    null;
            if (refusal != null) return .{ .actions = out.items, .refusal = refusal };
            target_handed_off = true;
            return .{
                .actions = out.items,
                .write_target = bound_target,
                .needs_handle = keep_handle and kind == .file_write and resolver.io != null,
                .target_is_dir = target_is_dir,
            };
        },
        .bash => {
            const command = string_member(&document, "command") orelse return .{};
            return bash_actions(arena, policy, resolver, command, .{
                .home = home,
                .account = account,
            });
        },
        .powershell => {
            const command = string_member(&document, "command") orelse return .{};
            try out.append(arena, .{ .kind = .powershell, .target = command });
            return .{
                .actions = out.items,
                .refusal = try powershell_lock(arena, policy, resolver, command, .{
                    .home = home,
                    .account = account,
                }),
            };
        },
        .git => {
            if (document.find(ROOT, "history")) |history| {
                if (document.tag(history) == .object) {
                    try out.append(arena, .{ .kind = .exec, .target = "git show" });
                    try out.append(arena, .{ .kind = .exec, .target = "git log" });
                    return .{ .actions = out.items };
                }
            }
            try out.append(arena, .{ .kind = .exec, .target = git_command(&document) });
            return .{ .actions = out.items };
        },
        .git_op => {
            return git_op_actions(arena, policy, &document, &out);
        },
        .http => {
            const url = string_member(&document, "url") orelse "";
            const host = try url_host(arena, url) orelse return .{ .refusal = NO_HOST_REFUSAL };
            try out.append(arena, .{ .kind = .net, .target = host });
            return .{ .actions = out.items };
        },
        .msg,
        .plan,
        .plan_verb,
        .subagent_cancel,
        .subagent_handoff,
        .subagent_cleanup,
        .start,
        .agent,
        .workflow,
        => {
            const verb = if (call.helper) null else string_member(&document, "action");
            try coordination_actions(arena, policy, call, &document, known, verb, &out);
            if (out.items.len > CALL_ACTIONS_MAX) return .{ .refusal = TOO_MANY_ACTIONS };
            return .{ .actions = out.items };
        },
    };
    if (std.mem.startsWith(u8, tool, "mcp__")) {
        const rest = tool["mcp__".len..];
        const split = std.mem.find(u8, rest, "__") orelse return .{ .refusal = .{
            .rule = "tool",
            .why = "an MCP tool name without its server",
        } };
        try out.append(arena, .{ .kind = .mcp, .target = try arena.print(
            "{s}/{s}",
            .{ rest[0..split], rest[split + 2 ..] },
        ) });
        return .{ .actions = out.items };
    }
    // A plugin tool is the action `mcp plugin/tool`, the same rules as an MCP tool.
    if (plugin_registry.split_tool_name(tool)) |split| {
        try out.append(
            arena,
            .{ .kind = .mcp, .target = try arena.print("{s}/{s}", .{ split.plugin, split.tool }) },
        );
        return .{ .actions = out.items };
    }
    return .{ .refusal = .{
        .rule = "tool",
        .why = try arena.print("the tool {s} has no policy actions, so it is denied", .{tool}),
    } };
}

const NO_HOST_REFUSAL: Refusal = .{
    .rule = "arguments",
    .why = "the url has no host",
};

/// The host of `url`, lowercase and percent-decoded; null: not a URL with a host.
fn url_host(arena: std.mem.Allocator, url: []const u8) error{OutOfMemory}!?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    const component = uri.host orelse return null;
    const raw = try component.toRawMaybeAlloc(arena);
    if (raw.len == 0) return null;
    return try std.ascii.allocLowerString(arena, raw);
}

const TOO_MANY_ACTIONS: Refusal = .{
    .rule = "arguments",
    .why = "the call names more recipients or steps than one check takes",
};

/// The verbs of the coord tool: each acts as the helper of the same name.
pub const CoordVerb = enum {
    plan,
    start,
    msg,
    subagent_cancel,
    subagent_handoff,
    subagent_cleanup,
};

/// The actions of a coord call: those of the helper its verb names, by the verb only. An
/// `action` field does not count: the helper that runs ignores it. A call with no known verb
/// makes none: the tool refuses it before any effect.
fn coord_actions(arena: std.mem.Allocator, policy: *const Policy, call: Call) Error!Actions {
    var document = Document.parse(
        arena,
        if (call.args.len == 0) "{}" else call.args,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (document.tag(ROOT) != .object) return .{};
    const word = string_member(&document, "verb") orelse return .{};
    const verb = std.meta.stringToEnum(CoordVerb, word) orelse return .{};
    const class: ToolClass = switch (verb) {
        .plan => .plan,
        .start => .start,
        .msg => .msg,
        .subagent_cancel => .subagent_cancel,
        .subagent_handoff => .subagent_handoff,
        .subagent_cleanup => .subagent_cleanup,
    };
    var helper = call;
    helper.tool = @tagName(verb);
    var out: std.ArrayList(Action) = .empty;
    try coordination_actions(arena, policy, helper, &document, class, null, &out);
    if (out.items.len > CALL_ACTIONS_MAX) return .{ .refusal = TOO_MANY_ACTIONS };
    return .{ .actions = out.items };
}

/// The inline-code refusal of a bash call (`inline_code.zig`): a deny outcome, or null. It
/// comes before the actions, so nothing of a refused command runs. Texts live in `arena`.
pub fn inline_code_outcome(
    arena: std.mem.Allocator,
    io: std.Io,
    policy: *const Policy,
    call: Call,
) Error!?Outcome {
    const class = TOOL_CLASSES.get(call.tool) orelse return null;
    if (class != .bash) return null;
    const args = if (call.args.len == 0) "{}" else call.args;
    var document = Document.parse(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The check refuses arguments that are not JSON.
        else => return null,
    };
    if (document.tag(@fromBackingInt(0)) != .object) return null;
    const command = string_member(&document, "command") orelse return null;
    const context: inline_code.Context = .{
        .io = io,
        .cwd = policy.roots.workspace,
        .home = policy.roots.home,
        .languages = if (policy.languages) |*table| table else null,
    };
    const text = (try inline_code.refusal(arena, context, command)) orelse return null;
    return .{
        .decision = .deny,
        .verdict = .{ .decision = .deny, .layer = .inline_code },
        .subject = .{ .kind = .exec, .target = command },
        .text = text,
    };
}

/// The decision on one call with the inline-code refusal first: the one entry of the per-call
/// gate and of the pre-run check, so both refuse the same calls with the same text and layer.
/// Texts live in `arena`.
pub fn check_call(
    arena: std.mem.Allocator,
    io: std.Io,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
) Error!Outcome {
    return check_call_bound(arena, io, policy, call, session, resolver, grants, false);
}

pub fn check_call_bound(
    arena: std.mem.Allocator,
    io: std.Io,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
    keep_handle: bool,
) Error!Outcome {
    if (try inline_code_outcome(arena, io, policy, call)) |refused| return refused;
    return check_bound(arena, policy, call, session, resolver, grants, keep_handle);
}

/// The hard lock for a Scout source path. Scout checks the canonical target of each read
/// and supplies its own result framing. It does not run a separate grep call.
pub fn scout_read_lock(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
    target: []const u8,
) Error![]const u8 {
    const item: Action = .{ .kind = .file_read, .target = target };
    const home = try resolver.resolve(arena, policy.roots.home);
    if (try path_refusal(arena, home, "grep", .read, item, resolver.io)) |lock| return lock.why;
    if (policy.roots.account_home.len == 0) return "";
    const account = try resolver.resolve(arena, policy.roots.account_home);
    if (std.mem.eql(u8, home, account)) return "";
    if (try path_refusal(arena, account, "grep", .read, item, null)) |lock| return lock.why;
    return "";
}

/// The real paths that a read check compares its target with. A search resolves them once for
/// all the paths of one call (`read_roots`); they live in that call's arena and die with it.
pub const ReadRoots = struct {
    home: []const u8,
    /// Null: the policy has no account home.
    account: ?[]const u8,
};

/// The roots of `allows_read_in` as `allows_canonical_read` resolves them for one target.
pub fn read_roots(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
) Error!ReadRoots {
    const home = try resolver.resolve(arena, policy.roots.home);
    const account = if (policy.roots.account_home.len == 0)
        null
    else
        try resolver.resolve(arena, policy.roots.account_home);
    return .{ .home = home, .account = account };
}

/// Check the exact path a background read will open. Do not parse or rewrite the target.
pub fn allows_canonical_read(
    arena: std.mem.Allocator,
    policy: *const Policy,
    target: []const u8,
    resolver: Resolver,
    grants: Grants,
) Error!bool {
    const roots = try read_roots(arena, policy, resolver);
    return allows_read_in(arena, policy, target, resolver, &roots, grants);
}

/// `allows_canonical_read` with the roots that `read_roots` resolved earlier in the same call.
pub fn allows_read_in(
    arena: std.mem.Allocator,
    policy: *const Policy,
    target: []const u8,
    _: Resolver,
    roots: *const ReadRoots,
    grants: Grants,
) Error!bool {
    const item: Action = .{ .kind = .file_read, .target = target };
    if (try path_lock(arena, roots.home, .read, item) != null) return false;
    if (roots.account) |account| {
        if (try path_lock(arena, account, .read, item) != null) return false;
    }
    return switch (policy.decide(item).decision) {
        .allow => true,
        .deny => false,
        .ask => grants.granted(item),
    };
}

/// The decision on one call by the rules. Texts live in `arena`.
pub fn check(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
) Error!Outcome {
    return check_bound(arena, policy, call, session, resolver, grants, false);
}

pub fn check_bound(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
    keep_handle: bool,
) Error!Outcome {
    var found = try actions_of_bound(arena, policy, call, resolver, keep_handle);
    var target_handed_off = false;
    defer if (!target_handed_off) {
        if (found.write_target) |*bt| if (resolver.io) |io| bt.deinit(io);
    };
    const refused = if (found.refusal) |refusal| refusal_at(refusal, policy.floor_locks) else null;
    if (refused) |refusal| {
        const verdict: Verdict = .{
            .decision = .deny,
            .rule = refusal.rule,
            .layer = .floor,
            .why = refusal.why,
            .lock = if (refusal.lock) refusal.why else "",
            .shadow_reason = refusal.shadow_reason,
        };
        return .{
            .decision = .deny,
            .verdict = verdict,
            .text = try deny_text(arena, verdict),
            .actions = found.actions,
        };
    }
    var outcome = try decide_actions(arena, policy, call, session, grants, found.actions, .all);
    const escalated_ask = session == .subagent and
        outcome.decision == .deny and
        outcome.verdict.decision == .ask;
    if (outcome.decision == .deny and !escalated_ask) return outcome;
    if (found.needs_handle and found.write_target == null) {
        const refusal = if (found.target_is_dir) IS_DIR_REFUSAL else CANNOT_BIND_LOCK;
        const verdict: Verdict = .{
            .decision = .deny,
            .rule = refusal.rule,
            .layer = .floor,
            .why = refusal.why,
            .lock = if (refusal.lock) refusal.why else "",
        };
        return .{
            .decision = .deny,
            .verdict = verdict,
            .text = try deny_text(arena, verdict),
            .actions = found.actions,
        };
    }
    outcome.write_target = found.write_target;
    target_handed_off = true;
    return outcome;
}

/// The rules that decide the actions of a call.
pub const Rules = enum {
    /// The floor rules first, then the policy layers, the mode and the role.
    all,
    /// No floor rule: the policy layers, the mode and the role.
    layers,
    /// Read-only mode denials only (used when `policy_enabled=off` and `mode == .read_only`).
    read_only,
};

/// The decision on one call without the hard locks and the floor rules. A hard lock refuses
/// the call when it runs; this decision says if a policy layer refuses it before the run.
pub fn check_layers(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
) Error!Outcome {
    const found = try actions_of(arena, policy, call, resolver);
    return decide_actions(arena, policy, call, session, grants, found.actions, .layers);
}

/// Read-only mode decision when `policy_enabled=off` and `mode == .read_only`: denies writes,
/// mutating git argv calls, mutating shell commands, and invalid/hard-locked calls without
/// evaluating disabled custom policy layers.
pub fn check_read_only(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    session: Session,
    resolver: Resolver,
    grants: Grants,
) Error!Outcome {
    const found = try actions_of(arena, policy, call, resolver);
    const refused = if (found.refusal) |refusal| refusal_at(refusal, policy.floor_locks) else null;
    if (refused) |refusal| {
        const verdict: Verdict = .{
            .decision = .deny,
            .rule = refusal.rule,
            .layer = .floor,
            .why = refusal.why,
            .lock = if (refusal.lock) refusal.why else "",
            .shadow_reason = refusal.shadow_reason,
        };
        return .{
            .decision = .deny,
            .verdict = verdict,
            .text = try deny_text(arena, verdict),
            .actions = found.actions,
        };
    }
    return decide_actions(arena, policy, call, session, grants, found.actions, .read_only);
}

/// The decision on the actions of one call: the strongest verdict, then the longest rule.
fn decide_actions(
    arena: std.mem.Allocator,
    policy: *const Policy,
    call: Call,
    session: Session,
    grants: Grants,
    actions: []const Action,
    deciding: Rules,
) Error!Outcome {
    var best: ?usize = null;
    var best_verdict: Verdict = .{ .decision = .allow, .layer = .mode };
    var verdicts = try arena.alloc(Verdict, actions.len);
    for (actions, 0..) |item, i| {
        var verdict = switch (deciding) {
            .all => policy.decide(item),
            .layers => policy.decide_rules(item),
            .read_only => Policy.decide_read_only(item),
        };
        if (verdict.decision == .ask and grants.granted(item)) verdict.decision = .allow;
        verdicts[i] = verdict;
        const stronger = verdict.decision.stronger(best_verdict.decision);
        const same_longer = verdict.decision == best_verdict.decision and
            verdict.rule.len > best_verdict.rule.len;
        if (best == null or stronger or same_longer) {
            best = i;
            best_verdict = verdict;
        }
    }
    const index = best orelse return .{
        .decision = .allow,
        .verdict = best_verdict,
        .actions = actions,
    };
    const subject = actions[index];
    var outcome: Outcome = .{
        .decision = best_verdict.decision,
        .verdict = best_verdict,
        .subject = subject,
        .actions = actions,
        .verdicts = verdicts,
    };
    switch (best_verdict.decision) {
        .allow => {},
        .ask => {
            var out: std.ArrayList(u8) = .empty;
            if (session == .subagent) {
                outcome.decision = .deny;
                try out.appendSlice(arena, try subagent_ask_text(arena, best_verdict, subject));
            } else try out.appendSlice(arena, try ask_text(arena, best_verdict, subject));
            try append_asks(arena, &out, actions, verdicts, index);
            outcome.text = out.items;
        },
        .deny => {
            // A floor path rule names what the path is, in the words of a hard lock.
            for (verdicts, actions) |*verdict, item| {
                if (verdict.decision != .deny or verdict.layer != .floor) continue;
                if (verdict.lock.len > 0) continue;
                const class = TOOL_CLASSES.get(call.tool) orelse continue;
                const lock = try path_lock(arena, policy.roots.home, class, item);
                verdict.lock = if (lock) |named| named.text else "";
            }
            outcome.verdict = verdicts[index];
            outcome.text = try chain_text(arena, actions, verdicts, index);
        },
    }
    return outcome;
}

/// A write into a `.git` folder: git's own files change only through git.
const GIT_LOCK: Refusal = .{ .rule = "hard lock", .why = "writes to .git/", .lock = true };

const ROOTS_LOCK: Refusal = .{
    .rule = "hard lock",
    .why = "writes to a library roots file (the user edits it: its commands run outside the " ++
        "sandbox)",
    .lock = true,
};

const ROOTS_FILE = ".ymir/roots.json";
const RootsPaths = [5][]const u8;

/// The lexical names of the roots files, including the project and the subagent's worktree.
/// An empty entry has no path. Keep the default home file locked even with an override.
pub fn library_roots_paths(arena: std.mem.Allocator, policy: *const Policy) Error!RootsPaths {
    const roots = policy.roots;
    var files: RootsPaths = @splat("");
    const directories = [_][]const u8{
        roots.home, roots.account_home, roots.project, roots.workspace,
    };
    for (directories, files[0..directories.len]) |directory, *file| {
        if (directory.len != 0) file.* = try std.fs.path.resolveAlloc(
            arena,
            &.{ directory, ROOTS_FILE },
        );
    }
    if (policy.library_roots_file.len != 0)
        files[4] = try path_target(arena, policy, policy.library_roots_file);
    return files;
}

const RootsProtection = struct {
    lexical: RootsPaths,
    canonical: RootsPaths,

    fn init(
        arena: std.mem.Allocator,
        policy: *const Policy,
        resolver: Resolver,
    ) Error!RootsProtection {
        const lexical = try library_roots_paths(arena, policy);
        var canonical = lexical;
        for (lexical, &canonical) |path, *real| {
            if (path.len != 0) real.* = try resolver.resolve(arena, path);
        }
        return .{ .lexical = lexical, .canonical = canonical };
    }

    fn matches(
        protection: *const RootsProtection,
        arena: std.mem.Allocator,
        lexical: []const u8,
        canonical: []const u8,
    ) Error!bool {
        for ([_][]const u8{ lexical, canonical }) |target| {
            for (protection.lexical, protection.canonical) |name, real| {
                if (overlaps(target, name) or overlaps(target, real)) return true;
            }
            // Keep the lock for other checkouts named explicitly by a tool call.
            const normalized = try bash.lock_path(arena, target);
            if (std.mem.endsWith(u8, normalized, "/" ++ ROOTS_FILE)) return true;
        }
        return false;
    }

    fn overlaps(target: []const u8, protected: []const u8) bool {
        if (target.len == 0 or protected.len == 0) return false;
        // A rename or removal of a parent changes which file the loader reads.
        return platform_paths.is_inside(.native, protected, target) or
            platform_paths.is_inside(.native, target, protected);
    }
};

/// Does `path` pass through a folder named `.git` (any case)?
fn in_git(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count >= PATH_PARTS_MAX) return false;
        if (std.ascii.eqlIgnoreCase(part, ".git")) return true;
    }
    return false;
}

const PATH_PARTS_MAX: u32 = 4096;

/// The secrets of the floor under the home, by the names the hard-lock texts give them. A
/// name that ends in `*` covers every file that starts with it.
const SECRET_FLOOR = [_][]const u8{
    ".ssh",                ".aws",                 ".gnupg",
    ".ymir/credentials",   ".ymir/env*",           ".claude/.credentials.json",
    ".codex/auth.json",    ".config/gh/hosts.yml", ".netrc",
    ".docker/config.json", ".kube/config",
};

/// `path` is `dir` or lies in it.
fn inside(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return path.len == dir.len or path[dir.len] == '/';
}

/// The floor's name of the secret that `low` is or lies in (`~/.ssh`); null: none. `low` and
/// `home` are lower case.
pub fn secret_name(arena: std.mem.Allocator, home: []const u8, low: []const u8) Error!?[]const u8 {
    if (home.len == 0) return null;
    for (SECRET_FLOOR) |entry| {
        const stem = std.mem.trimEnd(u8, entry, "*");
        const full = try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, home, "/"), "/", stem });
        const prefix = stem.len < entry.len;
        const hit = if (prefix) std.mem.startsWith(u8, low, full) else inside(low, full);
        if (hit) return try std.mem.concat(arena, u8, &.{ "~/", entry });
    }
    return null;
}

/// The first floor secret under the folder `target` that a search from it would read.
fn secret_under(
    arena: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    target: []const u8,
) Error!?[]const u8 {
    if (home.len == 0) return null;
    for (SECRET_FLOOR) |entry| {
        const path = try std.fs.path.join(arena, &.{ home, std.mem.trimEnd(u8, entry, "*") });
        if (std.mem.eql(u8, path, target) or !inside(path, target)) continue;
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        return try std.mem.concat(arena, u8, &.{ "~/", entry });
    }
    return null;
}

/// The settings files of a project and of its sessions: they hold the security settings.
/// Null: none. `low` is lower case.
fn settings_name(low: []const u8) ?[]const u8 {
    const at = std.mem.findLast(u8, low, "/.ymir/") orelse return null;
    const name = bash.basename(low);
    // A name with more after it is a temporary file of the same settings.
    const native = std.mem.startsWith(u8, name, "settings.zon");
    if (!native and !std.mem.startsWith(u8, name, "settings.json")) return null;
    const rest = low[at + "/.ymir/".len ..];
    const parts = std.mem.count(u8, rest, "/") + 1;
    if (parts == 1) return if (native)
        "the project's shared settings file (.ymir/settings.zon)"
    else
        "the project's shared settings file (.ymir/settings.json)";
    if (parts == 2 and std.mem.startsWith(u8, rest, "local/")) return if (native)
        "the project's settings file (.ymir/local/settings.zon)"
    else
        "the project's settings file (.ymir/local/settings.json)";
    if (parts == 4 and std.mem.startsWith(u8, rest, "local/sessions/")) {
        return "a session's settings file";
    }
    return null;
}

const ShellHomes = struct {
    home: []const u8,
    account: []const u8,

    fn other(homes: ShellHomes) bool {
        return homes.account.len != 0 and !std.mem.eql(u8, homes.home, homes.account);
    }
};

fn bash_actions(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
    command: []const u8,
    homes: ShellHomes,
) Error!Actions {
    var out: std.ArrayList(Action) = .empty;
    const parsed = try bash.parse(arena, command, .{
        .cwd = policy.roots.workspace,
        .home = policy.roots.home,
        .account_home = homes.account,
        .io = resolver.io,
    });
    if (parsed.hard_lock) |why| return .{
        .actions = parsed.actions,
        .refusal = .{
            .rule = if (parsed.shadow_reason) |reason|
                shell_hygiene.rule(reason)
            else
                "hard lock",
            .why = why,
            .lock = true,
            .unseen = parsed.unseen,
            .shadow_reason = parsed.shadow_reason,
        },
    };
    var git_write = false;
    for (parsed.actions) |item| {
        // With `io` the parse gave real paths already.
        const resolved = action.is_file(item.kind) and resolver.io == null;
        const target = if (resolved)
            try resolver.resolve(arena, item.target)
        else
            item.target;
        try out.append(arena, .{
            .kind = item.kind,
            .target = target,
            .simple_argv = item.simple_argv,
        });
        if (item.kind == .file_write and in_git(target)) git_write = true;
    }
    if (git_write) return .{ .actions = out.items, .refusal = GIT_LOCK };
    const protected = if (parsed.write_paths.len != 0)
        try RootsProtection.init(arena, policy, resolver)
    else
        null;
    var write_index: usize = 0;
    for (out.items) |item| {
        if (item.kind == .file_write) {
            assert(write_index < parsed.write_paths.len);
            const lexical = parsed.write_paths[write_index];
            write_index += 1;
            if (try protected.?.matches(arena, lexical, item.target))
                return .{ .actions = out.items, .refusal = ROOTS_LOCK };
        }
        const lock = try path_lock(arena, homes.home, .bash, item) orelse
            if (homes.other()) try path_lock(arena, homes.account, .bash, item) else null;
        const found = lock orelse continue;
        const refusal: Refusal = .{ .rule = found.rule, .why = found.text, .lock = true };
        return .{ .actions = out.items, .refusal = refusal };
    }
    return .{ .actions = out.items };
}

/// Check literal command and path operands before consulting PowerShell approval.
/// This does not evaluate PowerShell expressions or provide OS confinement.
fn powershell_lock(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
    command: []const u8,
    homes: ShellHomes,
) Error!?Refusal {
    const source = if (command.len <= bash.COMMAND_BYTES_MAX)
        try powershell_literals(arena, policy.roots, command)
    else
        command;
    if (try shell_lock(arena, policy, resolver, source, homes)) |refusal| return refusal;
    if (command.len <= bash.COMMAND_BYTES_MAX) {
        const backstop = try powershell_backstop(arena, policy, resolver, command, homes);
        if (backstop) |refusal| return refusal;
    }
    return powershell_fallback(arena, policy.roots, command);
}

/// The Bash hard lock of `source`: the parse's own lock, else a floor rule with a lock name.
fn shell_lock(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
    source: []const u8,
    homes: ShellHomes,
) Error!?Refusal {
    const checked = try bash_actions(arena, policy, resolver, source, homes);
    if (checked.refusal) |refusal| return refusal;
    for (checked.actions) |item| {
        const verdict = policy.decide(item);
        if (verdict.layer == .floor and verdict.lock.len != 0) {
            return .{ .rule = verdict.rule, .why = verdict.lock, .lock = true };
        }
    }
    return null;
}

/// The most PowerShell tokens that one Bash parse of the backstop checks. A token gives at
/// most two actions (a write and a read), so a parse stays under the Bash limits.
const POWERSHELL_TOKENS_PER_PARSE: usize = 100;

comptime {
    assert(POWERSHELL_TOKENS_PER_PARSE + 1 < bash.WORDS_MAX);
    assert(2 * POWERSHELL_TOKENS_PER_PARSE + 1 < bash.ACTIONS_MAX);
}

/// The git sub-commands that have a Bash hard lock.
const GitLocked = enum { push, reset, clean, checkout, restore };

/// One word of a PowerShell command, split inside quotes too, and its statement.
const PowerShellWord = struct { text: []const u8, statement: u32 };

/// The literal tokens of a PowerShell command. `paths` keeps a quoted value whole; `words`
/// also splits it, so a git argument string gives its arguments.
const PowerShellTokens = struct {
    paths: std.ArrayList([]const u8) = .empty,
    words: std.ArrayList(PowerShellWord) = .empty,
    token: std.ArrayList(u8) = .empty,
    statement: u32 = 0,
    head: bool = true,
    /// Every statement starts with a read or list cmdlet and nothing is redirected.
    read_only: bool = true,

    fn scan(
        tokens: *PowerShellTokens,
        arena: std.mem.Allocator,
        roots: action.Roots,
        command: []const u8,
    ) Error!void {
        assert(command.len <= bash.COMMAND_BYTES_MAX);
        var quote: u8 = 0;
        var at: usize = 0;
        while (at < command.len) : (at += 1) {
            const byte = command[at];
            if (quote != 0) {
                if (byte != quote) {
                    try tokens.token.append(arena, byte);
                } else if (at + 1 < command.len and command[at + 1] == quote) {
                    try tokens.token.append(arena, byte);
                    at += 1;
                } else quote = 0;
                continue;
            }
            switch (byte) {
                '\'', '"' => quote = byte,
                '`' => if (at + 1 < command.len) {
                    at += 1;
                    try tokens.token.append(arena, command[at]);
                },
                ' ', '\t', '\r', ',', '=', '<' => try tokens.flush(arena, roots),
                '(', ')', '{', '}' => {
                    try tokens.flush(arena, roots);
                    tokens.head = true;
                },
                '>' => {
                    try tokens.flush(arena, roots);
                    tokens.read_only = false;
                },
                '\n', ';', '|', '&' => {
                    try tokens.flush(arena, roots);
                    tokens.statement += 1;
                    tokens.head = true;
                },
                else => try tokens.token.append(arena, byte),
            }
        }
        try tokens.flush(arena, roots);
    }

    fn flush(tokens: *PowerShellTokens, arena: std.mem.Allocator, roots: action.Roots) Error!void {
        const raw = tokens.token.items;
        if (raw.len == 0) return;
        // The arena keeps the bytes; the next token starts a new list.
        tokens.token = .empty;
        if (tokens.head) {
            tokens.head = false;
            const low = try std.ascii.allocLowerString(arena, raw);
            const verb = POWERSHELL_VERBS.get(low) orelse PowerShellVerb.write;
            switch (verb) {
                .read, .list => {},
                else => tokens.read_only = false,
            }
        }
        // `-Name:value` binds the value to the parameter.
        var value = raw;
        if (raw[0] == '-') {
            const colon = std.mem.findScalar(u8, raw, ':') orelse raw.len;
            try tokens.add_word(arena, raw[0..colon]);
            value = raw[@min(colon + 1, raw.len)..];
        }
        var pieces = std.mem.tokenizeAny(u8, value, " \t\r\n,");
        while (pieces.next()) |piece| try tokens.add_word(arena, piece);
        if (value.len == 0 or value[0] == '-') return;
        try tokens.paths.append(arena, try powershell_operand(arena, roots, value));
    }

    fn add_word(tokens: *PowerShellTokens, arena: std.mem.Allocator, text: []const u8) Error!void {
        try tokens.words.append(arena, .{ .text = text, .statement = tokens.statement });
    }
};

/// Every literal token of the command checked as a Bash path operand (a read when the command
/// only reads, else a write), then each literal git invocation, so a form that the cmdlet
/// projection misses still meets the Bash locks with the Bash text.
fn powershell_backstop(
    arena: std.mem.Allocator,
    policy: *const Policy,
    resolver: Resolver,
    command: []const u8,
    homes: ShellHomes,
) Error!?Refusal {
    var tokens: PowerShellTokens = .{};
    try tokens.scan(arena, policy.roots, command);
    const program = if (tokens.read_only) "cat" else "touch";
    const paths = tokens.paths.items;
    var start: usize = 0;
    while (start < paths.len) : (start += POWERSHELL_TOKENS_PER_PARSE) {
        const end = @min(paths.len, start + POWERSHELL_TOKENS_PER_PARSE);
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(arena, program);
        for (paths[start..end]) |path| try powershell_append_word(arena, &source, path);
        if (try shell_lock(arena, policy, resolver, source.items, homes)) |refusal| {
            return refusal;
        }
    }
    // `git` or `git.exe` anywhere, then a locked sub-command later in the same statement.
    const words = tokens.words.items;
    var git_statement: ?u32 = null;
    for (words, 0..) |word, index| {
        const path = try arena.dupe(u8, word.text);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const name = try std.ascii.allocLowerString(arena, bash.basename(path));
        if (std.mem.eql(u8, name, "git") or std.mem.eql(u8, name, "git.exe")) {
            git_statement = word.statement;
            continue;
        }
        if (git_statement != word.statement) continue;
        if (std.meta.stringToEnum(GitLocked, word.text) == null) continue;
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(arena, "git");
        const last = @min(words.len, index + POWERSHELL_TOKENS_PER_PARSE);
        for (words[index..last]) |argument| {
            if (argument.statement != word.statement) break;
            try powershell_append_word(arena, &source, argument.text);
        }
        if (try shell_lock(arena, policy, resolver, source.items, homes)) |refusal| {
            return refusal;
        }
    }
    return null;
}

const PowerShellVerb = enum {
    read,
    write,
    output_file,
    remove,
    copy,
    move,
    rename,
    list,
    fetch,
    run,
};

const POWERSHELL_VERBS = std.StaticStringMap(PowerShellVerb).initComptime(.{
    .{ "get-content", .read },        .{ "gc", .read },
    .{ "cat", .read },                .{ "type", .read },
    .{ "set-content", .write },       .{ "add-content", .write },
    .{ "clear-content", .write },     .{ "new-item", .write },
    .{ "set-item", .write },          .{ "clear-item", .write },
    .{ "out-file", .output_file },    .{ "remove-item", .remove },
    .{ "rm", .remove },               .{ "copy-item", .copy },
    .{ "cp", .copy },                 .{ "move-item", .move },
    .{ "mv", .move },                 .{ "rename-item", .rename },
    .{ "get-childitem", .list },      .{ "ls", .list },
    .{ "invoke-webrequest", .fetch }, .{ "iwr", .fetch },
    .{ "invoke-expression", .run },   .{ "iex", .run },
});

/// Project simple command words, pipelines and redirections onto the existing Bash lock
/// checks. Only literal operands are projected. The resulting actions never reach approval.
fn powershell_literals(
    arena: std.mem.Allocator,
    roots: action.Roots,
    command: []const u8,
) Error![]const u8 {
    assert(command.len <= bash.COMMAND_BYTES_MAX);
    var source: std.ArrayList(u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var start = true;
    var at: usize = 0;
    while (at < command.len) {
        const byte = command[at];
        switch (byte) {
            ' ', '\t', '\r' => at += 1,
            '#' => at = std.mem.findScalarPos(u8, command, at, '\n') orelse command.len,
            '\n', ';', '|', '&', '(', ')', '{', '}', '>' => {
                try powershell_clause(arena, &source, words.items, start);
                words.clearRetainingCapacity();
                start = byte != '>';
                const op: u8 = switch (byte) {
                    '{', '}' => ';',
                    else => byte,
                };
                const end = if (at + 1 < command.len and command[at + 1] == byte and
                    (byte == '>' or byte == '|' or byte == '&')) at + 2 else at + 1;
                try source.append(arena, op);
                if (end == at + 2) try source.append(arena, op);
                at = end;
            },
            else => {
                const word = try powershell_word(arena, command, &at);
                const literal = try powershell_operand(arena, roots, word);
                try words.append(arena, literal);
            },
        }
    }
    try powershell_clause(arena, &source, words.items, start);
    return source.items;
}

fn powershell_word(
    arena: std.mem.Allocator,
    command: []const u8,
    at: *usize,
) Error![]const u8 {
    var word: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    while (at.* < command.len) {
        const byte = command[at.*];
        if (quote == 0 and std.mem.findScalar(u8, " \t\r\n;|&(){}>", byte) != null) break;
        at.* += 1;
        if (byte == '$' and at.* < command.len and command[at.*] == '{') {
            if (std.mem.findScalarPos(u8, command, at.* + 1, '}')) |end| {
                try word.appendSlice(arena, command[at.* - 1 .. end + 1]);
                at.* = end + 1;
                continue;
            }
        }
        if (byte == quote and quote != 0) {
            if (at.* < command.len and command[at.*] == byte) {
                at.* += 1;
            } else {
                quote = 0;
                continue;
            }
        } else if (quote == 0 and (byte == '\'' or byte == '"')) {
            quote = byte;
            continue;
        }
        try word.append(arena, byte);
    }
    return word.items;
}

fn powershell_operand(
    arena: std.mem.Allocator,
    roots: action.Roots,
    word: []const u8,
) Error![]const u8 {
    const path = try arena.dupe(u8, word);
    std.mem.replaceScalar(u8, path, '\\', '/');
    for ([_][]const u8{ "$home", "${home}", "$env:home", "${env:home}" }) |prefix| {
        if (powershell_prefix(path, prefix)) {
            return std.mem.concat(arena, u8, &.{ roots.home, path[prefix.len..] });
        }
    }
    for ([_][]const u8{
        "$env:userprofile", "${env:userprofile}", "$env:localappdata", "${env:localappdata}",
        "$env:appdata",     "${env:appdata}",
    }) |prefix| {
        if (powershell_prefix(path, prefix)) {
            const base = if (roots.account_home.len != 0) roots.account_home else roots.home;
            return std.mem.concat(arena, u8, &.{ base, path[prefix.len..] });
        }
    }
    return path;
}

fn powershell_prefix(path: []const u8, prefix: []const u8) bool {
    if (path.len < prefix.len) return false;
    if (!std.ascii.eqlIgnoreCase(path[0..prefix.len], prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

fn powershell_clause(
    arena: std.mem.Allocator,
    source: *std.ArrayList(u8),
    words: []const []const u8,
    start: bool,
) Error!void {
    if (words.len == 0) return;
    if (!start) {
        for (words) |word| try powershell_append_word(arena, source, word);
        return;
    }
    const base = bash.basename(words[0]);
    const low = try std.ascii.allocLowerString(arena, base);
    const native = if (std.mem.endsWith(u8, low, ".exe")) low[0 .. low.len - 4] else low;
    const verb = if (base.len == words[0].len and native.len == low.len)
        POWERSHELL_VERBS.get(low)
    else
        null;
    if (verb) |cmdlet| {
        try powershell_cmdlet(arena, source, cmdlet, words[1..]);
    } else {
        try powershell_append_word(arena, source, native);
        for (words[1..]) |word| try powershell_append_word(arena, source, word);
    }
}

fn powershell_cmdlet(
    arena: std.mem.Allocator,
    source: *std.ArrayList(u8),
    verb: PowerShellVerb,
    args: []const []const u8,
) Error!void {
    const program: []const u8 = switch (verb) {
        .read => "cat",
        .write, .output_file => "tee",
        .remove => "rm",
        .copy => "cp",
        .move, .rename => "mv",
        .list => "ls",
        .fetch => "curl",
        .run => "sh",
    };
    try powershell_append_word(arena, source, program);
    if (verb == .run) return; // A pipeline sink, not a file read.
    // Cmdlet values are not path operands. Named paths take precedence over position.
    const Option = enum {
        @"-path",
        @"-literalpath",
        @"-filepath",
        @"-destination",
        @"-newname",
        @"-value",
        @"-encoding",
        @"-itemtype",
        @"-name",
        @"-recurse",
        @"-r",
        @"-force",
        @"-outfile",
    };
    const options = std.StaticStringMapWithEql(Option, std.static_string_map.eqlAsciiIgnoreCase)
        .initEnum();
    var path: ?[]const u8 = null;
    var destination: ?[]const u8 = null;
    var positional: [2]?[]const u8 = @splat(null);
    var count: usize = 0;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (options.get(arg)) |option| switch (option) {
            .@"-recurse", .@"-r" => {
                if (verb == .remove) try powershell_append_word(arena, source, "-r");
            },
            .@"-force" => {},
            else => {
                at += 1;
                if (at == args.len) break;
                switch (option) {
                    .@"-path", .@"-literalpath", .@"-filepath" => path = args[at],
                    .@"-destination", .@"-newname", .@"-outfile" => destination = args[at],
                    else => {},
                }
            },
        } else if (!std.mem.startsWith(u8, arg, "-") and count < positional.len) {
            positional[count] = arg;
            count += 1;
        }
    }
    if (path orelse positional[0]) |word| try powershell_append_word(arena, source, word);
    switch (verb) {
        .copy, .move, .rename, .fetch => {
            if (destination orelse positional[@intFromBool(path == null)]) |word| {
                if (verb == .fetch) try powershell_append_word(arena, source, "-o");
                try powershell_append_word(arena, source, word);
            }
        },
        else => {},
    }
}

fn powershell_append_word(
    arena: std.mem.Allocator,
    source: *std.ArrayList(u8),
    word: []const u8,
) Error!void {
    try source.append(arena, ' ');
    if (word.len != 0 and std.mem.findAny(u8, word, " \t\r\n;|&()<>'\"\\`#") == null) {
        try source.appendSlice(arena, word);
        return;
    }
    try source.append(arena, '\'');
    for (word) |byte| {
        if (byte == '\'') {
            try source.appendSlice(arena, "'\\''");
        } else try source.append(arena, byte);
    }
    try source.append(arena, '\'');
}

fn powershell_fallback(
    arena: std.mem.Allocator,
    roots: action.Roots,
    command: []const u8,
) Error!?Refusal {
    const low = try powershell_path_text(arena, command);
    const state: Refusal = .{
        .rule = HARD_LOCK,
        .why = "touches ymir's own state" ++ bash.STATE_HINT,
        .lock = true,
    };
    for (SECRET_FLOOR) |entry| {
        const stem = std.mem.trimEnd(u8, entry, "*");
        if (std.mem.find(u8, low, stem) == null) continue;
        const why = if (std.mem.eql(u8, stem, ".ssh") or std.mem.eql(u8, stem, ".aws"))
            bash.SSH_AWS_LOCK
        else
            try arena.print("touches ~/{s}", .{entry});
        return .{ .rule = SECRETS_READ, .why = why, .lock = true };
    }
    const home_words = [_][]const u8{
        "~",
        "$home",
        "${home}",
        "$env:home",
        "${env:home}",
        "$env:userprofile",
        "${env:userprofile}",
        "$env:localappdata",
        "${env:localappdata}",
        "$env:appdata",
        "${env:appdata}",
    };
    var home_reference = false;
    for (home_words) |word| home_reference = home_reference or std.mem.find(u8, low, word) != null;
    if (std.mem.find(u8, low, ".ymir")) |at| {
        const rest = low[at..];
        const end = std.mem.findAny(u8, rest, " \t\r\n\"';,)|}>“”‘’‚‛") orelse rest.len;
        const path = rest[0..end];
        // Recognize the settings/state path before falling back to the whole state folder lock.
        const target = try arena.print("/{s}", .{path});
        for ([_][]const u8{ roots.home, roots.account_home }) |root| {
            if (root.len == 0) continue;
            const normalized = try powershell_path_text(arena, root);
            const prefix = try arena.print("{s}/", .{std.mem.trimEnd(u8, normalized, "/")});
            if (!home_reference and !std.mem.endsWith(u8, low[0..at], prefix)) continue;
            const in_home = try arena.print("/home{s}", .{target});
            if (try bash.state_name(arena, "/home", in_home)) |file| {
                return .{
                    .rule = HARD_LOCK,
                    .why = try arena.print("touches {s}{s}", .{
                        try file.text(arena), file.hint(),
                    }),
                    .lock = true,
                };
            }
        }
        if (settings_name(target)) |name| {
            return .{
                .rule = STATE_WRITE,
                .why = try arena.print("writes to {s}", .{name}),
                .lock = true,
            };
        }
        return state;
    }
    if (roots.state.len != 0) {
        const literal = try powershell_path_text(arena, roots.state);
        if (std.mem.find(u8, low, literal) != null) return state;
    }
    if (std.mem.find(u8, low, "ymir_state_dir") != null) return state;
    if (home_reference) return .{ .rule = HARD_LOCK, .why = bash.SSH_AWS_LOCK, .lock = true };
    return null;
}

fn powershell_path_text(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    const low = try std.ascii.allocLowerString(arena, text);
    std.mem.replaceScalar(u8, low, '\\', '/');
    return low;
}

/// A hard lock on a path: its text and the rule of its audit row (the floor rule that covers
/// the path, else "hard lock").
const PathLock = struct { text: []const u8, rule: []const u8 };

const SECRETS_READ = "deny file.read @secrets";
const SECRETS_WRITE = "deny file.write @secrets";
const STATE_WRITE = "deny file.write @ymir_state";
const HARD_LOCK = "hard lock";

/// The hard lock on a file action of `class`: what the path is and what the call does to
/// it. The names match in any case. Null: no lock.
fn path_lock(
    arena: std.mem.Allocator,
    home_path: []const u8,
    class: ToolClass,
    item: Action,
) Error!?PathLock {
    if (!action.is_file(item.kind)) return null;
    const low = try bash.lock_path(arena, item.target);
    const home = try bash.lock_path(arena, home_path);
    const secret = try secret_name(arena, home, low);
    const state = try bash.state_name(arena, home, low);
    const write = item.kind == .file_write;
    switch (class) {
        .read => {
            if (secret) |name| return .{
                .text = try std.mem.concat(arena, u8, &.{ "reads ", name }),
                .rule = SECRETS_READ,
            };
            if (state) |file| return .{
                .text = try std.mem.concat(arena, u8, &.{
                    "reads ", try file.text(arena), file.hint(),
                }),
                .rule = HARD_LOCK,
            };
            return null;
        },
        .write => {
            const secrets = rules.env_file(low) or secret != null;
            const name = if (rules.env_file(low)) ".env*" else secret orelse
                settings_name(low) orelse if (state) |file| try file.text(arena) else return null;
            return .{
                .text = try std.mem.concat(arena, u8, &.{ "writes to ", name }),
                .rule = if (secrets) SECRETS_WRITE else STATE_WRITE,
            };
        },
        .bash => {
            if (secret) |name| return .{
                .text = try std.mem.concat(arena, u8, &.{ "touches ", name }),
                .rule = if (write) SECRETS_WRITE else SECRETS_READ,
            };
            if (state) |file| return .{
                .text = try std.mem.concat(arena, u8, &.{
                    "touches ", try file.text(arena), file.hint(),
                }),
                .rule = if (write) STATE_WRITE else HARD_LOCK,
            };
            if (!write) return null;
            const env = rules.env_file(low);
            const name = if (env) ".env*" else settings_name(low) orelse return null;
            return .{
                .text = try std.mem.concat(arena, u8, &.{ "writes to ", name }),
                .rule = if (env) SECRETS_WRITE else STATE_WRITE,
            };
        },
        else => return null,
    }
}

/// The hard lock on a path tool's call: the path's own lock, else a search (`grep`, `find`,
/// `ls`, ...) from a folder that holds the home, so its credentials too. Null: none.
fn path_refusal(
    arena: std.mem.Allocator,
    home_path: []const u8,
    tool: []const u8,
    class: ToolClass,
    item: Action,
    io: ?std.Io,
) Error!?Refusal {
    if (try path_lock(arena, home_path, class, item)) |found| {
        return .{ .rule = found.rule, .why = found.text, .lock = true };
    }
    if (class != .read or std.mem.eql(u8, tool, "read") or home_path.len == 0) return null;
    const low = try bash.lock_path(arena, item.target);
    const home = try bash.lock_path(arena, home_path);
    if (inside(home, low)) {
        const why = try arena.print("{s} on {s} (it holds ~/.ssh and ~/.aws)", .{
            tool, item.target,
        });
        return .{ .rule = HARD_LOCK, .why = why, .lock = true };
    }
    // A search from a folder that holds a secret reads it.
    if (!std.mem.eql(u8, tool, "grep")) return null;
    const found_io = io orelse return null;
    const secret = try secret_under(arena, found_io, home_path, item.target) orelse return null;
    const why = try arena.print("grep on {s} reads {s}", .{ item.target, secret });
    return .{ .rule = SECRETS_READ, .why = why, .lock = true };
}

/// A deny's text: a hard lock's name, else the rule's why, else the rule and its layer.
pub fn deny_text(arena: std.mem.Allocator, verdict: Verdict) Error![]const u8 {
    if (verdict.lock.len > 0) {
        return arena.print("Blocked by a hard lock: {s}", .{verdict.lock});
    }
    // A mode denial is not a denial by a configured rule.
    if (verdict.layer == .mode) {
        return "Blocked by ymir's read-only mode (the user did not allow it).";
    }
    const layer = action.layer_name(verdict.layer);
    if (verdict.why.len > 0) {
        return arena.print(
            "Blocked by the {s} policy: {s} (rule \"{s}\").",
            .{ layer, verdict.why, verdict.rule },
        );
    }
    return arena.print("Blocked by the {s} policy rule \"{s}\".", .{ layer, verdict.rule });
}

/// The card's question.
pub fn ask_text(arena: std.mem.Allocator, verdict: Verdict, subject: Action) Error![]const u8 {
    return arena.print("The {s} policy asks before {s} {s} (rule \"{s}\").", .{
        action.layer_name(
            verdict.layer,
        ),
        action.kind_word(subject.kind),
        subject.target,
        verdict.rule,
    });
}

/// A subagent's ask with nobody to ask: a deny that names the asked action and the rule.
fn subagent_ask_text(arena: std.mem.Allocator, verdict: Verdict, subject: Action) Error![]const u8 {
    return arena.print("Blocked: no user to ask; the policy needs approval for {s} {s} " ++
        "(the {s} policy rule \"{s}\").", .{
        action.kind_word(subject.kind),
        subject.target,
        action.layer_name(verdict.layer),
        verdict.rule,
    });
}

/// The model's text of an ask that the user did not allow: the mode's, else the rule's.
pub fn ask_denied_text(
    arena: std.mem.Allocator,
    mode: layers.Mode,
    verdict: Verdict,
) Error![]const u8 {
    assert(verdict.decision == .ask);
    if (verdict.layer == .mode) {
        return arena.print(
            "Blocked by ymir's {s} mode (the user did not allow it).",
            .{mode.text()},
        );
    }
    return arena.print(
        "Blocked: the user did not allow it (the {s} policy rule \"{s}\").",
        .{ action.layer_name(verdict.layer), verdict.rule },
    );
}

/// The deny's text, then each other deny rule of the call once, then each asked action
/// without a grant, so one rewrite fixes them all.
fn chain_text(
    arena: std.mem.Allocator,
    actions: []const Action,
    verdicts: []const Verdict,
    refused: usize,
) Error![]const u8 {
    assert(verdicts.len == actions.len);
    assert(verdicts[refused].decision == .deny);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try deny_text(arena, verdicts[refused]));
    for (verdicts, 0..) |verdict, i| {
        if (i == refused) continue;
        if (verdict.decision != .deny) continue;
        var seen = std.mem.eql(u8, verdict.rule, verdicts[refused].rule);
        for (verdicts[0..i]) |earlier| {
            if (earlier.decision == .deny and
                std.mem.eql(u8, earlier.rule, verdict.rule)) seen = true;
        }
        if (seen) continue;
        try out.append(arena, ' ');
        try out.appendSlice(arena, try deny_text(arena, verdict));
    }
    try append_asks(arena, &out, actions, verdicts, refused);
    return out.items;
}

fn same_action(a: Action, b: Action) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.target, b.target);
}

/// Each asked action of the call once, except the one at `named`, which the text already names.
/// A granted ask is an allow here, so it is left out.
fn append_asks(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    actions: []const Action,
    verdicts: []const Verdict,
    named: usize,
) Error!void {
    assert(verdicts.len == actions.len);
    assert(actions.len <= CALL_ACTIONS_MAX);
    for (verdicts, actions, 0..) |verdict, item, i| {
        if (verdict.decision != .ask) continue;
        if (same_action(item, actions[named])) continue;
        var seen = false;
        for (verdicts[0..i], actions[0..i]) |earlier, earlier_item| {
            if (earlier.decision == .ask and same_action(earlier_item, item)) seen = true;
        }
        if (seen) continue;
        try out.print(arena, " The {s} policy also asks before {s} {s} (rule \"{s}\").", .{
            action.layer_name(
                verdict.layer,
            ),
            action.kind_word(item.kind),
            item.target,
            verdict.rule,
        });
    }
}

/// The audit row of a refused or asked call; null for an allow.
pub fn audit_row(
    call: Call,
    outcome: *const Outcome,
    at_ms: i64,
    run: []const u8,
    arena: std.mem.Allocator,
) Error!?audit.Row {
    if (outcome.verdict.decision == .allow) return null;
    const subject_text = try arena.print(
        "{s} {s}",
        .{ action.kind_word(outcome.subject.kind), outcome.subject.target },
    );
    return .{
        .at_ms = at_ms,
        .run = run,
        .call_id = call.id,
        .tool = call.tool,
        .action = subject_text,
        .decision = if (outcome.decision == .deny) .deny else .ask,
        .rule = outcome.verdict.rule,
        .layer = action.layer_name(outcome.verdict.layer),
        .answer = if (outcome.verdict.decision == .ask and
            outcome.decision == .deny) .deny else .none,
        .answered_by = if (outcome.verdict.decision == .ask and
            outcome.decision == .deny) "policy" else "",
        .answered_at_ms = if (outcome.verdict.decision == .ask and
            outcome.decision == .deny) at_ms else 0,
        .note = if (outcome.verdict.shadow_reason) |reason|
            shell_hygiene.audit_note(reason)
        else
            "",
    };
}
