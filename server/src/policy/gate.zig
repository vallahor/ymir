//! The policy behind the agent seam: every tool call of the agent meets one check here. A deny
//! and an ask each write one audit row; the deny's text goes back to the model, the ask opens
//! the user's card (main session) or goes up the subagent's chain (`approval.zig`); with no
//! chain to ask, a subagent's ask is a deny with the rule's reason.

const PolicyGate = @This();

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const layers = @import("layers.zig");
const check_module = @import("check.zig");
const section = @import("section.zig");
const audit = @import("audit.zig");
const approval = @import("approval.zig");
const prerun_module = @import("prerun.zig");
const sqlite = @import("../store/sqlite.zig");
const settings_layers = @import("../settings/layers.zig");
const settings_languages = @import("../settings/languages.zig");
const sandbox_level = @import("../sandbox/level.zig");
const agent_module = @import("../runner/agent.zig");
const Clock = @import("../clock.zig").Clock;
const Procs = @import("../harness/procs.zig");
const bash_parse = @import("bash.zig");
const shell_redirect = @import("shell_redirect.zig");
const rules_module = @import("rules.zig");
const checks_config = @import("../codemode/checks_config.zig");
const checks_lint = @import("../checks/config.zig");
const WriteTarget = @import("../platform/write_target.zig").WriteTarget;

const Policy = layers.Policy;
pub const Roots = action.Roots;

/// Lockless O(1) evaluation posture mirrored from `policy.enabled` and `policy.mode`:
/// - `off`: policy is off and mode is not read-only (immediate allow, except always-on env lock).
/// - `read_only`: policy is off, but `mode == .read_only` still blocks writes and mutating calls.
/// - `on`: full policy gate evaluation (`policy_enabled == .on`).
pub const ActiveMode = enum(u8) { off, read_only, on };

gpa: std.mem.Allocator,
io: std.Io,
/// Held by a check (the agent's thread), a grant and a swap of the policy (the runner's
/// thread).
mutex: std.Io.Mutex = .init,
active: std.atomic.Value(ActiveMode) = .init(.off),
policy: Policy,
/// The roots and the mode override that `swap_settings` builds a new policy with.
roots: Roots = .{},
mode_override: ?layers.Mode = null,
/// The subagent chain's policy text that `swap_settings` keeps; null: none.
chain: ?[]const u8 = null,
/// Trusted checks.json files for reviewer declared-check allowlisting; owned by `grant_arena`.
checks_files: []const []const u8 = &.{},
session: check_module.Session,
clock: Clock,
/// The session database for the audit rows; null: no audit.
db: ?sqlite.Db = null,
/// The subagent id of the audit rows; empty for the main session.
run: []const u8 = "",
resolver: check_module.Resolver = .{},
/// The caller's model and run rows for the coordination actions; the default has none.
runs: check_module.Runs = .{},
/// The asked actions the user allowed for the session or the project (`policy_grants`
/// entries, `<kind> <target>`), each once, at most `check_module.GRANTS_MAX`. The list and
/// its strings live in `grant_arena`.
granted: std.ArrayList([]const u8) = .empty,
grant_arena: std.heap.ArenaAllocator,
/// The texts of the last check of each thread that checks. A turn and a net drive job check
/// at once, so a check resets only the arena of its own thread (`results_arena`).
results: [RESULT_THREADS_MAX]Results,
/// Counts the checks: the thread with the oldest check gives its arena to a new thread.
results_clock: u64 = 0,
/// The rules this session refused by: the first refusal by a rule gets the guide line.
guide: section.Guide = .{},
/// The guide line is on (`YMIR_POLICY_SECTION` is not 0).
guide_on: bool = true,
/// A subagent's asks go up its chain; null: they are denies.
asker: ?Asker = null,
/// The shells' `sandbox` switch; null: no shell runs sandboxed here.
sandbox_switch: ?Procs.SandboxSwitch = null,
/// A sandboxed shell really runs in the OS sandbox: a backend works, and it is not nested.
sandbox_active: bool = false,

/// The most threads whose last texts stay valid at once.
const RESULT_THREADS_MAX = 8;

/// The arena of one thread's last check.
const Results = struct {
    thread: ?std.Thread.Id = null,
    /// The `results_clock` of the thread's last check.
    used_at: u64 = 0,
    arena: std.heap.ArenaAllocator,
};

/// The refusal when the check itself fails: nothing runs without a decision.
pub const OUT_OF_MEMORY_TEXT =
    "Blocked: the policy check ran out of memory, so the call is refused.";

/// Where a subagent's ask goes: its own connection to the project database, for the agent's
/// thread.
pub const Asker = struct {
    db: sqlite.Db,
};

/// Takes `policy`; `deinit` frees it.
pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    policy: Policy,
    session: check_module.Session,
    clock: Clock,
) PolicyGate {
    var gate: PolicyGate = .{
        .gpa = gpa,
        .io = io,
        .active = .init(active_mode_of(&policy)),
        .policy = policy,
        .session = session,
        .clock = clock,
        .resolver = .{ .io = io },
        .grant_arena = .init(gpa),
        .results = undefined,
    };
    for (&gate.results) |*results| results.* = .{ .arena = .init(gpa) };
    return gate;
}

fn active_mode_of(policy: *const Policy) ActiveMode {
    if (policy.enabled == .on) return .on;
    if (policy.mode == .read_only) return .read_only;
    return .off;
}

/// Lockless O(1) active evaluation posture (`off`, `read_only`, or `on`).
pub fn active_mode(gate: *const PolicyGate) ActiveMode {
    return gate.active.load(.acquire);
}

/// Lockless O(1) check whether the full policy gate is enabled (`policy_enabled == .on`).
pub fn is_enabled(gate: *const PolicyGate) bool {
    return gate.active.load(.acquire) == .on;
}

/// Updates `policy_enabled` on the active gate immediately (thread-safe).
pub fn set_enabled(gate: *PolicyGate, switch_value: layers.PolicySwitch) void {
    gate.mutex.lockUncancelable(gate.io);
    gate.policy.enabled = switch_value;
    gate.active.store(active_mode_of(&gate.policy), .release);
    gate.mutex.unlock(gate.io);
}

/// Returns capabilities disabled by the active policy and sandbox network posture.
/// Lockless O(1) fast-path when policy is off.
pub fn disabled_capabilities(gate: *PolicyGate, sandbox_net_off: bool) layers.CapabilitySet {
    return switch (gate.active_mode()) {
        .off => blk: {
            var caps: layers.CapabilitySet = .empty;
            if (sandbox_net_off) caps.insert(.http);
            break :blk caps;
        },
        .read_only => blk: {
            var caps: layers.CapabilitySet = .empty;
            caps.insert(.write);
            if (sandbox_net_off) caps.insert(.http);
            break :blk caps;
        },
        .on => blk: {
            gate.mutex.lockUncancelable(gate.io);
            defer gate.mutex.unlock(gate.io);
            break :blk gate.policy.disabled_capabilities(sandbox_net_off);
        },
    };
}
pub fn deinit(gate: *PolicyGate) void {
    for (&gate.results) |*results| results.arena.deinit();
    gate.grant_arena.deinit();
    gate.policy.deinit();
    gate.* = undefined;
}

pub fn agent_gate(gate: *PolicyGate) agent_module.Gate {
    // The outer codemode action is free; each nested action meets the policy.
    return .{
        .context = gate,
        .check_fn = check_call,
        .check_bound_fn = check_bound_call,
        .post_fn = post_call,
        .post_bound_fn = post_bound_call,
        .settle_fn = settle_call,
        .settle_bound_fn = settle_bound_call,
        .discard_bound_fn = discard_bound_call,
        .codemode_stream = true,
        .preview_fn = preview_call,
        .sandbox_fn = sandbox_call,
        .bound_mode_fn = bound_mode_of,
    };
}

