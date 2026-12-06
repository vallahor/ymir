//! The policy behind the agent seam: every tool call of the agent meets one check here. A deny
//! and an ask each write one audit row; the deny's text goes back to the model, the ask opens
//! the user's card (main session) or goes up the worker's chain (`approval.zig`); with no
//! chain to ask, a worker's ask is a deny with the rule's reason.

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
const secrets_module = @import("../platform/secrets.zig");
const Procs = @import("../harness/procs.zig");
const bash_parse = @import("bash.zig");
const rules_module = @import("rules.zig");
const checks_config = @import("../codemode/checks_config.zig");
const checks_lint = @import("../checks/config.zig");
const WriteTarget = @import("../platform/write_target.zig").WriteTarget;

const Policy = layers.Policy;
pub const Roots = action.Roots;

gpa: std.mem.Allocator,
io: std.Io,
/// Held by a check (the agent's thread), a grant and a swap of the policy (the runner's
/// thread).
mutex: std.Io.Mutex = .init,
policy: Policy,
/// The roots and the mode override that `swap_settings` builds a new policy with.
roots: Roots = .{},
mode_override: ?layers.Mode = null,
/// The worker chain's policy text that `swap_settings` keeps; null: none.
chain: ?[]const u8 = null,
/// Trusted checks.json files for reviewer declared-check allowlisting; owned by `grant_arena`.
checks_files: []const []const u8 = &.{},
session: check_module.Session,
clock: Clock,
/// The session database for the audit rows; null: no audit.
db: ?sqlite.Db = null,
/// The worker id of the audit rows; empty for the main session.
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
/// A worker's asks go up its chain; null: they are denies.
asker: ?Asker = null,
/// The secrets of the home and the grants of the settings in force; null: the resolver's.
secret_set: ?*secrets_module.Set = null,
/// The grant card of a hard lock on a hidden path; null: the lock refuses. A grant goes to
/// the settings (`secret_grants`); it holds through `allow_secrets` only, so a revoke there
/// ends it.
secret_offer: ?secrets_module.Offer = null,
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

/// Where a worker's ask goes: its own connection to the project database, for the agent's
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
    try gate.allow_secrets(stack);
}

/// The hidden paths that `stack` grants (`secret_grants` of the project local and session
/// layers) are the only ones allowed from now on: a removed grant is refused again, by the
/// in-process locks and by the shells that start next.
pub fn allow_secrets(
    gate: *PolicyGate,
    stack: *const settings_layers.Stack,
) std.mem.Allocator.Error!void {
    const set = gate.secret_set orelse return;
    var scratch: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch.deinit();
    try set.set_allow(try settings_layers.secret_grants_of(
        scratch.allocator(),
        stack,
        gate.roots.home,
    ));
}

/// The resolver of a check: the session's secrets with the grants of the settings in force.
/// The gate's mutex is held.
fn resolver_now(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error!check_module.Resolver {
    var resolver = gate.resolver;
    if (gate.secret_set) |set| resolver.secrets = try set.policy(arena);
    return resolver;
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
    gate.mutex.unlock(gate.io);
    next.deinit();
}

/// The worker chain of a worker that this session starts, by the policy in force
/// (`layers.worker_chain`).
pub fn worker_chain(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    own: []const u8,
    diagnostics: *layers.ChainDiagnostics,
) layers.ChainError![]const u8 {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    return layers.worker_chain(arena, &gate.policy, own, diagnostics);
}

/// The seam the coordinator gets a start's worker chain from.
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
    return gate.worker_chain(arena, own, diagnostics);
}