/// `.required` while policy or read-only mode is active: native writes need a bound target.
fn bound_mode_of(context: ?*anyopaque) agent_module.BoundMode {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return switch (gate.active_mode()) {
        .off => .optional,
        .read_only, .on => .required,
    };
}

/// The gate of the user's own shell lines: a refusal has no guide line, which is for the
/// model.
pub fn user_gate(gate: *PolicyGate) agent_module.Gate {
    return .{ .context = gate, .check_fn = check_user };
}

/// Adds one grant for the next checks. At `GRANTS_MAX` the grant is not kept: the action
/// keeps asking, the safe side.
pub fn grant(gate: *PolicyGate, entry: []const u8) std.mem.Allocator.Error!void {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    for (gate.granted.items) |item| {
        if (std.mem.eql(u8, item, entry)) return;
    }
    if (gate.granted.items.len >= check_module.GRANTS_MAX) return;
    const arena = gate.grant_arena.allocator();
    try gate.granted.ensureUnusedCapacity(arena, 1);
    gate.granted.appendAssumeCapacity(try arena.dupe(u8, entry));
}

/// The seam the runner gives a session or project answer to.
pub fn grant_sink(gate: *PolicyGate) agent_module.GrantSink {
    return .{ .context = gate, .grant_fn = grant_entry };
}

fn grant_entry(context: ?*anyopaque, entry: []const u8) std.mem.Allocator.Error!void {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.grant(entry);
}

/// The seam the runner gives each new set of settings in force to.
pub fn policy_sink(gate: *PolicyGate) agent_module.PolicySink {
    return .{ .context = gate, .gate = gate, .swap_fn = swap_entry, .read_fn = read_entry };
}

fn read_entry(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error!bool {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.allows_read(arena, path);
}

fn swap_entry(
    context: ?*anyopaque,
    stack: *const settings_layers.Stack,
    mode_written: bool,
) std.mem.Allocator.Error!void {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.swap_settings(stack, mode_written);
}

/// Builds the policy of `stack` first, then puts it in force at once: the next check meets
/// the new rules and the new mode. Out of memory keeps the old one.
pub fn swap_settings(
    gate: *PolicyGate,
    stack: *const settings_layers.Stack,
    mode_written: bool,
) std.mem.Allocator.Error!void {
    gate.put(try gate.build(stack, mode_written), mode_written);
}

fn resolver_now(
    gate: *PolicyGate,
    _: std.mem.Allocator,
) std.mem.Allocator.Error!check_module.Resolver {
    return gate.resolver;
}

fn path_inside(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return false;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

/// The policy of `stack` with the gate's roots, mode override and role; nothing in force
/// changes. The caller owns it. `mode_written`: the `mode` setting comes before the
/// override.
/// Loads the project's declared test/check commands from trusted `files` into the active
/// policy (when its role is `.reviewer`) and keeps `files` for subsequent policy rebuilds.
pub fn load_reviewer_checks(
    gate: *PolicyGate,
    files: []const []const u8,
) std.mem.Allocator.Error!void {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const arena = gate.grant_arena.allocator();
    const copy = try arena.alloc([]const u8, files.len);
    for (files, copy) |file, *dst| dst.* = try arena.dupe(u8, file);
    gate.checks_files = copy;
    if (gate.policy.role == .reviewer) {
        try load_reviewer_checks_into(&gate.policy, gate.gpa, gate.io, gate.checks_files);
    }
}

fn file_inside_worktree(
    arena: std.mem.Allocator,
    io: std.Io,
    file: []const u8,
    workspace: []const u8,
    project: []const u8,
) std.mem.Allocator.Error!bool {
    if (workspace.len == 0 or project.len == 0) return false;
    if (std.mem.eql(u8, workspace, project)) return false;
    const paths = @import("../platform/paths.zig");
    if (paths.is_inside(.native, file, workspace)) return true;
    const real_ws = paths.real_path(arena, io, workspace) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const real_file = paths.real_path(arena, io, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return paths.is_inside(.native, real_file, real_ws);
}

fn load_reviewer_checks_into(
    policy: *Policy,
    gpa: std.mem.Allocator,
    io: std.Io,
    files: []const []const u8,
) std.mem.Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var trusted_files: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        if (try file_inside_worktree(
            arena,
            io,
            file,
            policy.roots.workspace,
            policy.roots.project,
        )) continue;
        try trusted_files.append(arena, file);
    }
    var patterns: std.ArrayList([]const []const u8) = .empty;
    const loaded = try checks_config.load(arena, io, trusted_files.items);
    for (loaded.config.runners) |runner| {
        try append_argv_pattern(arena, &patterns, runner.run);
    }
    for (loaded.config.gate) |entry| {
        if (std.meta.stringToEnum(checks_config.Kind, entry) != null) continue;
        try append_shell_pattern(arena, &patterns, entry);
    }
    const empty_languages: settings_languages.Table = .{};
    const table: *const settings_languages.Table = if (policy.languages) |*lang|
        lang
    else
        &empty_languages;
    const checkers = try checks_lint.load(arena, io, table, trusted_files.items);
    for (checkers) |checker| {
        if (!checker.enabled) continue;
        try append_argv_pattern(arena, &patterns, checker.run);
    }
    try policy.set_reviewer_checks(patterns.items);
}

fn append_argv_pattern(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const []const u8),
    argv: []const []const u8,
) std.mem.Allocator.Error!void {
    if (argv.len == 0 or argv[0].len == 0) return;
    if (std.mem.findAny(u8, argv[0], "/{}") != null) return;
    if (bash_parse.Program.of(argv[0]) == .git) return;
    const copy = try arena.dupe([]const u8, argv);
    try out.append(arena, copy);
}

fn append_shell_pattern(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const []const u8),
    command: []const u8,
) std.mem.Allocator.Error!void {
    const parsed = try bash_parse.parse(arena, command, .{ .cwd = "/" });
    if (parsed.hard_lock != null or parsed.actions.len != 1) return;
    const act = parsed.actions[0];
    if (act.kind != .exec or act.simple_argv.len == 0) return;
    try append_argv_pattern(arena, out, act.simple_argv);
}

pub fn build(
    gate: *PolicyGate,
    stack: *const settings_layers.Stack,
    mode_written: bool,
) std.mem.Allocator.Error!Policy {
    var built = try load_settings(
        gate.gpa,
        stack,
        gate.roots,
        if (mode_written) null else gate.mode_override,
        gate.policy.role,
        gate.chain,
    );
    errdefer built.deinit();
    if (built.role == .reviewer and gate.checks_files.len > 0) {
        try load_reviewer_checks_into(&built, gate.gpa, gate.io, gate.checks_files);
    }
    return built;
}

/// Puts `policy` in force at once and frees the old one. `mode_written`: the override of
/// the start no longer holds, so a later set keeps the `mode` setting.
pub fn put(gate: *PolicyGate, policy: Policy, mode_written: bool) void {
    if (mode_written) gate.mode_override = null;
    var next = policy;
    gate.mutex.lockUncancelable(gate.io);
    std.mem.swap(Policy, &gate.policy, &next);
    gate.active.store(active_mode_of(&gate.policy), .release);
    gate.mutex.unlock(gate.io);
    next.deinit();
}

/// The subagent chain of a subagent that this session starts, by the policy in force
/// (`layers.subagent_chain`).
pub fn subagent_chain(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    own: []const u8,
    diagnostics: *layers.ChainDiagnostics,
) layers.ChainError![]const u8 {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    return layers.subagent_chain(arena, &gate.policy, own, diagnostics);
}

/// The seam the coordinator gets a start's subagent chain from.
pub fn chain_source(gate: *PolicyGate) layers.ChainSource {
    return .{ .context = gate, .chain_fn = chain_of };
}

fn chain_of(
    context: *anyopaque,
    arena: std.mem.Allocator,
    own: []const u8,
    diagnostics: *layers.ChainDiagnostics,
) layers.ChainError![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(context));
    return gate.subagent_chain(arena, own, diagnostics);
}

/// True when a policy layer has rules, denied capabilities, or does not parse; the floor does not
/// count.
pub fn layered(gate: *PolicyGate) bool {
    if (!gate.is_enabled()) return false;
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    if (gate.policy.deny_caps_all.count() > 0) return true;
    for (action.TEXT_LAYERS) |layer| {
        if (gate.policy.ranges.get(layer).count > 0 or gate.policy.closed.contains(layer))
            return true;
    }
    return false;
}

/// The pre-run check of a script's literal calls: the refusal text, or "" when the script
/// may run. Each refused call writes one audit row with `call_id`.
pub fn prerun(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    calls: []const prerun_module.LiteralCall,
    call_id: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (gate.active_mode() == .off) return "";
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    const result = try prerun_module.prerun(
        arena,
        gate.io,
        &gate.policy,
        calls,
        gate.session,
        try gate.resolver_now(arena),
        list.grants(),
        gate.runs,
        call_id,
        .{ .guide = &gate.guide, .subagent = gate.session != .main, .on = gate.guide_on },
    );
    if (gate.db) |db| _ = prerun_module.write_audit(
        db,
        arena,
        &result,
        gate.clock.wall_ms(),
        gate.run,
    ) catch 0;
    return result.text;
}

/// Background file reads must not ask for approval or create an unanswered audit row.
pub fn allows_read(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error!bool {
    if (!gate.is_enabled()) return true;
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    return check_module.allows_canonical_read(
        arena,
        &gate.policy,
        path,
        try gate.resolver_now(arena),
        list.grants(),
    );
}

pub const ReadRoots = check_module.ReadRoots;

/// The roots of `allows_read_in`, resolved once for the paths of one call (a search lists
/// many). The caller keeps them in that call's arena: they never outlive the call.
pub fn read_roots(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error!ReadRoots {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    return check_module.read_roots(arena, &gate.policy, try gate.resolver_now(arena));
}

/// `allows_read` with the roots that `read_roots` gave earlier in the same call.
pub fn allows_read_in(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    roots: *const ReadRoots,
    path: []const u8,
) std.mem.Allocator.Error!bool {
    if (!gate.is_enabled()) return true;
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    return check_module.allows_read_in(
        arena,
        &gate.policy,
        path,
        try gate.resolver_now(arena),
        roots,
        list.grants(),
    );
}

/// Negative rg globs for a search rooted inside the workspace. Null means the decision needs
/// file metadata, a grant, or layer precedence which a negative glob cannot represent.
pub fn search_excludes(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    root: []const u8,
) std.mem.Allocator.Error!?[]const []const u8 {
    if (!gate.is_enabled()) return &.{};
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const policy = &gate.policy;
    if (!path_inside(root, policy.roots.workspace)) return null;
    if (policy.closed.count() != 0) return null;
    var exclusions: std.ArrayList([]const u8) = .empty;
    var allow = false;
    var deny = false;
    for (policy.rules) |rule| {
        if (rule.kind != .file_read) continue;
        const end = rule.glob_start + rule.glob_count;
        for (policy.globs[rule.glob_start..end]) |glob| {
            const head = std.mem.trimEnd(u8, glob.text[0..glob.head], "/");
            // A candidate glob cannot prevent rg from loading an ignore file.
            if (rule.decision != .allow) {
                const leaf = std.fs.path.basename(glob.text);
                const controls = [_][]const u8{
                    ".ignore",
                    ".gitignore",
                    ".rgignore",
                    ".git/info/exclude",
                };
                for (controls) |control| {
                    if (!rules_module.glob_match(leaf, std.fs.path.basename(control))) continue;
                    if (head.len == 0 or path_inside(head, root) or
                        path_inside(root, head)) return null;
                    // An ignore file above a nested search root also controls traversal.
                    var parent = std.fs.path.dirname(root);
                    while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
                        if (glob.match(try std.fs.path.join(arena, &.{ dir, control })))
                            return null;
                    }
                }
            }
            if (head.len != 0 and !path_inside(root, head) and
                !path_inside(head, root)) continue;
            switch (rule.decision) {
                .ask => return null,
                .allow => allow = true,
                .deny => {
                    if (rule.layer != .floor) deny = true;
                    const tail = glob.text[glob.head..];
                    const path = if (path_inside(glob.text, root))
                        std.mem.trimStart(u8, glob.text[root.len..], "/")
                    else if (std.mem.startsWith(u8, glob.text, "**/"))
                        glob.text
                    else if (std.mem.startsWith(u8, tail, "**/") and
                        std.mem.findScalar(u8, tail[3..], '/') == null and
                        path_inside(root, head))
                        tail
                    else
                        return null;
                    if (path.len == 0 or std.mem.findAny(u8, path, "|{}[]?!\\") != null)
                        return null;
                    try exclusions.append(arena, try arena.print("!/{s}", .{path}));
                },
            }
        }
    }
    // An allow in another layer can shadow a deny. Only the full check can settle it.
    if (allow and deny) return null;
    return exclusions.items;
}

/// A Scout scan does not ask or write an audit row for each path it visits.
/// If a hard lock refuses the path, Scout supplies its own result prefix.
pub fn scout_read_refusal(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (!gate.is_enabled()) return "";
    var memory: std.heap.ArenaAllocator = .init(gate.gpa);
    defer memory.deinit();
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const reason = try check_module.scout_read_lock(
        memory.allocator(),
        &gate.policy,
        try gate.resolver_now(memory.allocator()),
        path,
    );
    return if (reason.len == 0) "" else arena.dupe(u8, reason);
}

fn preview_call(context: ?*anyopaque, call: agent_module.ToolCall) bool {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    if (gate.active_mode() == .off) return true;
    var scratch: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch.deinit();
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    const resolver = gate.resolver_now(scratch.allocator()) catch return false;
    const call_in: check_module.Call = .{
        .tool = call.name,
        .args = call.args,
        .id = call.id,
        .runs = gate.runs,
    };
    const result = (if (gate.policy.enabled == .off and gate.policy.mode == .read_only)
        check_module.check_read_only(
            scratch.allocator(),
            &gate.policy,
            call_in,
            gate.session,
            resolver,
            list.grants(),
        )
    else
        check_module.check_call(
            scratch.allocator(),
            gate.io,
            &gate.policy,
            call_in,
            gate.session,
            resolver,
            list.grants(),
        )) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    return result.decision == .allow;
}

fn check_call(context: ?*anyopaque, call: agent_module.ToolCall) agent_module.GateResult {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.decide(call, .model) catch .{ .deny = OUT_OF_MEMORY_TEXT };
}

fn check_bound_call(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    call: agent_module.ToolCall,
) agent_module.BoundResult {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.decide_bound(arena, call, .model) catch .{
        .result = .{ .deny = OUT_OF_MEMORY_TEXT },
    };
}

fn post_call(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    call: agent_module.ToolCall,
) agent_module.Posted {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.post(arena, call) catch .{ .result = .{ .deny = OUT_OF_MEMORY_TEXT } };
}

fn post_bound_call(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    call: agent_module.ToolCall,
) agent_module.BoundPosted {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    return gate.post_bound(arena, call) catch .{
        .result = .{ .result = .{ .deny = OUT_OF_MEMORY_TEXT } },
    };
}

/// Always-on security floor active even when `policy_enabled=off`: decodes the shell command
/// of a bash call (`command`, `cmd`, or `argv`, with its `cwd`) and blocks any form that reaches
/// `~/.ymir/env*` after unquoting; records an audit row when `gate.db` is available.
fn check_always_on_env_lock(gate: *PolicyGate, call: agent_module.ToolCall) ?[]const u8 {
    if (!check_module.is_bash(call.name)) return null;
    if (call.args.len == 0) return null;
    var scratch: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const shell = shell_call_of(arena, call.args, gate.roots.workspace) catch
        return OUT_OF_MEMORY_TEXT;
    const command = shell.command orelse return null;
    const hit = (shell_redirect.check_ymir_env_lock(arena, command, .{
        .cwd = shell.cwd,
        .home = gate.roots.home,
        .io = gate.io,
    }) catch return OUT_OF_MEMORY_TEXT) orelse return null;
    if (gate.db) |db| {
        const subject = arena.print("exec {s}", .{command}) catch command;
        _ = audit.write_env_lock(db, .{
            .at_ms = gate.clock.wall_ms(),
            .run = gate.run,
            .call_id = call.id,
            .tool = call.name,
            .action = subject,
            .reason = hit.reason,
        }) catch |err| std.log.warn("policy: no env_lock row: {t}", .{err});
    }
    return shell_redirect.env_lock_why(hit.reason);
}

const ShellCall = struct { command: ?[]const u8 = null, cwd: []const u8 };

/// The decoded shell command and working folder of bash call arguments (JSON).
fn shell_call_of(
    arena: std.mem.Allocator,
    args_json: []const u8,
    workspace: []const u8,
) std.mem.Allocator.Error!ShellCall {
    const fallback: ShellCall = .{ .cwd = workspace };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fallback,
        };
    const obj = switch (root) {
        .object => |o| o,
        else => return fallback,
    };
    var out = fallback;
    for ([_][]const u8{ "cwd", "dir" }) |key| {
        const v = obj.get(key) orelse continue;
        if (v != .string or v.string.len == 0) continue;
        out.cwd = if (std.fs.path.isAbsolute(v.string) or workspace.len == 0)
            v.string
        else
            try std.fs.path.join(arena, &.{ workspace, v.string });
        break;
    }
    for ([_][]const u8{ "command", "cmd" }) |key| {
        const v = obj.get(key) orelse continue;
        if (v == .string and v.string.len > 0) {
            out.command = v.string;
            return out;
        }
    }
    const argv_v = obj.get("argv") orelse return out;
    if (argv_v != .array) return out;
    var argv: std.ArrayList([]const u8) = .empty;
    for (argv_v.array.items) |item| {
        if (item == .string) try argv.append(arena, item.string);
    }
    if (argv.items.len > 0) out.command = try shell_redirect.argv_command(arena, argv.items);
    return out;
}