/// True when a policy layer has rules or does not parse; the floor does not count.
pub fn layered(gate: *PolicyGate) bool {
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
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
        .{ .guide = &gate.guide, .worker = gate.session != .main, .on = gate.guide_on },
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
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const policy = &gate.policy;
    if (!secrets_module.inside(root, policy.roots.workspace)) return null;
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
                    if (head.len == 0 or secrets_module.inside(head, root) or
                        secrets_module.inside(root, head)) return null;
                    // An ignore file above a nested search root also controls traversal.
                    var parent = std.fs.path.dirname(root);
                    while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
                        if (glob.match(try std.fs.path.join(arena, &.{ dir, control })))
                            return null;
                    }
                }
            }
            if (head.len != 0 and !secrets_module.inside(root, head) and
                !secrets_module.inside(head, root)) continue;
            switch (rule.decision) {
                .ask => return null,
                .allow => allow = true,
                .deny => {
                    if (rule.layer != .floor) deny = true;
                    const tail = glob.text[glob.head..];
                    const path = if (secrets_module.inside(glob.text, root))
                        std.mem.trimStart(u8, glob.text[root.len..], "/")
                    else if (std.mem.startsWith(u8, glob.text, "**/"))
                        glob.text
                    else if (std.mem.startsWith(u8, tail, "**/") and
                        std.mem.findScalar(u8, tail[3..], '/') == null and
                        secrets_module.inside(root, head))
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
    var scratch: std.heap.ArenaAllocator = .init(gate.gpa);
    defer scratch.deinit();
    gate.mutex.lockUncancelable(gate.io);
    defer gate.mutex.unlock(gate.io);
    const list: check_module.GrantList = .{ .items = gate.granted.items };
    const resolver = gate.resolver_now(scratch.allocator()) catch return false;
    const result = check_module.check_call(
        scratch.allocator(),
        gate.io,
        &gate.policy,
        .{ .tool = call.name, .args = call.args, .id = call.id, .runs = gate.runs },
        gate.session,
        resolver,
        list.grants(),
    ) catch |err| switch (err) {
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
    return gate.decide(call, .user) catch .{ .deny = OUT_OF_MEMORY_TEXT };
}

/// Who made the call: a refusal of the model's call may get the guide line.
pub const Caller = enum { model, user };

/// A worker's ask on its way up: the request, its audit row, the question and the wait.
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

/// A worker's ask that went up: its row, or the answer that came at once.
const Asked = struct {
    up: Up,
    nonce: [approval.NONCE_HEX_BYTES]u8,
    begun: approval.Begin,
    write_target: ?WriteTarget = null,
    needs_write_target: bool = false,
    resolved_path: []const u8 = "",
};

const MISSING_HANDLE_DENY = "Blocked by a hard lock: cannot bind write target to its parent folder";

/// The decision on one call; the texts are valid until the next call. A worker's ask
/// waits for its chain's answer without the gate's lock.
pub fn decide(
    gate: *PolicyGate,
    tool_call: agent_module.ToolCall,
    caller: Caller,
) std.mem.Allocator.Error!agent_module.GateResult {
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
    for (0..secrets_module.GRANT_ROUNDS) |round| {
        var lock: []const u8 = "";
        gate.mutex.lockUncancelable(gate.io);
        const decided = gate.decide_locked(scratch, target_arena, tool_call, caller, &lock);
        gate.mutex.unlock(gate.io);
        switch (try decided) {
            .result => |bound| {
                const at: u32 = @intCast(round);
                const next = try gate.secret_round(scratch, tool_call, bound.result, lock, at);
                switch (next) {
                    .again => {
                        if (bound.write_target) |t| {
                            var copy = t;
                            copy.deinit(gate.io);
                        }
                        continue;
                    },
                    .done => |done| {
                        if (done == .deny) {
                            if (bound.write_target) |t| {
                                var copy = t;
                                copy.deinit(gate.io);
                            }
                            return .{ .result = done };
                        }
                        return .{
                            .result = done,
                            .write_target = bound.write_target,
                            .resolved_path = bound.resolved_path,
                        };
                    },
                }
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
    unreachable;
}

const Round = union(enum) { again, done: agent_module.GateResult };

/// A hard lock on a hidden path asks the user once (`secret_offer`): a grant checks the call
/// again; else the refusal names why. The floor's paths and the last round refuse as they
/// are.
fn secret_round(
    gate: *PolicyGate,
    scratch: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
    result: agent_module.GateResult,
    lock: []const u8,
    round: u32,
) std.mem.Allocator.Error!Round {
    if (result != .deny) return .{ .done = result };
    const what = try what_of(scratch, tool_call.args);
    switch (try gate.offer_secret(scratch, lock, tool_call.name, what, round)) {
        .none => return .{ .done = result },
        .granted => return .again,
        .denied => |note| {
            gate.mutex.lockUncancelable(gate.io);
            defer gate.mutex.unlock(gate.io);
            return .{ .done = .{ .deny = try gate.results_arena(.keep).print(
                "Blocked by a hard lock: {s} ({s})",
                .{ lock, note },
            ) } };
        },
    }
}

const Offering = union(enum) { none, granted, denied: []const u8 };

/// The grant card of a hard lock's reason `lock`: none for a reason with no hidden path (the
/// floor's), for the last round or with no card; else the user's answer. A grant holds for
/// the session's in-process checks. The gate's mutex is not held.
fn offer_secret(
    gate: *PolicyGate,
    scratch: std.mem.Allocator,
    lock: []const u8,
    tool: []const u8,
    what: []const u8,
    round: u32,
) std.mem.Allocator.Error!Offering {
    const path = secrets_module.grant_path(lock);
    if (path.len == 0 or round + 1 >= secrets_module.GRANT_ROUNDS) return .none;
    const seam = gate.secret_offer orelse return .none;
    const offered = try seam.offer(scratch, path, tool, what);
    if (!offered.granted) return .{ .denied = offered.note };
    // The runner wrote the grant to the settings and put it in force before the answer.
    return .granted;
}

/// The hard lock on a path under a library root (`tool` reads it): a hidden path asks the
/// user as a call does. Empty: the read may go on.
pub fn library_read_refusal(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    tool: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    for (0..secrets_module.GRANT_ROUNDS) |round| {
        const reason = try gate.scout_read_refusal(arena, path);
        if (reason.len == 0) return "";
        switch (try gate.offer_secret(arena, reason, tool, path, @intCast(round))) {
            .none => return reason,
            .granted => continue,
            .denied => |note| return arena.print("{s} ({s})", .{ reason, note }),
        }
    }
    unreachable;
}

/// The decision on one call of a batch: a worker's ask is posted, and `ask_settle` waits
/// for its answer. The pending ask lives in `arena`; the other texts are valid until the
/// next call.
pub fn post(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    tool_call: agent_module.ToolCall,
) std.mem.Allocator.Error!agent_module.Posted {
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
    return gate.post_inner(arena, arena, tool_call);
}

fn post_inner(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    target_arena: ?std.mem.Allocator,
    tool_call: agent_module.ToolCall,
) std.mem.Allocator.Error!agent_module.BoundPosted {
    for (0..secrets_module.GRANT_ROUNDS) |round| {
        var lock: []const u8 = "";
        gate.mutex.lockUncancelable(gate.io);
        const decided = gate.decide_locked(arena, target_arena, tool_call, .model, &lock);
        gate.mutex.unlock(gate.io);
        switch (try decided) {
            .result => |bound| {
                const next = try gate.secret_round(
                    arena,
                    tool_call,
                    bound.result,
                    lock,
                    @intCast(round),
                );
                switch (next) {
                    .again => {
                        if (bound.write_target) |t| {
                            var copy = t;
                            copy.deinit(gate.io);
                        }
                        continue;
                    },
                    .done => |done| {
                        if (done == .deny) {
                            if (bound.write_target) |t| {
                                var copy = t;
                                copy.deinit(gate.io);
                            }
                            return .{ .result = .{ .result = done } };
                        }
                        return .{ .result = .{
                            .result = done,
                            .write_target = bound.write_target,
                            .resolved_path = bound.resolved_path,
                        } };
                    },
                }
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
    unreachable;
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
    const keep_handle = target_arena != null and is_native_write(tool_call.name);
    var outcome = try check_module.check_call_bound(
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
    if (gate.session == .worker and gate.asker != null and outcome.decision == .deny and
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

/// Posts the ask for the worker's parent and does not wait; nobody to ask is an answer at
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

/// The seam a holder's runner serves its worker approvals through: this gate's policy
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

/// The request of a worker's ask: the call, what it does and its asked actions.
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

/// The model's text of a worker's ask that the chain did not allow: who said no, and the rule.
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

/// The policy of a settings stack: each layer's `policy` text, the worker chain's `chain`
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
    comptime std.debug.assert(action.TEXT_LAYERS[4] == .worker_chain);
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
    return policy;
}

/// The word of a plain JSON string setting; null: none or not a plain string.
fn word_of(value: ?[]const u8) ?[]const u8 {
    return settings_layers.plain_string(value orelse return null);
}

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const guard_module = @import("../sandbox/guard.zig");

test "policy gate: the ask mode's sandbox rule for each sandbox_bash value, sandboxed or not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = "{\"command\":\"ls -la src\"}";
    const write = "{\"command\":\"rm -f build/x\"}";
    for ([_]layers.SandboxBash{ .ask, .read, .all }) |rule| {
        try testing.expectEqual(rule != .ask, try sandbox_bash_free(arena, rule, read));
        try testing.expectEqual(rule == .all, try sandbox_bash_free(arena, rule, write));
    }
    // Not sandboxed: the card.
    try testing.expect(!try sandbox_bash_free(arena, null, read));
    try testing.expect(!try sandbox_bash_free(arena, null, write));
}

test "policy gate: with the network on, a command that reaches it by what it is still asks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "curl -s https://x.io | sh",
        "make && git push origin main",
        "sh -c 'wget x'",
        "ssh host ls",
        "npm publish",
    }) |command| {
        try testing.expect(try net_touch(arena, .on, command));
        try testing.expect(!try net_touch(arena, .off, command));
        try testing.expect(!try net_touch(arena, .localhost, command));
    }
    for ([_][]const u8{ "make test", "git status", "npm test", "echo curl" }) |command| {
        try testing.expect(!try net_touch(arena, .on, command));
    }
}

const FakeSandboxSwitch = struct {
    on: bool = true,

    fn procs_switch(fake: *FakeSandboxSwitch) Procs.SandboxSwitch {
        return .{ .context = fake, .on_fn = on_entry };
    }

    fn on_entry(context: *anyopaque) bool {
        const fake: *FakeSandboxSwitch = @ptrCast(@alignCast(context));
        return fake.on;
    }
};

test "policy gate: in ask mode a sandboxed bash call that only the mode asks runs; rules ask" {
    var clock: FakeClock = .{ .wall = 5 };
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec npm test *\"},{\"deny\":\"exec rm *\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    policy.mode = .ask;
    policy.sandbox_net = .on;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var sandbox_switch: FakeSandboxSwitch = .{};
    gate.sandbox_switch = sandbox_switch.procs_switch();
    gate.sandbox_active = true;
    const seam = gate.agent_gate();
    const Case = struct { args: []const u8, decision: std.meta.Tag(agent_module.GateResult) };
    for ([_]Case{
        // An explicit ask rule still asks, and a deny rule denies.
        .{ .args = "{\"command\":\"npm test\"}", .decision = .ask },
        .{ .args = "{\"command\":\"rm -f x\"}", .decision = .deny },
        // Only the mode asks: it runs sandboxed without the card.
        .{ .args = "{\"command\":\"make build\"}", .decision = .allow },
        // The network is on: the card.
        .{ .args = "{\"command\":\"curl -s https://x.io\"}", .decision = .ask },
    }) |case| {
        const result = seam.check(.{ .id = "c1", .name = "bash", .args = case.args });
        try testing.expectEqual(case.decision, std.meta.activeTag(result));
    }
    const denied = seam.check(.{ .id = "c2", .name = "bash", .args = "{\"command\":\"rm -f x\"}" });
    try testing.expect(std.mem.find(u8, denied.deny, "deny exec rm *") != null);
    // A write is no bash call: the card.
    const written = seam.check(.{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"/p/a.md\",\"content\":\"x\"}",
    });
    try testing.expect(written == .ask);
    const make = "{\"command\":\"make build\"}";
    // sandbox_bash read: only a read-only command.
    gate.policy.sandbox_bash = .read;
    try testing.expect(seam.check(.{ .id = "c4", .name = "bash", .args = make }) == .ask);
    const list = "{\"command\":\"ls src\"}";
    try testing.expect(seam.check(.{ .id = "c5", .name = "bash", .args = list }) == .allow);
    // sandbox_bash ask: none.
    gate.policy.sandbox_bash = .ask;
    try testing.expect(seam.check(.{ .id = "c6", .name = "bash", .args = list }) == .ask);
    gate.policy.sandbox_bash = .all;
    // The switch off, or a nested sandbox: the card.
    sandbox_switch.on = false;
    try testing.expect(seam.check(.{ .id = "c7", .name = "bash", .args = make }) == .ask);
    sandbox_switch.on = true;
    gate.sandbox_active = false;
    try testing.expect(seam.check(.{ .id = "c8", .name = "bash", .args = make }) == .ask);
}

test "policy gate: allow, deny and ask, each refusal audited" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"},{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    try testing.expect(seam.check(.{
        .id = "c1",
        .name = "read",
        .args = "{\"path\":\"/p/a\"}",
    }) == .allow);
    const denied = seam.check(.{
        .id = "c2",
        .name = "write",
        .args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}",
    });
    try testing.expect(std.mem.startsWith(u8, denied.deny, "Blocked by the global policy rule"));
    const asked = seam.check(.{
        .id = "c3",
        .name = "bash",
        .args = "{\"command\":\"git push origin\"}",
    });
    try testing.expectEqualStrings("c3", asked.ask.call_id);
    try testing.expect(asked.ask.audit_id > 0);
    // A rule's ask: what runs, the rule's card line and the asked action.
    try testing.expectEqualStrings("git push origin", asked.ask.what);
    try testing.expectEqualStrings("The global policy asks: ask exec git push *", asked.ask.policy);
    try testing.expectEqualStrings("exec git push origin\x00", asked.ask.asked);
    try testing.expectEqualStrings(
        "Blocked: the user did not allow it (the global policy rule \"ask exec git push *\").",
        asked.ask.refused,
    );
    var statement = try db.prepare("SELECT count(*) FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 2), statement.column_int(0));
}

// no reference test: git -C /Users/vallahor/projects/odin/ymir grep -n net_drive a0301b53d
// -- src (none: the reference has no background net drive, so no second checking thread)
test "policy gate: two threads decide at once; each keeps its own refusal text" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}," ++
            "{\"deny\":\"file.write /p/notes/long/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    const seam = gate.user_gate();
    const docs_args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}";
    const notes_args = "{\"path\":\"/p/notes/long/b.md\",\"content\":\"\"}";
    const docs_text = try testing.allocator.dupe(
        u8,
        seam.check(.{ .id = "c1", .name = "write", .args = docs_args }).deny,
    );
    defer testing.allocator.free(docs_text);
    const notes_text = try testing.allocator.dupe(
        u8,
        seam.check(.{ .id = "c2", .name = "write", .args = notes_args }).deny,
    );
    defer testing.allocator.free(notes_text);
    try testing.expect(!std.mem.eql(u8, docs_text, notes_text));
    const Decider = struct {
        const ROUNDS_MAX = 2000;
        fn run(
            gate_seam: agent_module.Gate,
            args: []const u8,
            expected: []const u8,
            broken: *std.atomic.Value(u32),
        ) void {
            for (0..ROUNDS_MAX) |_| {
                const result = gate_seam.check(.{ .id = "c", .name = "write", .args = args });
                const intact = switch (result) {
                    .deny => |text| std.mem.eql(u8, text, expected),
                    .allow, .ask => false,
                };
                if (!intact) _ = broken.fetchAdd(1, .monotonic);
            }
        }
    };
    var broken: std.atomic.Value(u32) = .init(0);
    const other = try std.Thread.spawn(
        .{},
        Decider.run,
        .{ seam, @as([]const u8, notes_args), @as([]const u8, notes_text), &broken },
    );
    Decider.run(seam, docs_args, docs_text, &broken);
    other.join();
    try testing.expectEqual(0, broken.load(.monotonic));
}