fn settle_call(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    pending: *anyopaque,
) agent_module.GateResult {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    const asked: *Asked = @ptrCast(@alignCast(pending));
    const bound = gate.ask_settle_bound(arena, asked) catch return .{ .deny = OUT_OF_MEMORY_TEXT };
    if (bound.write_target) |t| {
        var copy = t;
        copy.deinit(gate.io);
    }
    return bound.result;
}

fn settle_bound_call(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    pending: *anyopaque,
) agent_module.BoundResult {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    const asked: *Asked = @ptrCast(@alignCast(pending));
    return gate.ask_settle_bound(arena, asked) catch .{
        .result = .{ .deny = OUT_OF_MEMORY_TEXT },
    };
}

fn discard_bound_call(context: ?*anyopaque, pending: *anyopaque) void {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    const asked: *Asked = @ptrCast(@alignCast(pending));
    if (asked.write_target) |*target| target.deinit(gate.io);
    asked.write_target = null;
}

fn sandbox_call(context: ?*anyopaque, call: agent_module.ToolCall) void {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    gate.write_sandbox_deny(call) catch |err| switch (err) {
        error.OutOfMemory => std.log.warn("policy: no sandbox_deny row: out of memory", .{}),
    };
}

/// Fail-closed human-only credential egress approval settlement through `PolicyGate`.
/// Even when `gate.mode_override == .full`, ONLY `answered_by == "user"` may approve.
/// Writes one redacted `policy_event` row to `gate.db` (if present).
pub fn settle_credential_egress(
    gate: *PolicyGate,
    gpa: std.mem.Allocator,
    req: approval.CredentialEgressRequest,
    reply_in: approval.Reply,
) approval.CredentialApprovalError!approval.CredentialApprovalOutcome {
    var effective = req;
    if (effective.run_id.len == 0) effective.run_id = gate.run;
    return approval.settle_credential_egress(
        gate.db,
        gpa,
        gate.clock.wall_ms(),
        effective,
        reply_in,
    );
}

/// The `sandbox_deny` row of a bash call that the OS sandbox refused: its first exec action,
/// else its first action, else the tool and its command. Best effort, as every audit row.
fn write_sandbox_deny(
    gate: *PolicyGate,
    call: agent_module.ToolCall,
) std.mem.Allocator.Error!void {
    if (!check_module.is_bash(call.name)) return;
    const db = gate.db orelse return;
    var scratch: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const found = try check_module.actions_of(arena, &gate.policy, .{
        .tool = call.name,
        .args = call.args,
        .id = call.id,
        .runs = gate.runs,
    }, try gate.resolver_now(arena));
    var chosen: ?action.Action = if (found.actions.len > 0) found.actions[0] else null;
    for (found.actions) |item| {
        if (item.kind != .exec) continue;
        chosen = item;
        break;
    }
    var subject: []const u8 = "";
    if (chosen) |item| {
        subject = try arena.print("{s} {s}", .{ action.kind_word(item.kind), item.target });
    } else {
        const Args = struct { command: []const u8 = "" };
        const parsed = std.json.parseFromSliceLeaky(Args, arena, call.args, .{
            .ignore_unknown_fields = true,
        }) catch Args{};
        subject = if (parsed.command.len == 0)
            call.name
        else
            try arena.print("{s} {s}", .{ call.name, parsed.command });
    }
    _ = audit.write(db, .{
        .at_ms = gate.clock.wall_ms(),
        .run = gate.run,
        .call_id = call.id,
        .tool = call.name,
        .action = subject,
        .decision = .sandbox_deny,
        .layer = "sandbox",
    }) catch |err| return std.log.warn("policy: no sandbox_deny row: {t}", .{err});
}

fn check_user(context: ?*anyopaque, call: agent_module.ToolCall) agent_module.GateResult {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    if (gate.active_mode() == .off) return .allow;
    return gate.decide(call, .user) catch .{ .deny = OUT_OF_MEMORY_TEXT };
}

/// Who made the call: a refusal of the model's call may get the guide line.
pub const Caller = enum { model, user };