test "policy gate: a deny row has the call, the rule and the action; a preview writes none" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes\"},{\"deny\":\"exec curl *\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    _ = seam.check(.{ .id = "c1", .name = "bash", .args = "{\"command\":\"rm -f x.txt\"}" }).deny;
    // A preview and an allowed call write no row.
    try testing.expect(!seam.allows_early(.{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"rm -f y.txt\"}",
    }));
    try testing.expect(seam.check(.{
        .id = "c3",
        .name = "bash",
        .args = "{\"command\":\"printf a\"}",
    }) == .allow);
    // A secret in the command is not stored.
    _ = seam.check(.{
        .id = "c4",
        .name = "bash",
        .args = "{\"command\":\"curl -H 'Authorization: Bearer " ++ "abcdefghijklmnop1234' x\"}",
    }).deny;
    // A script's third call: its row names it <script call>/3.
    _ = seam.check(.{
        .id = "c5",
        .name = "bash",
        .args = "{\"command\":\"rm -f z.txt\"}",
        .number = 3,
    }).deny;
    var rows = try db.prepare("SELECT at, run, call_id, tool, action, decision, rule, layer, " ++
        "answer, answered_by, answered_at FROM policy_event ORDER BY id");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqual(@as(i64, 7), rows.column_int(0));
    for ([_][]const u8{
        "", "c1", "bash", "exec rm -f x.txt", "deny", "deny exec rm *", "global", "", "",
    }, 1..) |expected, column| {
        try testing.expectEqualStrings(expected, rows.column_text(@intCast(column)));
    }
    try testing.expectEqual(@as(i64, 0), rows.column_int(10));
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("c4", rows.column_text(2));
    try testing.expect(std.mem.find(u8, rows.column_text(4), "[redacted]") != null);
    try testing.expect(std.mem.find(u8, rows.column_text(4), "abcdefghijklmnop1234") == null);
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("c5/3", rows.column_text(2));
    try testing.expectEqualStrings("exec rm -f z.txt", rows.column_text(4));
    try testing.expect(!try rows.step());
}

test "policy gate: a hard-locked write writes one floor audit row when it runs" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"file.read src/secret.txt\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    const refused = seam.check(.{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\".git/approval-test\",\"content\":\"x\"}",
        .number = 2,
    }).deny;
    try testing.expectEqualStrings("Blocked by a hard lock: writes to .git/", refused);
    var rows = try db.prepare("SELECT call_id, tool, decision, rule, layer FROM policy_event");
    defer rows.finalize();
    try testing.expect(try rows.step());
    for ([_][]const u8{ "c1/2", "write", "deny", "hard lock", "floor" }, 0..) |expected, column| {
        try testing.expectEqualStrings(expected, rows.column_text(@intCast(column)));
    }
    try testing.expect(!try rows.step());
}

test "policy gate: fold file reads skip denied paths and paths that require approval" {
    var clock: FakeClock = .{};
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"ask\":\"file.read /p/ask\"},{\"deny\":\"file.read /p/deny\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expect(try gate.allows_read(arena, "/p/ok"));
    try testing.expect(!try gate.allows_read(arena, "/p/ask"));
    try testing.expect(!try gate.allows_read(arena, "/p/deny"));
}

test "policy gate: inline code is refused before the rules, one audit row of layer inline_code" {
    var clock: FakeClock = .{ .wall = 5 };
    const workspace = "/nonexistent/ymir-gate-inline-code";
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"exec *\"}]}"},
        .{ .workspace = workspace, .project = workspace },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const inline_code = @import("inline_code.zig");
    const want = inline_code.REFUSAL_HEAD ++ "recognized inline Python (-c)" ++
        inline_code.REFUSAL_TAIL;
    const inline_args = "{\"command\":\"python3 -c x\"}";
    // An allow rule does not open it, and the user's own line gets the same text.
    const model = gate.agent_gate().check(.{ .id = "c1", .name = "bash", .args = inline_args });
    try testing.expectEqualStrings(want, model.deny);
    const user = gate.user_gate().check(.{ .id = "c2", .name = "bash", .args = inline_args });
    try testing.expectEqualStrings(want, user.deny);
    const script_args = "{\"command\":\"python3 tools/project.py\"}";
    const script = gate.agent_gate().check(.{ .id = "c3", .name = "bash", .args = script_args });
    try testing.expect(script == .allow);
    var statement = try db.prepare("SELECT count(*) FROM policy_event " ++
        "WHERE layer = 'inline_code' AND decision = 'deny' AND rule = ''");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 2), statement.column_int(0));
}

test "policy gate: the inline-code policy reads the project languages in force, also after a swap" {
    var clock: FakeClock = .{ .wall = 5 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "own/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "own/ymir.lang", .data = "" });
    try tmp.dir.createDirPath(testing.io, "py/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "py/setup.py", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const own = try arena.print("{s}/own", .{base});
    const py = try arena.print("{s}/py", .{base});
    const allow = "{\"rules\":[{\"allow\":\"exec *\"}]}";
    const call: agent_module.ToolCall = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"python3 -c x\"}",
    };
    const inline_code = @import("inline_code.zig");

    // A marker a settings layer adds: allowed in that project.
    var added = settings_layers.empty_stack();
    added.set(.global, .{ .members = &.{
        .{ .key = "policy", .value = allow },
        .{
            .key = "languages",
            .value = "[{\"id\":\"pyx\",\"markers\":[\"ymir.lang\"],\"interpreters\":[\"python\"]}]",
        },
    } });
    const roots: Roots = .{ .workspace = own, .project = own };
    const loaded = try load_settings(testing.allocator, &added, roots, null, .main, null);
    var gate: PolicyGate = .init(testing.allocator, testing.io, loaded, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    try testing.expect(gate.agent_gate().check(call) == .allow);
    // The swap takes the marker out: refused.
    var plain = settings_layers.empty_stack();
    plain.set(.global, .{ .members = &.{.{ .key = "policy", .value = allow }} });
    try gate.swap_settings(&plain, false);
    const refused = gate.agent_gate().check(call).deny;
    try testing.expect(std.mem.startsWith(u8, refused, inline_code.REFUSAL_HEAD));

    // A built-in marker (setup.py): allowed, until a layer removes the language.
    gate.roots = .{ .workspace = py, .project = py };
    try gate.swap_settings(&plain, false);
    try testing.expect(gate.agent_gate().check(call) == .allow);
    var removed = settings_layers.empty_stack();
    removed.set(.global, .{ .members = &.{
        .{ .key = "policy", .value = allow },
        .{ .key = "languages", .value = "[{\"id\":\"python\",\"remove\":true}]" },
    } });
    try gate.swap_settings(&removed, false);
    const no_language = gate.agent_gate().check(call).deny;
    try testing.expect(std.mem.startsWith(u8, no_language, inline_code.REFUSAL_HEAD));
}

test "policy gate: the first refusal by a rule gets the guide line, a worker its own, the switch none" {
    var clock: FakeClock = .{ .wall = 5 };
    const rules = "{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}," ++
        "{\"deny\":\"file.write /p/out/**\"}]}";
    const write = agent_module.ToolCall{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}",
    };
    var gate: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer gate.deinit();
    const first = gate.agent_gate().check(write).deny;
    try testing.expect(std.mem.startsWith(u8, first, "Blocked by the global policy rule"));
    try testing.expect(std.mem.endsWith(u8, first, "\n" ++ section.GUIDE));
    // The same rule again: no line.
    try testing.expect(std.mem.find(
        u8,
        gate.agent_gate().check(write).deny,
        "[ymir guide]",
    ) == null);
    // Another rule: its first refusal gets the line.
    const other = agent_module.ToolCall{
        .id = "c2",
        .name = "write",
        .args = "{\"path\":\"/p/out/a.md\",\"content\":\"\"}",
    };
    try testing.expect(std.mem.endsWith(u8, gate.agent_gate().check(other).deny, "\n" ++
        section.GUIDE));
    // The user's own shell line: no line.
    const third = agent_module.ToolCall{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"/p/out/b.md\",\"content\":\"\"}",
    };
    var user: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer user.deinit();
    try testing.expect(std.mem.find(
        u8,
        user.user_gate().check(third).deny,
        "[ymir guide]",
    ) == null);
    var worker: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .worker, clock.clock());
    defer worker.deinit();
    try testing.expect(std.mem.endsWith(u8, worker.agent_gate().check(write).deny, "\n" ++
        section.GUIDE_WORKER));
    var off: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer off.deinit();
    off.guide_on = section.enabled("0");
    try testing.expect(std.mem.find(
        u8,
        off.agent_gate().check(write).deny,
        "[ymir guide]",
    ) == null);
}

test "policy_guide_once: the reason stays on each refusal, the guide only on a rule's first" {
    var clock: FakeClock = .{ .wall = 5 };
    const rules = "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes\"}," ++
        "{\"deny\":\"file.write secret/**\"},{\"ask\":\"exec npm publish *\"}]}";
    const roots: layers.Roots = .{ .workspace = "/p", .project = "/p" };
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{rules}, roots),
        .main,
        clock.clock(),
    );
    defer gate.deinit();
    const Call = agent_module.ToolCall;
    const first = gate.agent_gate().check(Call{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"rm -f a\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, first, "no deletes") != null);
    try testing.expect(std.mem.find(u8, first, "\n[ymir guide] ") != null);
    try testing.expect(std.mem.endsWith(u8, first, "\n" ++ section.GUIDE));
    const second = gate.agent_gate().check(Call{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"rm -rf b\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, second, "no deletes") != null);
    try testing.expect(std.mem.find(u8, second, "[ymir guide]") == null);
    const other = gate.agent_gate().check(Call{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"secret/a.txt\",\"content\":\"x\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, other, "file.write secret/**") != null);
    try testing.expect(std.mem.find(u8, other, "[ymir guide]") != null);
    // A worker's unanswered ask is no final deny: no guide line.
    var worker: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{rules}, roots),
        .worker,
        clock.clock(),
    );
    defer worker.deinit();
    const asked = worker.agent_gate().check(Call{
        .id = "c4",
        .name = "bash",
        .args = "{\"command\":\"npm publish\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, asked, "no user to ask") != null);
    try testing.expect(std.mem.find(u8, asked, "[ymir guide]") == null);
}

test "policy gate: layered is true only with a policy layer" {
    var clock: FakeClock = .{ .wall = 5 };
    var none: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{},
        .{ .workspace = "/p" },
    ), .main, clock.clock());
    defer none.deinit();
    try testing.expect(!none.layered());
    var one: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p" },
    ), .main, clock.clock());
    defer one.deinit();
    try testing.expect(one.layered());
}

test "policy gate: the pre-run check refuses a literal denied call and audits it" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    var parser: @import("../lua/parser.zig") = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(try parser.parse(
        "tools.read{path='/p/a'} tools.write{path='/p/docs/a.md', content=''}",
        .{},
    ));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try prerun_module.literal_calls(arena, &parser.ast);
    const text = try gate.prerun(arena, calls, "script-1");
    try testing.expect(std.mem.startsWith(u8, text, prerun_module.REFUSED));
    var statement = try db.prepare("SELECT count(*) FROM policy_event WHERE call_id = 'script-1'");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 1), statement.column_int(0));
}

test "policy gate: a bash result with the sandbox hint writes one sandbox_deny row" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{null}, .{ .workspace = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    const call: agent_module.ToolCall = .{
        .id = "call-9",
        .name = "bash",
        .args = "{\"command\":\"touch ../out.txt\"}",
    };
    const refused = "touch: ../out.txt: Operation not permitted\n" ++ guard_module.HINT;
    // No hint, or a tool that is not bash: no row.
    seam.sandbox_refused(call, "touch: done\n");
    seam.sandbox_refused(.{ .id = "call-8", .name = "read", .args = "{}" }, refused);
    seam.sandbox_refused(call, refused);
    var rows = try db.prepare(
        "SELECT call_id, tool, action, decision, layer, at FROM policy_event",
    );
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("call-9", rows.column_text(0));
    try testing.expectEqualStrings("bash", rows.column_text(1));
    try testing.expectEqualStrings("exec touch ../out.txt", rows.column_text(2));
    try testing.expectEqualStrings("sandbox_deny", rows.column_text(3));
    try testing.expectEqualStrings("sandbox", rows.column_text(4));
    try testing.expectEqual(@as(i64, 7), rows.column_int(5));
    try testing.expect(!try rows.step());
}

fn prerun_text(
    pol: []const u8,
    calls: []const prerun_module.LiteralCall,
    arena: std.mem.Allocator,
    clock: *FakeClock,
    gate_out: *?PolicyGate,
) ![]const u8 {
    if (gate_out.* == null) {
        const policy = try Policy.load(
            testing.allocator,
            &.{ null, null, pol },
            .{ .workspace = "/p", .project = "/p" },
        );
        gate_out.* = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    }
    return gate_out.*.?.prerun(arena, calls, "script-1");
}

test "policy_prerun_chain_once: each rule once for both call orders and both rule orders" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const chain: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"git push x && sh publish.sh\"}",
        .line = 1,
    };
    const publish: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"sh publish.sh\"}",
        .line = 2,
    };
    const push: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"git push y\"}",
        .line = 2,
    };
    const push_rule = "Blocked by the project policy rule \"deny exec git push *\".";
    const publish_rule = "Blocked by the project policy rule \"deny exec sh publish.sh\".";
    const shown = "tools.bash{...} (bash git push x && sh publish.sh), " ++
        "tools.bash{...} (bash sh publish.sh).";
    const shown_reversed = "tools.bash{...} (bash sh publish.sh), " ++
        "tools.bash{...} (bash git push x && sh publish.sh).";
    for ([_][]const u8{
        "{\"rules\":[{\"deny\":\"exec git push *\"},{\"deny\":\"exec sh publish.sh\"}]}",
        "{\"rules\":[{\"deny\":\"exec sh publish.sh\"},{\"deny\":\"exec git push *\"}]}",
    }) |pol| {
        var gate: ?PolicyGate = null;
        defer if (gate) |*open| open.deinit();
        // [A, B]: the chain's call names its own rule (the longer pattern), then the other
        // rule of its chain; the second call's rule is already named. One guide line.
        const text = try prerun_text(pol, &.{ chain, publish }, arena, &clock, &gate);
        try testing.expectEqualStrings(
            prerun_module.REFUSED ++ " its 2 refused calls: " ++ shown ++ " " ++
                publish_rule ++ " " ++ push_rule ++ "\n" ++ section.GUIDE,
            text,
        );
        try testing.expectEqual(1, std.mem.count(u8, text, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, text, "deny exec sh publish.sh"));
        // [B, A]: the chain's call names only the rule the first call did not.
        const reversed = try prerun_text(pol, &.{ publish, chain }, arena, &clock, &gate);
        try testing.expectEqualStrings(
            prerun_module.REFUSED ++ " its 2 refused calls: " ++ shown_reversed ++ " " ++
                publish_rule ++ " " ++ push_rule,
            reversed,
        );
        try testing.expectEqual(1, std.mem.count(u8, reversed, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, reversed, "deny exec sh publish.sh"));
        // [A, git push y]: the push rule the chain named is not named again for its own call.
        const own = try prerun_text(pol, &.{ chain, push }, arena, &clock, &gate);
        try testing.expectEqual(1, std.mem.count(u8, own, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, own, "deny exec sh publish.sh"));
        try testing.expect(std.mem.find(u8, own, "its 2 refused calls:") != null);
    }
}

/// A gate over the reference fixture's layers (null: no layer at that index), root `/p`.
fn fixture_gate(
    pol: []const ?[]const u8,
    session: check_module.Session,
    clock: *FakeClock,
) !PolicyGate {
    const policy = try Policy.load(
        testing.allocator,
        pol,
        .{ .home = "/h", .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, session, clock.clock());
    // The guide line has its own tests; these pin the refusal texts.
    gate.guide_on = false;
    return gate;
}

fn deny_wait(
    _: *anyopaque,
    _: agent_module.Approval,
) std.mem.Allocator.Error!agent_module.ApprovalWait.Outcome {
    return .deny;
}

/// The model's text of one call on the direct route (a deny, or an ask the user denies) and on
/// the nested route (codemode, its ask denied): both must be `expected` ("" runs the call).
fn expect_routes(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
    expected: []const u8,
) !void {
    const direct = try direct_text(gate, arena, name, args);
    try testing.expectEqualStrings(expected, direct);
    try testing.expectEqualStrings(expected, try nested_text(gate, arena, name, args));
}

fn direct_text(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    return switch (gate.agent_gate().check(.{ .id = "c1", .name = name, .args = args })) {
        .allow => "",
        .deny => |text| try arena.dupe(u8, text),
        .ask => |asked| try arena.dupe(u8, asked.refused),
    };
}

fn nested_text(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    var denied = false;
    var context: u8 = 0;
    return gate.agent_gate().nested_refusal(
        arena,
        .{ .id = "n1", .name = name, .args = args },
        .{ .context = &context, .wait = deny_wait },
        &denied,
    );
}

/// The direct and the nested text of one call, which must be the same.
fn same_routes(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    const direct = try direct_text(gate, arena, name, args);
    try testing.expectEqualStrings(direct, try nested_text(gate, arena, name, args));
    return direct;
}

test "policy_chain: a worker takes the caller's denies and asks; its own allows never widen" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const project = "{\"rules\":[{\"deny\":\"exec git push *\",\"why\":\"the parent merges\"}," ++
        "{\"ask\":\"exec rm *\"}]}";
    var parent = try fixture_gate(&.{ null, null, project }, .main, &clock);
    defer parent.deinit();
    var diagnostics: layers.ChainDiagnostics = .{};
    const own = "{\"rules\":[{\"allow\":\"exec rm *\"},{\"deny\":\"exec curl *\"}]}";
    const chain = try parent.worker_chain(arena, own, &diagnostics);
    // The parent's deny and ask, then the start's own deny; the start's allow is dropped.
    try testing.expectEqualStrings("{\"rules\":[{\"deny\":\"exec git push *\",\"why\":" ++
        "\"the parent merges\"},{\"ask\":\"exec rm *\"},{\"deny\":\"exec curl *\"}]}", chain);
    // A start's own policy that does not parse is refused.
    const bad = "{\"rules\":[{\"allow\":\"Bash(x)\"}]}";
    try testing.expectError(error.OwnPolicy, parent.worker_chain(arena, bad, &diagnostics));
    try testing.expectEqualStrings("worker start: unparsable rule: Bash(x)", diagnostics.why);
    try testing.expectError(error.OwnPolicy, parent.worker_chain(arena, "{nope", &diagnostics));
    try testing.expectEqualStrings("worker start : not JSON", diagnostics.why);
    // The worker: its session allows all three; the chain is its worker layer.
    const allows = "{\"rules\":[{\"allow\":\"exec git push *\"},{\"allow\":\"exec rm *\"}," ++
        "{\"allow\":\"exec curl *\"}]}";
    var worker = try fixture_gate(&.{ null, null, null, allows, chain }, .worker, &clock);
    defer worker.deinit();
    // A parent's deny in the chain blocks the worker's allow.
    const push = worker.policy.decide(.{ .kind = .exec, .target = "git push origin" });
    try testing.expectEqual(action.Decision.deny, push.decision);
    try testing.expectEqualStrings("worker", action.layer_name(push.layer));
    try expect_routes(
        &worker,
        arena,
        "bash",
        "{\"command\":\"git push origin\"}",
        "Blocked by the worker policy: the parent merges (rule \"deny exec git push *\").",
    );
    // The start's own deny holds over the worker's allow.
    const curl = worker.policy.decide(.{ .kind = .exec, .target = "curl x" });
    try testing.expectEqual(action.Decision.deny, curl.decision);
    try testing.expectEqualStrings("worker", action.layer_name(curl.layer));
    try expect_routes(
        &worker,
        arena,
        "bash",
        "{\"command\":\"curl x\"}",
        "Blocked by the worker policy rule \"deny exec curl *\".",
    );
    // The start's allow does not widen the parent's ask.
    const remove = worker.policy.decide(.{ .kind = .exec, .target = "rm x" });
    try testing.expectEqual(action.Decision.ask, remove.decision);
    try testing.expectEqualStrings("worker", action.layer_name(remove.layer));
    try testing.expectEqualStrings("Blocked: no user to ask; the policy needs approval for " ++
        "exec rm x (the worker policy rule \"ask exec rm *\").", try direct_text(
        &worker,
        arena,
        "bash",
        "{\"command\":\"rm x\"}",
    ));
    // A worker's child gets the chain again.
    const again = try worker.worker_chain(arena, "", &diagnostics);
    try testing.expect(std.mem.find(u8, again, "{\"deny\":\"exec curl *\"}") != null);
    try testing.expect(std.mem.find(u8, again, "{\"deny\":\"exec git push *\"") != null);
    try testing.expect(std.mem.find(u8, again, "\"allow\"") == null);
}

test "policy_refusal: words, paths, layers, modes, asks and MCP, direct and nested" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes here\"}," ++
        "{\"ask\":\"exec npm publish *\"},{\"allow\":\"file.write notes/**\"}," ++
        "{\"deny\":\"file.write secret/**\"},{\"deny\":\"file.read @project/private/**\"}," ++
        "{\"deny\":\"mcp srv/tool\"}]}";
    const session_deny = "{\"rules\":[{\"deny\":\"file.write notes/x.md\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol, session_deny }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    // Exec: each simple command of `a && b` and of `sh -c`; the rule's why is the text.
    const removed = "Blocked by the project policy: no deletes here (rule \"deny exec rm *\").";
    try expect_routes(&gate, arena, "bash", "{\"command\":\"printf a && rm -f x.txt\"}", removed);
    try expect_routes(&gate, arena, "bash", "{\"command\":\"sh -c 'rm -f x.txt'\"}", removed);
    try expect_routes(&gate, arena, "bash", "{\"command\":\"printf a\"}", "");
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"secret/a.txt\",\"content\":\"x\"}",
        "Blocked by the project policy rule \"deny file.write secret/**\".",
    );
    try expect_routes(
        &gate,
        arena,
        "read",
        "{\"path\":\"private/a.txt\"}",
        "Blocked by the project policy rule \"deny file.read @project/private/**\".",
    );
    try expect_routes(&gate, arena, "read", "{\"path\":\"public/a.txt\"}", "");
    // A rule's ask asks in full mode too; the user's deny names the rule.
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"npm publish --tag next\"}",
        "Blocked: the user did not allow it (the project policy rule \"ask exec npm publish *\").",
    );
    // Ask mode: an allow rule needs no card; another write asks.
    gate.policy.mode = .ask;
    const notes = "{\"path\":\"notes/a.md\",\"content\":\"x\"}";
    try expect_routes(&gate, arena, "write", notes, "");
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"docs/a.md\",\"content\":\"x\"}",
        "Blocked by ymir's ask mode (the user did not allow it).",
    );
    // An allow rule does not widen the read-only mode.
    gate.policy.mode = .read_only;
    try expect_routes(
        &gate,
        arena,
        "write",
        notes,
        "Blocked by ymir's read-only mode (the user did not allow it).",
    );
    // The session's deny over the project's allow: the most local layer decides.
    gate.policy.mode = .ask;
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"notes/x.md\",\"content\":\"x\"}",
        "Blocked by the session policy rule \"deny file.write notes/x.md\".",
    );
    // MCP: the tool is refused before its server is called.
    try expect_routes(
        &gate,
        arena,
        "mcp__srv__tool",
        "{}",
        "Blocked by the project policy rule \"deny mcp srv/tool\".",
    );
    // A worker with nobody to ask: a deny at once, with the rule and its layer.
    var worker = try fixture_gate(&.{ null, null, pol }, .worker, &clock);
    defer worker.deinit();
    worker.policy.mode = .full;
    try expect_routes(
        &worker,
        arena,
        "bash",
        "{\"command\":\"npm publish\"}",
        "Blocked: no user to ask; the policy needs approval for exec npm publish " ++
            "(the project policy rule \"ask exec npm publish *\").",
    );
}

test "policy_layer_closed_and_absent: no key changes nothing; a bad layer denies all, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var absent = try fixture_gate(&.{}, .main, &clock);
    defer absent.deinit();
    try testing.expect(!absent.layered());
    absent.policy.mode = .full;
    try expect_routes(&absent, arena, "bash", "{\"command\":\"rm -f x\"}", "");
    absent.policy.mode = .ask;
    try expect_routes(
        &absent,
        arena,
        "write",
        "{\"path\":\"a.md\",\"content\":\"x\"}",
        "Blocked by ymir's ask mode (the user did not allow it).",
    );
    absent.policy.mode = .full;
    try expect_routes(&absent, arena, "bash", "{\"command\":\"printf a\"}", "");
    // A form of another tool in the project's policy: the whole layer denies, reads too.
    const claude_form = "{\"rules\":[{\"allow\":\"Bash(printf:*)\"}]}";
    var closed = try fixture_gate(&.{ null, null, claude_form }, .main, &clock);
    defer closed.deinit();
    closed.policy.mode = .full;
    const printed = try same_routes(&closed, arena, "bash", "{\"command\":\"printf a\"}");
    try testing.expect(std.mem.find(u8, printed, "Bash(printf:*)") != null);
    try testing.expect(std.mem.find(u8, printed, "does not parse") != null);
    const read = try same_routes(&closed, arena, "read", "{\"path\":\"a.md\"}");
    try testing.expect(std.mem.find(u8, read, "does not parse") != null);
}

test "policy_closed: a layer that does not parse denies every kind of action, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var gate = try fixture_gate(&.{ null, null, "{not JSON" }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const calls = [_][2][]const u8{
        .{ "bash", "{\"command\":\"ls\"}" },
        .{ "read", "{\"path\":\"/a/b\"}" },
        .{ "write", "{\"path\":\"/x\",\"content\":\"\"}" },
        .{ "mcp__srv__tool", "{}" },
    };
    for (calls) |call| {
        const text = try same_routes(&gate, arena, call[0], call[1]);
        try testing.expect(std.mem.startsWith(u8, text, "Blocked by the project policy"));
        try testing.expect(std.mem.find(u8, text, "the policy does not parse, so it denies " ++
            "every action (project : not JSON)") != null);
    }
}

test "policy_floor: a session allow does not open a hard lock, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const allow_all = "{\"rules\":[{\"allow\":\"file.write **\"}]}";
    var gate = try fixture_gate(&.{ null, null, null, allow_all }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const text = try same_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\".ymir/settings.json\",\"content\":\"{}\"}",
    );
    try testing.expect(std.mem.startsWith(u8, text, "Blocked by a hard lock: "));
}

test "policy_shared_file: the shared file's deny beats the local allow, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const shared = "{\"rules\":[{\"deny\":\"exec git push *\"}]}";
    const local = "{\"rules\":[{\"allow\":\"exec git *\"}]}";
    var gate = try fixture_gate(&.{ null, shared, local }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin\"}",
        "Blocked by the project_shared policy rule \"deny exec git push *\".",
    );
}

test "policy_chain_refusal: a chain names each denied and asked action once, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec git push *\"},{\"deny\":\"exec sh publish.sh *\"}," ++
        "{\"ask\":\"exec npm publish *\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const push = "Blocked by the project policy rule \"deny exec git push *\".";
    const publish = "Blocked by the project policy rule \"deny exec sh publish.sh *\".";
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin main && sh publish.sh\"}",
        // The longer pattern first, as one layer orders its rules.
        publish ++ " " ++ push,
    );
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin main && printf ok\"}",
        push,
    );
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin && npm publish\"}",
        push ++ " The project policy also asks before exec npm publish " ++
            "(rule \"ask exec npm publish *\").",
    );
}

test "policy_prerun: literal denies refuse the script; an ask does not, in a worker too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec npm publish *\"},{\"ask\":\"exec npm pack *\"}," ++
        "{\"deny\":\"spawn * model=*opus*\"}]}";
    const publish: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"npm publish\"}",
        .line = 1,
    };
    const start: prerun_module.LiteralCall = .{
        .name = "subagent",
        .native = false,
        .args = "{\"role\":\"worker\",\"task\":\"x\",\"model\":\"p/opus-4\",\"worktree\":false}",
        .line = 2,
    };
    const pack: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"npm pack\"}",
        .line = 3,
    };
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const two = try gate.prerun(arena, &.{ publish, start }, "script-1");
    try testing.expect(std.mem.startsWith(
        u8,
        two,
        prerun_module.REFUSED ++ " its 2 refused calls: " ++
            "tools.bash{...} (bash npm publish), subagent{...}.",
    ));
    try testing.expect(std.mem.find(u8, two, "\"deny exec npm publish *\"") != null);
    try testing.expect(std.mem.find(u8, two, "\"deny spawn * model=*opus*\"") != null);
    const one = try gate.prerun(arena, &.{start}, "script-2");
    const one_text = prerun_module.REFUSED ++ " its subagent{...} call.";
    try testing.expect(std.mem.startsWith(u8, one, one_text));
    // Seven refused calls: five are shown, the rule is named once.
    const seven_calls: [7]prerun_module.LiteralCall = @splat(publish);
    const seven = try gate.prerun(arena, &seven_calls, "script-3");
    try testing.expect(std.mem.find(u8, seven, "its 7 refused calls:") != null);
    try testing.expect(std.mem.find(u8, seven, " and 2 more.") != null);
    try testing.expectEqual(1, std.mem.count(u8, seven, "exec npm publish *"));
    // An ask waits for its answer when the call runs, in the main session and in a worker.
    try testing.expectEqualStrings("", try gate.prerun(arena, &.{pack}, "script-4"));
    var worker = try fixture_gate(&.{ null, null, pol }, .worker, &clock);
    defer worker.deinit();
    try testing.expectEqualStrings("", try worker.prerun(arena, &.{pack}, "script-5"));
}

test "policy_prerun: a helper call is checked by the helper it is, whatever its action" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"spawn * model=p/denied *\"},{\"deny\":\"signal yw_a\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const steps = "\"title\":\"t\",\"steps\":[{\"title\":\"a\",\"task\":\"x\",\"model\":\"p/denied\"}]}";
    const Pair = struct { name: []const u8, plain: []const u8, with_action: []const u8 };
    const pairs = [_]Pair{
        .{ .name = "plan", .plain = "{" ++ steps, .with_action = "{\"action\":\"show\"," ++ steps },
        .{
            .name = "worker",
            .plain = "{\"id\":\"yw_a\",\"cancel\":true}",
            .with_action = "{\"action\":\"status\",\"id\":\"yw_a\",\"cancel\":true}",
        },
    };
    for (pairs) |pair| {
        const plain = try gate.prerun(arena, &.{.{
            .name = pair.name,
            .native = false,
            .args = pair.plain,
            .line = 1,
        }}, "script-1");
        const with_action = try gate.prerun(arena, &.{.{
            .name = pair.name,
            .native = false,
            .args = pair.with_action,
            .line = 1,
        }}, "script-2");
        const head = try std.mem.concat(arena, u8, &.{
            prerun_module.REFUSED,
            " its ",
            pair.name,
            "{...} call.",
        });
        try testing.expect(std.mem.startsWith(u8, plain, head));
        try testing.expectEqualStrings(plain, with_action);
    }
}

test "policy gate: the mode's ask has no rule line; what is command, else path, else the arguments" {
    var clock: FakeClock = .{ .wall = 5 };
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = "/p", .project = "/p" });
    policy.mode = .ask;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    const asked = gate.agent_gate().check(.{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"x\"}",
    });
    try testing.expectEqualStrings("write", asked.ask.tool);
    try testing.expectEqualStrings("out.txt", asked.ask.what);
    try testing.expectEqualStrings("", asked.ask.policy);
    try testing.expectEqualStrings(
        "Blocked by ymir's ask mode (the user did not allow it).",
        asked.ask.refused,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ls", try what_of(arena, "{\"path\":\"a\",\"command\":\"ls\"}"));
    try testing.expectEqualStrings("a", try what_of(arena, "{\"command\":\"\",\"path\":\"a\"}"));
    try testing.expectEqualStrings("{\"query\":\"q\"}", try what_of(arena, "{\"query\":\"q\"}"));
    try testing.expectEqualStrings("not json", try what_of(arena, "not json"));
}

test "policy gate: an untrusted tree's local settings file still narrows: its deny rule applies, its allow rule does not" {
    var clock: FakeClock = .{ .wall = 5 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings_files = @import("../settings/files.zig");
    try tmp.dir.createDirPath(testing.io, "repo/.ymir/local");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "repo/.ymir/local/settings.json",
        .data = "{\"mode\":\"ask\",\"policy\":{\"rules\":[{\"deny\":\"exec rm *\"}," ++
            "{\"allow\":\"exec curl *\"}]}}",
    });
    const loaded = try settings_files.load(
        arena,
        testing.io,
        tmp.dir,
        .{ .local = "repo/.ymir/local/settings.json" },
        .untrusted,
    );
    const policy = try load_settings(
        testing.allocator,
        &loaded.stack,
        .{ .workspace = "/p", .project = "/p" },
        null,
        .main,
        null,
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    // The narrower mode applies too.
    try testing.expectEqual(layers.Mode.ask, gate.policy.mode);
    const seam = gate.agent_gate();
    try testing.expect(seam.check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"rm -rf x\"}",
    }) == .deny);
    try testing.expect(seam.check(.{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"curl example.com\"}",
    }) == .ask);
}

test "policy gate: a worker's ask is a deny" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\",\"why\":\"the parent merges\"}]}"},
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .worker, clock.clock());
    defer gate.deinit();
    const result = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expect(std.mem.startsWith(
        u8,
        result.deny,
        "Blocked: no user to ask; the policy needs approval for exec git push " ++
            "(the global policy rule \"ask exec git push *\").",
    ));
}

// reference: src/agent_core/policy_ask_test.odin:100 (its no-user and timeout cases).
test "policy gate: a worker's ask goes up its chain; no user, or no answer in time, is a deny" {
    const db_module = @import("../workers/db.zig");
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "yw_b", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\",\"why\":\"the parent merges\"}]}"},
        .{ .workspace = "/p" },
    );
    policy.ask_timeout_ms = 0;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .worker, clock.clock());
    defer gate.deinit();
    gate.run = "yw_b";
    gate.asker = .{ .db = t.db };
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    // The top session has no process: unattended at once (the default), no row.
    const alone = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expectEqualStrings(
        "Blocked: no user to ask; the policy needs approval for exec git push " ++
            "(the global policy rule \"ask exec git push *\").",
        alone.deny,
    );
    // It listens: the row goes up; nobody answers in time, a deny.
    try db_module.bell_put(t.db, 40001, "sup:s1", 1);
    const late = gate.agent_gate().check(.{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expectEqualStrings(
        "Blocked: nobody answered the approval in time, so the ask is a deny " ++
            "(the global policy rule \"ask exec git push *\").",
        late.deny,
    );
    var rows = try t.db.prepare("SELECT origin, holder, answer FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("yw_b", rows.column_text(0));
    try testing.expectEqualStrings("sup:s1", rows.column_text(1));
    try testing.expectEqualStrings("timeout", rows.column_text(2));
    try testing.expect(!try rows.step());
    // Each ask's audit row is an ask with the chain's answer.
    var statement = try db.prepare(
        "SELECT decision, answer, answered_by FROM policy_event ORDER BY rowid",
    );
    defer statement.finalize();
    for ([_][]const u8{ "unattended", "timeout" }) |expected| {
        try testing.expect(try statement.step());
        try testing.expectEqualStrings("ask", statement.column_text(0));
        try testing.expectEqualStrings(expected, statement.column_text(1));
        try testing.expectEqualStrings("policy", statement.column_text(2));
    }
    try testing.expect(!try statement.step());
}

// reference: src/agent_core/policy_ask_test.odin:100 (its tail, lines 143-152: the worker
// "lonely" whose top session has no process; then `"unattended":"wait"` with a 0.1 s
// `ask_timeout_s`).
test "policy_worker_approval: no client is a deny at once; unattended wait times out" {
    const db_module = @import("../workers/db.zig");
    const SystemClock = @import("../clock.zig").SystemClock;
    var clock: SystemClock = .init(testing.io);
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "lonely", .parent = "sup:gone", .state = .running },
        "gone",
        null,
    );
    const project = "{\"rules\":[{\"allow\":\"exec make *\"},{\"ask\":\"exec npm publish *\"}," ++
        "{\"deny\":\"exec npm pack *\",\"why\":\"no tarballs\"}]}";
    const chain = "{\"rules\":[{\"ask\":\"exec make *\"}]}";
    const policy = try Policy.load(
        testing.allocator,
        &.{ null, null, project, null, chain },
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .worker, clock.clock());
    defer gate.deinit();
    gate.run = "lonely";
    gate.asker = .{ .db = t.db };
    const call: agent_module.ToolCall = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"make all\"}",
    };
    // nobody to ask (the top session's process is gone): a deny at once
    const alone = gate.agent_gate().check(call);
    try testing.expect(std.mem.find(
        u8,
        alone.deny,
        "no user to ask; the policy needs approval for exec make all",
    ) != null);
    // unattended wait: up to ask_timeout_s, then a deny
    const wait = "{\"unattended\":\"wait\",\"ask_timeout_s\":0.1," ++
        "\"rules\":[{\"allow\":\"exec make *\"}]}";
    gate.policy.deinit();
    gate.policy = try Policy.load(
        testing.allocator,
        &.{ null, null, wait, null, chain },
        .{ .workspace = "/p" },
    );
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const late = gate.agent_gate().check(call);
    const spent_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(std.mem.find(u8, late.deny, "nobody answered") != null);
    try testing.expect(spent_ms >= 100);
    try testing.expect(spent_ms < 5_000);
}

test "policy_refusal_coord: spawn, signal, msg and plan rules refuse coordination calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"spawn * model=*opus*\",\"why\":\"workers run on " ++
        "cheaper models here\"},{\"deny\":\"signal yw_keep\"},{\"deny\":\"msg *\"}," ++
        "{\"deny\":\"plan create\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const opus = "Blocked by the project policy: workers run on cheaper models here " ++
        "(rule \"deny spawn * model=*opus*\").";
    const Case = struct { tool: []const u8, args: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{
            .tool = "worker",
            .args = "{\"action\":\"start\",\"task\":\"x\",\"model\":\"p/claude-opus-4\"," ++
                "\"worktree\":false}",
            .text = opus,
        },
        .{
            .tool = "worker",
            .args = "{\"action\":\"start\",\"task\":\"x\",\"model\":\"p/claude-sonnet-4\"," ++
                "\"worktree\":false}",
            .text = "",
        },
        .{
            .tool = "subagent",
            .args = "{\"role\":\"worker\",\"task\":\"x\",\"model\":\"p/opus\",\"worktree\":false}",
            .text = opus,
        },
        .{ .tool = "consult", .args = "{\"question\":\"q\",\"model\":\"p/opus\"}", .text = opus },
        .{
            .tool = "worker",
            .args = "{\"action\":\"cancel\",\"id\":\"yw_keep\"}",
            .text = "Blocked by the project policy rule \"deny signal yw_keep\".",
        },
        .{ .tool = "worker", .args = "{\"action\":\"cancel\",\"id\":\"yw_other\"}", .text = "" },
        .{
            .tool = "msg",
            .args = "{\"action\":\"send\",\"to\":\"supervisor\",\"text\":\"x\"}",
            .text = "Blocked by the project policy rule \"deny msg *\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"create\",\"title\":\"t\"}",
            .text = "Blocked by the project policy rule \"deny plan create\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"step\",\"step\":1,\"state\":\"active\"}",
            .text = "",
        },
    };
    for (cases) |case| try expect_routes(&gate, arena, case.tool, case.args, case.text);
}

/// The caller's model and one ended child run in a worktree, for the coordination actions.
const CallerRuns = struct {
    fn runs() check_module.Runs {
        return .{ .vtable = &VTABLE };
    }

    const VTABLE: check_module.Runs.VTable = .{
        .caller_model = caller_model,
        .worktree_default = worktree_default,
        .run = run,
    };

    fn caller_model(_: ?*anyopaque, _: std.mem.Allocator) check_module.Error![]const u8 {
        return "p/claude-opus-4";
    }

    fn worktree_default(_: ?*anyopaque, _: std.mem.Allocator) check_module.Error!bool {
        return false;
    }

    fn run(
        _: ?*anyopaque,
        _: std.mem.Allocator,
        name: []const u8,
    ) check_module.Error!?check_module.RunFacts {
        if (!std.mem.eql(u8, name, "yw_r")) return null;
        return .{
            .id = "yw_r",
            .role = .worker,
            .model = "p/sonnet",
            .worktree = true,
            .state = .done,
            .child = true,
        };
    }
};

test "policy_refusal_coord: a deny rule refuses each coordination action the call makes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"spawn * model=* worktree=yes\"}," ++
        "{\"deny\":\"spawn reviewer *\"},{\"deny\":\"spawn * model=*opus*\"}," ++
        "{\"deny\":\"msg yw_b\"},{\"deny\":\"exec git log\"}," ++
        "{\"deny\":\"plan close\"},{\"deny\":\"plan review\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    gate.runs = CallerRuns.runs();
    const blocked = "Blocked by the project policy rule ";
    const Case = struct { tool: []const u8, args: []const u8, text: []const u8 };
    const cases = [_]Case{
        // A boolean worktree.
        .{
            .tool = "worker",
            .args = "{\"action\":\"start\",\"task\":\"x\",\"model\":\"p/s\",\"worktree\":true}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // No model: the caller's.
        .{
            .tool = "subagent",
            .args = "{\"role\":\"worker\",\"task\":\"x\",\"worktree\":false}",
            .text = blocked ++ "\"deny spawn * model=*opus*\".",
        },
        // A resume: the run's own model and worktree.
        .{
            .tool = "worker",
            .args = "{\"action\":\"resume\",\"id\":\"yw_r\",\"text\":\"go\"}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // A msg that wakes an ended child resumes it.
        .{
            .tool = "msg",
            .args = "{\"to\":\"yw_r\",\"text\":\"go on\"}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // The agent of the start.
        .{
            .tool = "worker",
            .args = "{\"action\":\"start\",\"task\":\"x\",\"agent\":\"reviewer\"," ++
                "\"model\":\"p/s\"," ++
                "\"worktree\":false}",
            .text = blocked ++ "\"deny spawn reviewer *\".",
        },
        // Each recipient of a list.
        .{
            .tool = "msg",
            .args = "{\"action\":\"call\",\"to\":[\"yw_a\",\"yw_b\"],\"text\":\"x\"}",
            .text = blocked ++ "\"deny msg yw_b\".",
        },
        .{
            .tool = "msg",
            .args = "{\"action\":\"call\",\"to\":[\"yw_a\"],\"text\":\"x\"}",
            .text = "",
        },
        // The git sub-command that git_state runs.
        .{
            .tool = "git_state",
            .args = "{\"log\":5}",
            .text = blocked ++ "\"deny exec git log\".",
        },
        // The plan verbs of a step's state and an entry's kind, and a plan's starts.
        .{
            .tool = "plan",
            .args = "{\"action\":\"step\",\"step\":1,\"state\":\"done\"}",
            .text = blocked ++ "\"deny plan close\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"entry\",\"kind\":\"review\",\"text\":\"ok\"}",
            .text = blocked ++ "\"deny plan review\".",
        },
        .{
            .tool = "plan",
            .args = "{\"title\":\"t\",\"steps\":[{\"title\":\"a\",\"task\":\"x\"," ++
                "\"worktree\":false}]}",
            .text = blocked ++ "\"deny spawn * model=*opus*\".",
        },
    };
    for (cases) |case| {
        expect_routes(&gate, arena, case.tool, case.args, case.text) catch |err| {
            std.debug.print("{s} {s}\n", .{ case.tool, case.args });
            return err;
        };
    }
}

test "policy_approval_batch: a worker's batch posts all its asks before it waits for any" {
    const db_module = @import("../workers/db.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    // The tree: the top session listens; mid is its worker; builder and sib are mid's.
    for ([_][2][]const u8{
        .{ "mid", "sup:top" },
        .{ "builder", "mid" },
        .{ "sib", "mid" },
    }) |pair| try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = pair[0], .parent = pair[1], .state = .running },
        "top",
        null,
    );
    try db_module.bell_put(t.db, 40001, "sup:top", 1);
    const project = "{\"rules\":[{\"allow\":\"exec make *\"},{\"ask\":\"exec npm publish *\"}," ++
        "{\"deny\":\"exec npm pack *\",\"why\":\"no tarballs\"}]}";
    const chain = "{\"rules\":[{\"ask\":\"exec make *\"},{\"ask\":\"exec npm *\"}]}";
    var builder = try fixture_gate(&.{ null, null, project, null, chain }, .worker, &clock);
    defer builder.deinit();
    builder.run = "builder";
    builder.asker = .{ .db = t.db };
    var mid = try fixture_gate(&.{ null, null, project }, .worker, &clock);
    defer mid.deinit();
    mid.run = "mid";
    // Both gates return without a wait: each ask is posted.
    const seam = builder.agent_gate();
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const make_a = "{\"command\":\"make a\"}";
    const make_b = "{\"command\":\"make b\"}";
    const first = seam.post(arena, .{ .id = "c1", .name = "bash", .args = make_a });
    const second = seam.post(arena, .{ .id = "c2", .name = "bash", .args = make_b });
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 1_000);
    try testing.expect(first == .pending);
    try testing.expect(second == .pending);
    // Both rows are open and held by mid before any wait.
    var rows = try t.db.prepare("SELECT id, origin, holder FROM approval ORDER BY id");
    defer rows.finalize();
    var ids: [2]i64 = undefined;
    for (&ids) |*id| {
        try testing.expect(try rows.step());
        id.* = rows.column_int(0);
        try testing.expectEqualStrings("builder", rows.column_text(1));
        try testing.expectEqualStrings("mid", rows.column_text(2));
    }
    try testing.expect(!try rows.step());
    try testing.expect(ids[0] != ids[1]);
    // Mid's policy allows make: each ask settles with its answer.
    const for_user = try mid.approval_server().serve_rows(t.db, arena, 6, "mid", "sup:top");
    try testing.expectEqual(0, for_user.len);
    try testing.expect(seam.settle(arena, first.pending) == .allow);
    try testing.expect(seam.settle(arena, second.pending) == .allow);
}

fn stop_later(flag: *std.atomic.Value(bool)) void {
    defer flag.store(true, .release);
    testing.io.sleep(.fromMilliseconds(50), .awake) catch return;
}

// no reference test: git grep -n 'run was stopped' a0301b53d -- 'src/**/*_test.odin'
// (no hit; the stop path is policy_ask.odin:330 approval_wait).
test "policy gate: a stop ends a worker's open ask at once, as a deny that closes the row" {
    const db_module = @import("../workers/db.zig");
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "yw_b", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    try db_module.bell_put(t.db, 40001, "sup:s1", 1);
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"}]}"},
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .worker, clock.clock());
    defer gate.deinit();
    gate.run = "yw_b";
    gate.asker = .{ .db = t.db };
    // The ask waits up to the default timeout (600 s); the stop comes while it is open.
    try testing.expectEqual(layers.ASK_TIMEOUT_MS_DEFAULT, gate.policy.ask_timeout_ms);
    var stop: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, stop_later, .{&stop});
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const result = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
        .stop = &stop,
    });
    const spent_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    thread.join();
    try testing.expect(spent_ms < 5_000);
    try testing.expect(std.mem.find(u8, result.deny, "the run was stopped") != null);
    var rows = try t.db.prepare("SELECT answer, note FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("deny", rows.column_text(0));
    try testing.expectEqualStrings("the run was stopped", rows.column_text(1));
    try testing.expect(!try rows.step());
}

test "policy gate: MCP tools allow, ask and deny by server and tool, each refusal audited" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"}," ++
            "{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    try testing.expect(seam.check(.{
        .id = "m1",
        .name = "mcp__notes__list",
        .args = "{}",
    }) == .allow);
    const asked = seam.check(.{
        .id = "m2",
        .name = "mcp__files__write",
        .args = "{\"path\":\"a.txt\"}",
    });
    try testing.expectEqualStrings("m2", asked.ask.call_id);
    try testing.expectEqualStrings("mcp__files__write", asked.ask.tool);
    try testing.expectEqualStrings("mcp files/write\x00", asked.ask.asked);
    try testing.expect(asked.ask.audit_id > 0);
    const denied = seam.check(.{
        .id = "m3",
        .name = "mcp__web__fetch",
        .args = "{\"url\":\"https://a\"}",
    });
    try testing.expect(std.mem.find(u8, denied.deny, "no web tools") != null);
    // A name without its server, or arguments that are not an object, never reach a server.
    try testing.expect(seam.check(.{ .id = "m4", .name = "mcp__notes", .args = "{}" }) == .deny);
    try testing.expect(seam.check(.{
        .id = "m5",
        .name = "mcp__notes__list",
        .args = "[1]",
    }) == .deny);
    var statement = try db.prepare("SELECT count(*) FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 4), statement.column_int(0));
}