/// A subagent's ask on its way up: the request, its audit row, the question and the wait.
const Up = struct {
    body: approval.Body,
    audit_id: i64,
    /// The asked action: `<kind> <target>`.
    asked: []const u8,
    /// `the <layer> policy rule "<rule>"`.
    rule_line: []const u8,
    /// The policy's ask timeout and what an ask whose next hop has no user does.
    timeout_ms: u32,
    unattended: approval.Unattended,
    /// The stop of the asking turn: a stop ends the wait at once, as a deny.
    stop: ?*const std.atomic.Value(bool),
    /// Bound write target held open while waiting for the parent's approval answer.
    write_target: ?WriteTarget = null,
    needs_write_target: bool = false,
    resolved_path: []const u8 = "",
};

const Decided = union(enum) {
    result: agent_module.BoundResult,
    up: Up,
};

/// A subagent's ask that went up: its row, or the answer that came at once.
const Asked = struct {
    up: Up,
    nonce: [approval.NONCE_HEX_BYTES]u8,
    begun: approval.Begin,
    write_target: ?WriteTarget = null,
    needs_write_target: bool = false,
    resolved_path: []const u8 = "",
};

const MISSING_HANDLE_DENY = "Blocked by a hard lock: cannot bind write target to its parent folder";

/// The decision on one call; the texts are valid until the next call. A subagent's ask
/// waits for its chain's answer without the gate's lock.
pub fn decide(
    gate: *PolicyGate,
    tool_call: agent_module.ToolCall,
    caller: Caller,
) std.mem.Allocator.Error!agent_module.GateResult {
    switch (gate.active_mode()) {
        .off => {
            if (gate.check_always_on_env_lock(tool_call)) |why| return .{ .deny = why };
            return .allow;
        },
        .read_only => {
            if (gate.check_always_on_env_lock(tool_call)) |why| return .{ .deny = why };
        },
        .on => {},
    }
    var scratch_state: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch_state.deinit();
    const bound = try gate.decide_inner(scratch_state.allocator(), null, tool_call, caller);
    return bound.result;
}

/// Decision that binds an open `WriteTarget` handle in `target_arena` for native file writes.
pub fn decide_bound(
    gate: *PolicyGate,
    target_arena: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    caller: Caller,
) std.mem.Allocator.Error!agent_module.BoundResult {
    switch (gate.active_mode()) {
        .off => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .deny = why } };
            }
            return .{ .result = .allow };
        },
        .read_only => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .deny = why } };
            }
        },
        .on => {},
    }
    var scratch_state: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch_state.deinit();
    return gate.decide_inner(scratch_state.allocator(), target_arena, tool_call, caller);
}
fn decide_inner(
    gate: *PolicyGate,
    scratch: std.mem.Allocator,
    target_arena: ?std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    caller: Caller,
) std.mem.Allocator.Error!agent_module.BoundResult {
    var lock: []const u8 = "";
    gate.mutex.lockUncancelable(gate.io);
    const decided = gate.decide_locked(scratch, target_arena, tool_call, caller, &lock);
    gate.mutex.unlock(gate.io);
    switch (try decided) {
        .result => |bound| {
            if (bound.result == .deny) {
                if (bound.write_target) |t| {
                    var copy = t;
                    copy.deinit(gate.io);
                }
                return .{ .result = bound.result };
            }
            return .{
                .result = bound.result,
                .write_target = bound.write_target,
                .resolved_path = bound.resolved_path,
            };
        },
        .up => |up| {
            var posted_up = up;
            errdefer if (posted_up.write_target) |*t| t.deinit(gate.io);
            const asked = try gate.ask_post(scratch, posted_up);
            posted_up.write_target = null;
            return gate.ask_settle_bound(scratch, asked);
        },
    }
}

/// The hard lock on a path under a library root (`tool` reads it). Empty: the read may go on.
pub fn library_read_refusal(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    _: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    return gate.scout_read_refusal(arena, path);
}

/// The decision on one call of a batch: a subagent's ask is posted, and `ask_settle` waits
/// for its answer. The pending ask lives in `arena`; the other texts are valid until the
/// next call.
pub fn post(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
) std.mem.Allocator.Error!agent_module.Posted {
    switch (gate.active_mode()) {
        .off => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .deny = why } };
            }
            return .{ .result = .allow };
        },
        .read_only => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .deny = why } };
            }
        },
        .on => {},
    }
    return switch (try gate.post_inner(arena, null, tool_call)) {
        .result => |bound| .{ .result = bound.result },
        .pending => |pending| .{ .pending = pending },
    };
}

pub fn post_bound(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
) std.mem.Allocator.Error!agent_module.BoundPosted {
    switch (gate.active_mode()) {
        .off => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .result = .{ .deny = why } } };
            }
            return .{ .result = .{ .result = .allow } };
        },
        .read_only => {
            if (gate.check_always_on_env_lock(tool_call)) |why| {
                return .{ .result = .{ .result = .{ .deny = why } } };
            }
        },
        .on => {},
    }
    return gate.post_inner(arena, arena, tool_call);
}

fn post_inner(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    target_arena: ?std.mem.Allocator,
    tool_call: agent_module.ToolCall,
) std.mem.Allocator.Error!agent_module.BoundPosted {
    var lock: []const u8 = "";
    gate.mutex.lockUncancelable(gate.io);
    const decided = gate.decide_locked(arena, target_arena, tool_call, .model, &lock);
    gate.mutex.unlock(gate.io);
    switch (try decided) {
        .result => |bound| {
            if (bound.result == .deny) {
                if (bound.write_target) |t| {
                    var copy = t;
                    copy.deinit(gate.io);
                }
                return .{ .result = .{ .result = bound.result } };
            }
            return .{ .result = .{
                .result = bound.result,
                .write_target = bound.write_target,
                .resolved_path = bound.resolved_path,
            } };
        },
        .up => |up| {
            var posted_up = up;
            errdefer if (posted_up.write_target) |*t| t.deinit(gate.io);
            const asked = try gate.ask_post(arena, posted_up);
            posted_up.write_target = null;
            return .{ .pending = asked };
        },
    }
}

const NativeWriteTool = enum { write, edit };

fn is_native_write(name: []const u8) bool {
    return std.meta.stringToEnum(NativeWriteTool, name) != null;
}

fn dupe_read_target(
    target_arena: ?std.mem.Allocator,
    outcome: *const check_module.Outcome,
) std.mem.Allocator.Error![]const u8 {
    const ta = target_arena orelse return "";
    if (outcome.actions.len == 1 and outcome.actions[0].kind == .file_read) {
        return ta.dupe(u8, outcome.actions[0].target);
    }
    return "";
}

fn decide_locked(
    gate: *PolicyGate,
    scratch: std.mem.Allocator,
    target_arena: ?std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    caller: Caller,
    /// The hard lock of a refused call, in `scratch`; empty: none.
    lock: *[]const u8,
) std.mem.Allocator.Error!Decided {
    const arena = gate.results_arena(.reset);
    // The audit row names a script's call as the client sees it: <script call>/<number>.
    const call: check_module.Call = .{
        .tool = tool_call.name,
        .args = tool_call.args,
        .id = if (tool_call.number > 0)
            try arena.print("{s}/{d}", .{ tool_call.id, tool_call.number })
        else
            tool_call.id,
        .runs = gate.runs,
    };
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    const read_only_only = gate.policy.enabled == .off and gate.policy.mode == .read_only;
    const keep_handle = !read_only_only and
        target_arena != null and
        is_native_write(tool_call.name);
    var outcome = if (read_only_only)
        try check_module.check_read_only(
            arena,
            &gate.policy,
            call,
            gate.session,
            try gate.resolver_now(arena),
            list.grants(),
        )
    else
        try check_module.check_call_bound(
            arena,
            gate.io,
            &gate.policy,
            call,
            gate.session,
            try gate.resolver_now(arena),
            list.grants(),
            keep_handle,
        );
    var target_handed_off = false;
    defer if (!target_handed_off) {
        if (outcome.write_target) |*t| t.deinit(gate.io);
    };
    if (outcome.decision == .deny and outcome.verdict.lock.len > 0)
        lock.* = try scratch.dupe(u8, outcome.verdict.lock);
    if (try gate.sandbox_skips(arena, tool_call, &outcome)) {
        return .{ .result = .{ .result = .allow } };
    }
    if (tool_call.ask_denied and outcome.decision == .ask) {
        // Record a closed denial, not an ask that will never receive an answer.
        outcome.decision = .deny;
        _ = try gate.write_audit(arena, call, &outcome);
        return .{ .result = .{ .result = .{
            .deny = try check_module.ask_denied_text(arena, gate.policy.mode, outcome.verdict),
        } } };
    }
    if (outcome.decision == .allow) {
        if (keep_handle and outcome.write_target == null) {
            return .{ .result = .{ .result = .{ .deny = MISSING_HANDLE_DENY } } };
        }
        const resolved_path = try dupe_read_target(target_arena, &outcome);
        const bound = if (outcome.write_target) |t|
            try t.dupe_paths(target_arena.?)
        else
            null;
        target_handed_off = true;
        return .{ .result = .{
            .result = .allow,
            .write_target = bound,
            .resolved_path = resolved_path,
        } };
    }
    if (outcome.verdict.layer == .inline_code) {
        // Its own text names what to use instead: no guide line, the same for the user.
        _ = try gate.write_audit(arena, call, &outcome);
        return .{ .result = .{ .result = .{ .deny = outcome.text } } };
    }
    if (gate.session == .subagent and gate.asker != null and outcome.decision == .deny and
        outcome.verdict.decision == .ask)
    {
        if (keep_handle and outcome.write_target == null) {
            return .{ .result = .{ .result = .{ .deny = MISSING_HANDLE_DENY } } };
        }
        // The ask goes up: its audit row is an ask that the chain's answer closes.
        var as_ask = outcome;
        as_ask.decision = .ask;
        var up = try up_of(
            scratch,
            tool_call,
            &outcome,
            try gate.write_audit(arena, call, &as_ask),
            gate.policy.ask_timeout_ms,
            gate.policy.unattended,
        );
        up.needs_write_target = keep_handle;
        up.resolved_path = try dupe_read_target(target_arena, &outcome);
        if (outcome.write_target) |t| {
            up.write_target = try t.dupe_paths(target_arena.?);
            target_handed_off = true;
        }
        return .{ .up = up };
    }
    const audit_id = try gate.write_audit(arena, call, &outcome);
    if (outcome.decision == .deny) return .{ .result = .{ .result = .{ .deny = switch (caller) {
        .model => try gate.guided(arena, &outcome),
        .user => outcome.text,
    } } } };
    if (keep_handle and outcome.write_target == null) {
        return .{ .result = .{ .result = .{ .deny = MISSING_HANDLE_DENY } } };
    }
    assert(gate.session == .main);
    assert(outcome.verdicts.len == outcome.actions.len);
    var asked: std.ArrayList(u8) = .empty;
    var asked_count: u32 = 0;
    for (outcome.actions, outcome.verdicts) |item, verdict| {
        if (verdict.decision != .ask) continue;
        if (asked_count >= check_module.GRANTS_MAX) break;
        asked_count += 1;
        try asked.appendSlice(arena, action.kind_word(item.kind));
        try asked.append(arena, ' ');
        try asked.appendSlice(arena, item.target);
        try asked.append(arena, 0);
    }
    // The mode's ask is a card with once and deny; a rule's ask names its layer and rule.
    const policy_line = if (outcome.verdict.layer == .mode)
        ""
    else
        try arena.print(
            "The {s} policy asks: {s}",
            .{ action.layer_name(outcome.verdict.layer), outcome.verdict.rule },
        );
    const resolved_path = try dupe_read_target(target_arena, &outcome);
    const bound = if (outcome.write_target) |t|
        try t.dupe_paths(target_arena.?)
    else
        null;
    target_handed_off = true;
    return .{ .result = .{
        .result = .{ .ask = .{
            .call_id = tool_call.id,
            .tool = tool_call.name,
            .what = try what_of(arena, tool_call.args),
            .policy = policy_line,
            .audit_id = audit_id,
            .asked = asked.items,
            .refused = try check_module.ask_denied_text(arena, gate.policy.mode, outcome.verdict),
        } },
        .write_target = bound,
        .resolved_path = resolved_path,
    } };
}

/// H20: in ask mode, a bash call that only the mode asks runs without the card when it really
/// runs in the OS sandbox: what it writes stays in the project, its worktrees, the temp dir
/// and tool caches. `sandbox_bash` says which calls: all, only a read-only command, or none.
/// The policy's ask and deny rules and the hard locks decide first. With the sandbox's
/// network on, a command that reaches the network by what it is still asks.
fn sandbox_skips(
    gate: *const PolicyGate,
    arena: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    outcome: *const check_module.Outcome,
) std.mem.Allocator.Error!bool {
    if (!check_module.is_bash(tool_call.name)) return false;
    if (outcome.verdict.decision != .ask or outcome.verdict.layer != .mode) return false;
    if (outcome.verdict.lock.len > 0) return false;
    for (outcome.verdicts) |verdict| switch (verdict.decision) {
        .allow => {},
        .ask => if (verdict.layer != .mode) return false,
        .deny => return false,
    };
    const rule = gate.sandbox_rule() orelse return false;
    if (!try sandbox_bash_free(arena, rule, tool_call.args)) return false;
    const command = try command_of(arena, tool_call.args) orelse return false;
    return !try net_touch(arena, gate.policy.sandbox_net, command);
}

/// The `sandbox_bash` rule when a bash call really runs sandboxed; null: it does not (the
/// switch is off, no backend works, or the sandbox is nested), so the mode asks.
fn sandbox_rule(gate: *const PolicyGate) ?layers.SandboxBash {
    const sandbox_switch = gate.sandbox_switch orelse return null;
    if (!gate.sandbox_active) return null;
    if (!sandbox_switch.on()) return null;
    return gate.policy.sandbox_bash;
}

/// Whether a bash call (its JSON args) skips the ask mode's card under `rule`; null: it does
/// not run sandboxed.
pub fn sandbox_bash_free(
    arena: std.mem.Allocator,
    rule: ?layers.SandboxBash,
    args: []const u8,
) std.mem.Allocator.Error!bool {
    const given = rule orelse return false;
    return switch (given) {
        .all => true,
        .read => looks_only(try command_of(arena, args) orelse return false),
        .ask => false,
    };
}