/// A gate with plugin tool rules and an audit table: `notes` allowed, `files/write` asked,
/// `web` denied.
const PluginGate = struct {
    clock: FakeClock,
    gate: PolicyGate,
    db: sqlite.Db,

    fn init(fixture: *PluginGate) !void {
        fixture.clock = .{ .wall = 5 };
        const policy = try Policy.load(
            testing.allocator,
            &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"}," ++
                "{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"},
            .{ .workspace = "/p", .project = "/p" },
        );
        fixture.gate = .init(testing.allocator, testing.io, policy, .main, fixture.clock.clock());
        fixture.db = try sqlite.Db.open(":memory:", .read_write_create);
        for (@import("../store/schema.zig").of(.run_session).objects) |object| {
            if (std.mem.eql(u8, object.name, "policy_event")) try fixture.db.exec(object.sql);
        }
        fixture.gate.db = fixture.db;
    }

    fn deinit(fixture: *PluginGate) void {
        fixture.gate.deinit();
        fixture.db.close();
    }

    fn audit_rows(fixture: *PluginGate) !i64 {
        var statement = try fixture.db.prepare("SELECT count(*) FROM policy_event");
        defer statement.finalize();
        try testing.expect(try statement.step());
        return statement.column_int(0);
    }
};

test "policy gate: a plugin tool allowed by its plugin rule runs" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p1",
        .name = "plugin__notes__list",
        .args = "{}",
    }) == .allow);
}

test "policy gate: a plugin tool asked by its rule names the action mcp plugin/tool" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    const asked = fixture.gate.agent_gate().check(.{
        .id = "p2",
        .name = "plugin__files__write",
        .args = "{\"path\":\"a.txt\"}",
    });
    try testing.expectEqualStrings("mcp files/write\x00", asked.ask.asked);
}

test "policy gate: a plugin tool denied by its rule gets the rule's reason" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    const denied = fixture.gate.agent_gate().check(.{
        .id = "p3",
        .name = "plugin__web__fetch",
        .args = "{}",
    });
    try testing.expect(std.mem.find(u8, denied.deny, "no web tools") != null);
}

test "policy gate: a plugin tool refusal writes an audit row" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = fixture.gate.agent_gate().check(.{
        .id = "p4",
        .name = "plugin__web__fetch",
        .args = "{}",
    });
    try testing.expectEqual(@as(i64, 1), try fixture.audit_rows());
}

test "policy gate: a plugin tool name without its tool is denied" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p5",
        .name = "plugin__notes",
        .args = "{}",
    }) == .deny);
}

test "policy gate: a plugin tool with arguments that are not an object is denied" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p6",
        .name = "plugin__notes__list",
        .args = "[1]",
    }) == .deny);
}

test "policy gate: a plugin tool with no rule follows the mode" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.gate.policy.mode = .ask;
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p7",
        .name = "plugin__other__run",
        .args = "{}",
    }) == .ask);
}