/// The `command` of a bash call's JSON args; null: the args do not parse.
fn command_of(arena: std.mem.Allocator, args: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const Args = struct { command: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky(
        Args,
        arena,
        args,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parsed.command;
}

/// Programs that only look.
const READ_ONLY_COMMANDS = [_][]const u8{
    "ls",         "cat",       "head",       "tail",    "wc",       "grep",
    "rg",         "find",      "fd",         "git log", "git show", "git diff",
    "git status", "git blame", "git branch", "pwd",     "echo",     "which",
    "stat",       "file",      "tree",       "du",      "df",       "ps",
    "env",        "date",      "uname",
};

/// A command that reads by its shape: a known read-only program, with no redirect, chain,
/// pipe or substitution.
pub fn looks_only(command: []const u8) bool {
    const text = std.mem.trim(u8, command, &std.ascii.whitespace);
    if (std.mem.findAny(u8, text, ">;&|$`(") != null) return false;
    for (READ_ONLY_COMMANDS) |head| {
        if (!std.mem.startsWith(u8, text, head)) continue;
        if (text.len == head.len or text[head.len] == ' ') return true;
    }
    return false;
}

/// Commands that reach the network by what they are (exec patterns, `rules.exec_match`).
const SANDBOX_NET_EXECS = [_][]const u8{
    "curl *",                                "wget *",                  "ssh *",
    "scp *",                                 "sftp *",                  "rsync *",
    "nc *",                                  "ncat *",                  "netcat *",
    "telnet *",                              "ftp *",                   "http *",
    "https *",                               "xh *",                    "gh *",
    "git push|pull|fetch|clone|ls-remote *", "npm|pnpm|yarn publish *", "cargo publish *",
    "docker push|pull|login *",
};

/// Whether a simple command of `command` reaches the network while `net` lets it (on).
pub fn net_touch(
    arena: std.mem.Allocator,
    net: layers.SandboxNet,
    command: []const u8,
) std.mem.Allocator.Error!bool {
    switch (net) {
        .off, .localhost, .allowlist => return false,
        .on => {},
    }
    const parsed = try bash_parse.parse(arena, command, .{ .cwd = "/" });
    for (parsed.actions) |item| {
        if (item.kind != .exec) continue;
        for (SANDBOX_NET_EXECS) |pattern| {
            if (rules_module.exec_match(pattern, item.target)) return true;
        }
    }
    return false;
}

/// Posts the ask for the subagent's parent and does not wait; nobody to ask is an answer at
/// once.
fn ask_post(gate: *PolicyGate, scratch: std.mem.Allocator, up: Up) std.mem.Allocator.Error!*Asked {
    const asker = gate.asker.?;
    const asked = try scratch.create(Asked);
    var up_clean = up;
    const write_target = up.write_target;
    up_clean.write_target = null;
    asked.* = .{
        .up = up_clean,
        .nonce = undefined,
        .begun = undefined,
        .write_target = write_target,
        .needs_write_target = up.needs_write_target,
        .resolved_path = up.resolved_path,
    };
    const nonce = approval.nonce_new(gate.io, &asked.nonce);
    // The body carries the asker's deadline: the holder's queue ends the ask there too.
    const asked_at = gate.clock.wall_ms();
    var body = up.body;
    body.deadline = asked_at + up.timeout_ms;
    asked.begun = approval.begin(
        asker.db,
        scratch,
        asked_at,
        gate.run,
        nonce,
        body,
        up.unattended,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |rest| .{ .answered = table_failed(up, rest) },
    };
    return asked;
}

/// Waits for the answer to a posted ask: allow runs the call, anything else is a deny that
/// names who answered. The audit row gets the answer.
fn ask_settle_bound(
    gate: *PolicyGate,
    scratch: std.mem.Allocator,
    asked: *Asked,
) std.mem.Allocator.Error!agent_module.BoundResult {
    const asker = gate.asker.?;
    const up = asked.up;
    var target_handed_off = false;
    defer if (!target_handed_off) {
        if (asked.write_target) |*t| t.deinit(gate.io);
        asked.write_target = null;
    };
    const got = switch (asked.begun) {
        .answered => |got| got,
        .posted => |id| approval.settle(
            asker.db,
            scratch,
            gate.io,
            gate.clock,
            id,
            gate.run,
            &asked.nonce,
            .{
                .unattended = up.unattended,
                .timeout_ms = up.timeout_ms,
            },
            up.stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |rest| table_failed(up, rest),
        },
    };
    if (up.audit_id != 0) if (gate.db) |db| {
        audit.write_answer(
            db,
            up.audit_id,
            got.answer,
            got.by,
            gate.clock.wall_ms(),
        ) catch |err| std.log.warn("policy: the audit answer was not written: {t}", .{err});
    };
    if (got.allowed()) {
        if (asked.needs_write_target and asked.write_target == null) {
            return .{ .result = .{ .deny = MISSING_HANDLE_DENY } };
        }
        const target = asked.write_target;
        asked.write_target = null;
        target_handed_off = true;
        return .{
            .result = .allow,
            .write_target = target,
            .resolved_path = asked.resolved_path,
        };
    }
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    return .{ .result = .{ .deny = try up_text(gate.results_arena(.keep), up, got) } };
}

/// The arena of the calling thread's check texts; `.reset` starts a new check. Call it with
/// the mutex held. The texts stay valid until the next check of the same thread, or until
/// `RESULT_THREADS_MAX` other threads checked after it.
fn results_arena(gate: *PolicyGate, start: enum { reset, keep }) std.mem.Allocator {
    const thread = std.Thread.getCurrentId();
    gate.results_clock += 1;
    var chosen: *Results = &gate.results[0];
    for (&gate.results) |*results| {
        if (results.thread == thread) {
            chosen = results;
            break;
        }
        if (results.used_at < chosen.used_at) chosen = results;
    }
    if (chosen.thread != thread) {
        // A new thread: no text of the oldest thread's check is read any more.
        _ = chosen.arena.reset(.retain_capacity);
        chosen.thread = thread;
    }
    chosen.used_at = gate.results_clock;
    switch (start) {
        .reset => _ = chosen.arena.reset(.retain_capacity),
        .keep => {},
    }
    assert(chosen.thread == thread);
    return chosen.arena.allocator();
}

/// The answer when the approval table fails: a deny.
fn table_failed(up: Up, err: approval.Error) approval.Reply {
    std.log.warn("policy: the approval of call {s} failed: {t}", .{ up.body.call, err });
    return .{ .answer = .deny, .by = approval.BY_POLICY, .note = "the approval table failed" };
}

/// The seam a holder's runner serves its subagent approvals through: this gate's policy
/// and grants answer them.
pub fn approval_server(gate: *PolicyGate) approval.Server {
    return .{ .context = gate, .serve_fn = serve_held, .card_fn = card_of };
}

/// The top's card of a queued row: the rule of this gate's policy that asks (none for a row
/// an escalate entry sent), and its ask timeout. The texts are copies: a swap frees the policy.
fn card_of(
    context: ?*anyopaque,
    arena: std.mem.Allocator,
    body: approval.Body,
) error{OutOfMemory}!approval.CardFacts {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    var facts: approval.CardFacts = .{ .rule = null, .timeout_ms = gate.policy.ask_timeout_ms };
    if (body.escalate == .user) return facts;
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    switch (try approval.decide(arena, &gate.policy, list.grants(), body.actions)) {
        .allow, .deny => {},
        .ask => |rule| if (rule) |verdict| {
            var copy = verdict;
            copy.rule = try arena.dupe(u8, verdict.rule);
            copy.why = try arena.dupe(u8, verdict.why);
            facts.rule = copy;
        },
    }
    return facts;
}

fn serve_held(
    context: ?*anyopaque,
    db: sqlite.Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    holder: []const u8,
    parent: []const u8,
) approval.Error![]approval.ForUser {
    const gate: *PolicyGate = @ptrCast(@alignCast(context.?));
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    const rows = try approval.serve(
        db,
        arena,
        now_ms,
        .{ .id = holder, .parent = parent, .policy = &gate.policy, .grants = list.grants() },
    );
    // The rule texts live in the policy, which a swap frees: the card gets copies.
    for (rows) |*row| if (row.rule) |*rule| {
        rule.rule = try arena.dupe(u8, rule.rule);
        rule.why = try arena.dupe(u8, rule.why);
    };
    return rows;
}

/// A deny's text, with the guide line the first time this session refuses by its rule. A
/// hard lock's text stays as it is, and so does an ask with no one to answer it: a later ask
/// of the same rule may be allowed.
fn guided(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    outcome: *const check_module.Outcome,
) std.mem.Allocator.Error![]const u8 {
    const verdict = outcome.verdict;
    if (verdict.rule.len == 0 or verdict.lock.len > 0 or verdict.layer == .mode or
        verdict.decision == .ask)
    {
        return outcome.text;
    }
    const key = try std.mem.concat(
        arena,
        u8,
        &.{ action.layer_name(verdict.layer), "\x00", verdict.rule },
    );
    const line = gate.guide.line(
        key,
        gate.session != .main,
        gate.guide_on,
    ) orelse return outcome.text;
    return std.mem.concat(arena, u8, &.{ outcome.text, "\n", line });
}

/// Best effort: a failed insert loses the row and nothing else.
fn write_audit(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    call: check_module.Call,
    outcome: *const check_module.Outcome,
) std.mem.Allocator.Error!i64 {
    const db = gate.db orelse return 0;
    const row = (try check_module.audit_row(
        call,
        outcome,
        gate.clock.wall_ms(),
        gate.run,
        arena,
    )) orelse return 0;
    return audit.write(db, row) catch 0;
}

/// The request of a subagent's ask: the call, what it does and its asked actions.
fn up_of(
    scratch: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    outcome: *const check_module.Outcome,
    audit_id: i64,
    timeout_ms: u32,
    unattended: approval.Unattended,
) std.mem.Allocator.Error!PolicyGate.Up {
    assert(outcome.verdicts.len == outcome.actions.len);
    var actions: std.ArrayList([]const u8) = .empty;
    for (outcome.actions, outcome.verdicts) |item, verdict| {
        if (verdict.decision != .ask) continue;
        if (actions.items.len >= approval.ACTIONS_MAX) break;
        try actions.append(scratch, try scratch.print(
            "{s} {s}",
            .{ action.kind_word(item.kind), item.target },
        ));
    }
    return .{
        .body = .{
            .call = tool_call.id,
            .tool = tool_call.name,
            .what = try what_of(scratch, tool_call.args),
            .actions = actions.items,
        },
        .audit_id = audit_id,
        .asked = try scratch.print(
            "{s} {s}",
            .{ action.kind_word(outcome.subject.kind), outcome.subject.target },
        ),
        .rule_line = try scratch.print(
            "the {s} policy rule \"{s}\"",
            .{ action.layer_name(outcome.verdict.layer), outcome.verdict.rule },
        ),
        .timeout_ms = timeout_ms,
        .unattended = unattended,
        .stop = tool_call.stop,
    };
}

/// The model's text of a subagent's ask that the chain did not allow: who said no, and the rule.
fn up_text(
    arena: std.mem.Allocator,
    up: Up,
    got: approval.Reply,
) std.mem.Allocator.Error![]const u8 {
    return switch (got.answer) {
        .timeout => arena.print(
            "Blocked: nobody answered the approval in time, so the ask is a deny ({s}).",
            .{up.rule_line},
        ),
        .unattended => arena.print(
            "Blocked: no user to ask; the policy needs approval for {s} ({s}).",
            .{ up.asked, up.rule_line },
        ),
        else => {
            const by_user = got.by.len == 0 or std.mem.eql(u8, got.by, approval.BY_USER);
            const who = if (by_user) "the user" else try arena.print("your parent {s}", .{got.by});
            if (got.note.len == 0) {
                return arena.print("Blocked: {s} did not allow it ({s}).", .{ who, up.rule_line });
            }
            return arena.print(
                "Blocked: {s} did not allow it ({s}): {s}",
                .{ who, up.rule_line, got.note },
            );
        },
    };
}

/// What a card shows of a call: its `command` argument, else its `path` argument, else the raw
/// JSON arguments.
pub fn what_of(arena: std.mem.Allocator, args: []const u8) std.mem.Allocator.Error![]const u8 {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return args,
    };
    if (value != .object) return args;
    for ([_][]const u8{ "command", "path" }) |key| {
        const field = value.object.get(key) orelse continue;
        if (field == .string and field.string.len > 0) return field.string;
    }
    return args;
}

/// The policy of a settings stack: each layer's `policy` text, the subagent chain's `chain`
/// (null: none), the mode (`mode_override` first, then the `mode` setting; default auto) and
/// the role.
pub fn load_settings(
    gpa: std.mem.Allocator,
    stack: *const settings_layers.Stack,
    roots: action.Roots,
    mode_override: ?layers.Mode,
    role: layers.Role,
    chain: ?[]const u8,
) std.mem.Allocator.Error!Policy {
    var texts: [action.TEXT_LAYERS.len]?[]const u8 = @splat(null);
    comptime std.debug.assert(action.TEXT_LAYERS[4] == .subagent_chain);
    texts[4] = chain;
    const merged = settings_layers.policy_merge(stack);
    for (merged.slice()) |item| {
        const index: usize = switch (item.from) {
            .global => 0,
            .project_shared => 1,
            .project => 2,
            .session => 3,
            .default => continue,
        };
        texts[index] = item.text;
    }
    var policy = try Policy.load(gpa, &texts, roots);
    errdefer policy.deinit();
    policy.role = role;
    // The inline-code policy reads the project's language from the table in force.
    const arena = policy.arena_state.allocator();
    policy.languages = try settings_languages.of_stack(arena, stack);
    policy.library_roots_file = try settings_layers.library_roots_file(arena, stack);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const bash_value = try settings_layers.merge(scratch.allocator(), stack, "sandbox_bash");
    if (word_of(bash_value.value)) |word| {
        if (std.meta.stringToEnum(layers.SandboxBash, word)) |rule| policy.sandbox_bash = rule;
    }
    const net_value = try settings_layers.merge(scratch.allocator(), stack, "sandbox_net");
    if (word_of(net_value.value)) |word| {
        if (std.meta.stringToEnum(layers.SandboxNet, word)) |net| policy.sandbox_net = net;
    }
    // The merge keeps only checked words; a value that bypassed it keeps the whole floor.
    const level = settings_layers.sandbox_level_of(scratch.allocator(), stack) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownLevel => sandbox_level.Level.default,
        };
    policy.floor_locks = level.floor();
    policy.enabled = try settings_layers.policy_enabled_of(scratch.allocator(), stack);
    policy.default_decision = try settings_layers.policy_default_of(scratch.allocator(), stack);
    const default_setting = try settings_layers.merge(scratch.allocator(), stack, "policy_default");
    if (mode_override) |mode| {
        policy.mode = mode;
        return policy;
    }
    const value = try settings_layers.merge(scratch.allocator(), stack, "mode");
    if (value.value) |text| {
        if (settings_layers.plain_string(text)) |word| {
            if (layers.Mode.parse(word)) |mode| policy.mode = mode;
        }
    }
    if (policy.enabled == .on) {
        const default_explicit = default_setting.from != .default;
        const mode_explicit = value.from != .default;
        if (!mode_explicit) {
            policy.use_policy_default = true;
        } else if (default_explicit and policy.default_decision == .deny and
            policy.mode != .full and policy.mode != .read_only and
            @backingInt(default_setting.from) >= @backingInt(value.from))
        {
            policy.use_policy_default = true;
        }
    }
    return policy;
}

/// The word of a plain JSON string setting; null: none or not a plain string.
fn word_of(value: ?[]const u8) ?[]const u8 {
    return settings_layers.plain_string(value orelse return null);
}