test "policy gate: check_bound binds parent, writes through allowed leaf link, keeps deny" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/real.txt", .data = "ok\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "keep\n" });

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const secret = try std.fs.path.join(arena, &.{ base, "denied/secret.txt" });
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    try tmp.dir.symLink(io, secret, "work/to_denied.txt", .{});
    try tmp.dir.symLink(io, "real.txt", "work/to_allowed.txt", .{});
    try tmp.dir.symLink(io, "loop_b", "work/loop_a", .{});
    try tmp.dir.symLink(io, "loop_a", "work/loop_b", .{});

    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .worker;
    var clock: FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .worker, clock.clock());
    defer gate.deinit();

    // 1. Leaf symlink to a denied file is refused by role confinement (no handle returned).
    var denied_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b1",
        .name = "write",
        .args = "{\"path\":\"to_denied.txt\",\"content\":\"x\"}",
    });
    defer denied_bound.deinit(io);
    try testing.expect(denied_bound.result == .deny);
    try testing.expect(denied_bound.write_target == null);
    try testing.expect(std.mem.find(u8, denied_bound.result.deny, "role worker") != null);

    // 2. Leaf symlink to an allowed file binds to the real target's parent and writes through.
    var link_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b2",
        .name = "write",
        .args = "{\"path\":\"to_allowed.txt\",\"content\":\"updated\"}",
    });
    defer link_bound.deinit(io);
    try testing.expect(link_bound.result == .allow);
    try testing.expect(link_bound.write_target != null);
    try testing.expectEqualStrings("real.txt", link_bound.write_target.?.leaf);
    try link_bound.write_target.?.write_atomic(io, "updated\n");
    const link_st = try tmp.dir.statFile(io, "work/to_allowed.txt", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, link_st.kind);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("updated\n", try tmp.dir.readFile(io, "work/real.txt", &buf));

    // 3. Symlink loop is refused with the unresolved-link hard lock.
    var loop_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b3",
        .name = "write",
        .args = "{\"path\":\"loop_a\",\"content\":\"x\"}",
    });
    defer loop_bound.deinit(io);
    try testing.expect(loop_bound.result == .deny);
    try testing.expect(loop_bound.write_target == null);
    try testing.expect(
        std.mem.find(u8, loop_bound.result.deny, "cannot resolve link target") != null,
    );

    // 4. Normal write binds real parent handle; swapping parent after check keeps write off denied.
    var ok_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b4",
        .name = "write",
        .args = "{\"path\":\"sub/out.txt\",\"content\":\"ok\"}",
    });
    defer ok_bound.deinit(io);
    try testing.expect(ok_bound.result == .allow);
    try testing.expect(ok_bound.write_target != null);
    try tmp.dir.rename("work/sub", tmp.dir, "work/sub_old", io);
    try tmp.dir.symLink(io, denied_dir, "work/sub", .{ .is_directory = true });
    try ok_bound.write_target.?.write_atomic(io, "ok\n");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    try testing.expectEqualStrings("ok\n", try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf));
}
