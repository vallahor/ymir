//! The policy layers, their rules and the decision. The floor runs first and nothing
//! overrides it. Then the most local user-owned layer with a matching rule decides (session,
//! then project local, then global); inside it deny > ask > allow, then the longest pattern.
//! Then each narrow layer (the shared project file, the subagent chain, a layer whose policy does
//! not parse, the role) adds its deny or ask over a weaker decision; its allow is ignored. When
//! no rule decides, the mode does, and the verdict names the layer `.mode`.

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const rules = @import("rules.zig");
const shell_hygiene = @import("shell_hygiene.zig");
const Program = @import("bash.zig").Program;
const Document = @import("../wire/document.zig");
const Index = @import("../wire/document.zig").Index;
const languages = @import("../settings/languages.zig");
const sandbox_level = @import("../sandbox/level.zig");
pub const Kind = action.Kind;
pub const Action = action.Action;
pub const Decision = action.Decision;
pub const Layer = action.Layer;
pub const Roots = action.Roots;
pub const Rule = rules.Rule;

/// The longest expanded path pattern.
pub const GLOB_BYTES_MAX: u32 = 4096;
/// The ask timeout when no layer sets `ask_timeout_s`.
pub const ASK_TIMEOUT_MS_DEFAULT: u32 = 600 * std.time.ms_per_s;
/// The longest `ask_timeout_s`; a longer value counts as this.
pub const ASK_TIMEOUT_S_MAX: u32 = 24 * 3600;

/// What a subagent that meets an ask does when the next hop is a top session with no live
/// process (`unattended`): a deny at once (`deny`, the default) or a wait up to the ask
/// timeout.
pub const Unattended = enum { deny, wait };

/// The preset base policy on top of the floor (settings key `mode`).
pub const Mode = enum {
    read_only,
    ask,
    auto,
    full,

    /// The mode of a settings value; null: not a mode.
    pub fn parse(word: []const u8) ?Mode {
        return by_word.get(word);
    }

    /// The settings word of the mode.
    pub fn text(mode: Mode) []const u8 {
        return switch (mode) {
            .read_only => "read-only",
            .ask => "ask",
            .auto => "auto",
            .full => "full",
        };
    }

    const by_word = std.StaticStringMap(Mode).initComptime(.{
        .{ "read-only", .read_only },
        .{ "ask", .ask },
        .{ "auto", .auto },
        .{ "full", .full },
    });
};

/// The role adds a narrow layer: a subagent writes only in its worktree, its temp folder and
/// its own runs/<id>/out folder,
/// and asks before a push, a branch delete or a worktree remove; a reviewer or a consultant
/// does not write, runs only read-only programs and starts nobody.
pub const Role = enum { main, subagent, reviewer, consultant };

/// Programs that only read. The read-only mode and the reviewer roles allow only these.
pub const READ_ONLY_PROGRAMS = [_][]const u8{
    "ls",   "cat",  "head", "tail",     "grep",  "rg",     "find", "wc",       "stat",
    "file", "pwd",  "echo", "which",    "diff",  "tree",   "du",   "df",       "sort",
    "uniq", "cut",  "tr",   "realpath", "test",  "true",   "date", "basename", "dirname",
    "env",  "less", "more", "jq",       "uname", "whoami",
};

/// Git sub-commands that only read.
pub const READ_ONLY_GIT = [_][]const u8{
    "status",       "diff",        "log",      "show",       "blame",
    "rev-parse",    "ls-files",    "grep",     "describe",   "shortlog",
    "for-each-ref", "branch.list", "tag.list", "stash.list", "stash.show",
};

/// The verdict on one action. The strings are views into the policy or static text.
pub const Verdict = struct {
    decision: Decision,
    /// The rule text, `deny exec git push *`; empty for a mode or role verdict without a rule.
    rule: []const u8 = "",
    layer: Layer,
    /// The text the model sees on a deny: the rule's `why`, else empty.
    why: []const u8 = "",
    /// A floor hard lock: the name its deny text gives ("": not a hard lock).
    lock: []const u8 = "",
    /// Closed shell-boundary reason when a runtime shadow attempt caused the refusal.
    shadow_reason: ?shell_hygiene.ShadowReason = null,
};
/// A path denied to one kind, for the OS sandbox.
pub const DenyPath = struct {
    glob: []const u8,
    layer: Layer,
    /// The rule text as the user wrote it, `deny file.write locked/**`: refusals name it.
    rule: []const u8,
};

/// The named sets of the floor.
pub const FloorSet = enum { ymir_state, secrets, startup };

pub const FloorPath = struct {
    set: FloorSet,
    glob: []const u8,
};

const Range = struct { start: u32 = 0, count: u32 = 0 };

/// Where a holder sends a subagent's ask that its own policy allows (`escalate` entries).
pub const EscalateTo = enum { user, parent_model };

/// In ask mode, which bash calls that run in the OS sandbox skip the card (`sandbox_bash`):
/// none, the read-only commands, or all.
pub const SandboxBash = enum { ask, read, all };

/// The network of sandboxed shells (`sandbox_net`).
pub const SandboxNet = enum { off, localhost, allowlist, on };

/// Whether the security policy gate evaluates tool calls (`policy_enabled`).
pub const PolicySwitch = enum(u8) { off, on };

/// Fallback verdict when `policy_enabled == .on` and no rule matches (`policy_default`).
pub const PolicyDefault = enum(u8) { ask, deny };

/// High-level tool and surface capability classes governed by `deny_caps` and wildcard rules.
pub const Capability = enum(u8) {
    /// Shell execution (`run{}`, `procs{}`, `action.Kind.exec` / `.powershell`).
    shell,
    /// File modifications (`edit{}`, `write{}`, `action.Kind.file_write`).
    write,
    /// Outbound HTTP (`http{}`, `action.Kind.net`).
    http,
    /// Git operations (`git.*`, `action.Kind.git`).
    git,
    /// Subagent and workflow delegation (`subagent.*`, `workflow.*`, `action.Kind.spawn`).
    subagent,
    /// External MCP tools (`mcp.*`, `action.Kind.mcp`).
    mcp,

    pub fn name(cap: Capability) []const u8 {
        return @tagName(cap);
    }

    pub fn parse(raw: []const u8) ?Capability {
        return std.meta.stringToEnum(Capability, raw);
    }

    /// Maps a policy `action.Kind` to its governing capability, or `null` when ungoverned.
    pub fn from_action_kind(kind: Kind) ?Capability {
        return switch (kind) {
            .exec, .powershell => .shell,
            .file_write => .write,
            .net => .http,
            .git => .git,
            .spawn => .subagent,
            .mcp => .mcp,
            .file_read, .signal, .secret, .msg, .plan => null,
        };
    }

    /// Wildcard-inference rule kind corresponding to each capability.
    pub fn wildcard_kind(cap: Capability) Kind {
        return switch (cap) {
            .shell => .exec,
            .write => .file_write,
            .http => .net,
            .git => .git,
            .subagent => .spawn,
            .mcp => .mcp,
        };
    }
};

pub const CapabilitySet = std.EnumSet(Capability);

const CAP_DENY_RULES = std.EnumArray(Capability, []const u8).init(.{
    .shell = "deny_caps shell",
    .write = "deny_caps write",
    .http = "deny_caps http",
    .git = "deny_caps git",
    .subagent = "deny_caps subagent",
    .mcp = "deny_caps mcp",
});

const CAP_DENY_WHYS = std.EnumArray(Capability, []const u8).init(.{
    .shell = "capability 'shell' is disabled by active access policy",
    .write = "capability 'write' is disabled by active access policy",
    .http = "capability 'http' is disabled by active access policy",
    .git = "capability 'git' is disabled by active access policy",
    .subagent = "capability 'subagent' is disabled by active access policy",
    .mcp = "capability 'mcp' is disabled by active access policy",
});

/// Simple JSON-friendly string-array rule lists accepted inside a `policy` object alongside
/// `rules`. Directories cover both reads and writes (`<dir>/**` when no wildcard is present).
pub const SimpleRuleList = enum {
    allow_dirs,
    deny_dirs,
    allow_cmds,
    deny_cmds,
    allow_net,
    deny_net,
};
/// One `escalate` entry: `rule` holds its `match` pattern and its `why`.
pub const Escalation = struct { rule: Rule, to: EscalateTo };

pub const Policy = struct {
    arena_state: std.heap.ArenaAllocator,
    rules: []const Rule,
    globs: []const rules.Glob,
    words: []const rules.Word,
    /// Each layer's rules, sorted by kind, and inside it each kind's rules.
    ranges: std.EnumArray(Layer, Range),
    kind_ranges: std.EnumArray(Layer, std.EnumArray(Kind, Range)),
    /// The layers whose policy does not parse: they deny every action and count as narrow.
    closed: std.EnumSet(Layer),
    /// Explicitly denied capabilities declared via `deny_caps` per parsed layer.
    layer_deny_caps: std.EnumArray(Layer, CapabilitySet) = .initFill(.empty),
    /// Union of `layer_deny_caps` across all active layers for O(1) fast-path enforcement.
    deny_caps_all: CapabilitySet = .empty,
    /// Why each closed layer does not parse, in layer order.
    errors: []const []const u8,
    roots: Roots,
    /// `@workspace/**`, for the ask mode's free reads; empty without a workspace.
    workspace_glob: []const u8,
    mode: Mode = .auto,
    role: Role = .main,
    /// Whether the policy gate is active (`policy_enabled`). Direct `Policy.load` defaults to
    /// `.on` for rule evaluation; `PolicyGate.load_settings` applies `table.zig` default `.off`.
    enabled: PolicySwitch = .on,
    /// Fallback verdict when `policy_enabled == .on` and no rule matches (`policy_default`).
    default_decision: PolicyDefault = .ask,
    /// True when `default_decision` governs unmatched actions instead of `mode`.
    use_policy_default: bool = false,
    /// The most local `ask_timeout_s`, in ms.
    ask_timeout_ms: u32 = ASK_TIMEOUT_MS_DEFAULT,
    /// The most local `unattended`.
    unattended: Unattended = .deny,
    /// The `escalate` entries of every layer that parses, in layer order.
    escalations: []const Escalation = &.{},
    /// The language table of the settings in force, in the policy's arena; null: the built-in
    /// table. The inline-code policy reads the project's language from it.
    languages: ?languages.Table = null,
    /// The configured user file is only writable by the user. Lives in the policy arena.
    library_roots_file: []const u8 = "",
    /// The `sandbox_bash` setting in force.
    sandbox_bash: SandboxBash = .all,
    /// The `sandbox_net` setting in force.
    sandbox_net: SandboxNet = .allowlist,
    /// The floor locks of the `sandbox_level` in force: a floor rule of another lock does not
    /// decide and is not lowered to the OS sandbox.
    floor_locks: sandbox_level.FloorLocks = .full,
    /// Declared check/test command prefixes from checks.json allowed for `.reviewer` execs.
    /// Owned by `arena_state`.
    reviewer_checks: []const []const []const u8 = &.{},

    /// Reads the policy of each layer. `layers_json[i]` is the `policy` JSON text of
    /// `action.TEXT_LAYERS[i]` (global, project shared, project local, session, subagent
    /// chain); null or a missing item: that layer sets no policy. A text that does not parse
    /// makes its layer deny every action. The floor is always there.
    pub fn load(
        gpa: std.mem.Allocator,
        layers_json: []const ?[]const u8,
        roots: Roots,
    ) std.mem.Allocator.Error!Policy {
        assert(layers_json.len <= action.TEXT_LAYERS.len);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Builder = .{ .arena = arena, .roots = roots };
        try builder.floor();
        for (action.TEXT_LAYERS, 0..) |layer, i| {
            const text = if (i < layers_json.len) layers_json[i] else null;
            try builder.layer(layer, text orelse continue);
        }
        // Allocate before the arena state is copied out: a later node would be lost.
        const workspace_glob = try set_glob(arena, roots.workspace);
        return .{
            .arena_state = arena_state,
            .rules = builder.rules.items,
            .globs = builder.globs.items,
            .words = builder.words.items,
            .ranges = builder.ranges,
            .kind_ranges = builder.kind_ranges,
            .closed = builder.closed,
            .layer_deny_caps = builder.layer_deny_caps,
            .deny_caps_all = builder.deny_caps_all(),
            .errors = builder.errors.items,
            .roots = roots,
            .workspace_glob = workspace_glob,
            .ask_timeout_ms = builder.ask_timeout_ms,
            .unattended = builder.unattended,
            .escalations = builder.escalations.items,
        };
    }

    /// The `escalate` entry of any layer that matches `action_in`: a `user` entry before a
    /// `parent_model` one, else the first. Null: none.
    pub fn escalation(policy: *const Policy, action_in: Action) ?Escalation {
        var buffer: [rules.TARGET_WORDS_MAX][]const u8 = undefined;
        const prepared: rules.Subject = .init(action_in, &buffer);
        var found: ?Escalation = null;
        for (policy.escalations) |entry| {
            if (entry.rule.kind != action_in.kind) continue;
            if (!rules.rule_match(&entry.rule, policy.globs, policy.words, &prepared)) continue;
            switch (entry.to) {
                .user => return entry,
                .parent_model => if (found == null) {
                    found = entry;
                },
            }
        }
        return found;
    }

    pub fn deinit(policy: *Policy) void {
        policy.arena_state.deinit();
        policy.* = undefined;
    }

    /// Copies the project's declared test/check command prefixes into this policy's arena.
    pub fn set_reviewer_checks(
        policy: *Policy,
        commands: []const []const []const u8,
    ) std.mem.Allocator.Error!void {
        const arena = policy.arena_state.allocator();
        var list: std.ArrayList([]const []const u8) = .empty;
        for (commands) |cmd| {
            if (cmd.len == 0) continue;
            if (Program.of(basename(cmd[0])) == .git) continue;
            const words = try arena.alloc([]const u8, cmd.len);
            for (cmd, words) |w, *dst| dst.* = try arena.dupe(u8, w);
            try list.append(arena, words);
        }
        policy.reviewer_checks = list.items;
    }

    /// The rules of one layer.
    pub fn layer_rules(policy: *const Policy, layer: Layer) []const Rule {
        const range = policy.ranges.get(layer);
        return policy.rules[range.start..][0..range.count];
    }

    /// Capabilities disabled by this policy and optional OS sandbox network lockdown.
    /// When `policy.enabled == .off`, `mode != .read_only`, and `sandbox_net_off == false`,
    /// always returns an empty set so default OFF-OFF incurs zero prompt or cache impact.
    pub fn disabled_capabilities(policy: *const Policy, sandbox_net_off: bool) CapabilitySet {
        var disabled: CapabilitySet = .empty;
        if (sandbox_net_off) disabled.insert(.http);
        if (policy.mode == .read_only) disabled.insert(.write);
        if (policy.enabled == .off) return disabled;

        disabled.setUnion(policy.deny_caps_all);

        for (std.enums.values(Capability)) |cap| {
            if (disabled.contains(cap)) continue;
            if (policy.is_wildcard_denied(cap.wildcard_kind())) disabled.insert(cap);
        }
        return disabled;
    }

    fn is_wildcard_denied(policy: *const Policy, kind: Kind) bool {
        // Narrow layers (project_shared, subagent_chain, or any closed layer) cannot be
        // overridden by user-owned allow rules.
        for (action.TEXT_LAYERS) |layer| {
            const narrow = layer == .project_shared or layer == .subagent_chain or
                policy.closed.contains(layer);
            if (!narrow) continue;
            if (policy.layer_has_wildcard_deny(layer, kind)) return true;
        }
        // User-owned layers from most local to least local: a more local allow/ask rule
        // overrides a broader wildcard deny in a less local layer.
        for ([_]Layer{ .session, .project_local, .global }) |layer| {
            if (policy.closed.contains(layer)) continue;
            if (policy.layer_has_wildcard_deny(layer, kind)) return true;
            if (policy.layer_has_non_deny(layer, kind)) return false;
        }
        return false;
    }

    fn layer_has_wildcard_deny(policy: *const Policy, layer: Layer, kind: Kind) bool {
        const range = policy.kind_ranges.getPtrConst(layer).getPtrConst(kind).*;
        for (policy.rules[range.start..][0..range.count]) |rule| {
            if (rule.decision == .deny and is_wildcard_pattern(kind, rule.pattern)) return true;
        }
        return false;
    }

    fn layer_has_non_deny(policy: *const Policy, layer: Layer, kind: Kind) bool {
        const range = policy.kind_ranges.getPtrConst(layer).getPtrConst(kind).*;
        for (policy.rules[range.start..][0..range.count]) |rule| {
            if (rule.decision != .deny) return true;
        }
        return false;
    }

    fn deny_cap_layer(policy: *const Policy, cap: Capability) ?Layer {
        for ([_]Layer{
            .subagent_chain,
            .project_shared,
            .session,
            .project_local,
            .global,
        }) |layer| {
            if (policy.closed.contains(layer)) continue;
            if (policy.layer_deny_caps.get(layer).contains(cap)) return layer;
        }
        return null;
    }
    /// The decision on one action. No allocation: the rules and globs are ready.
    pub fn decide(policy: *const Policy, action_in: Action) Verdict {
        var buffer: [rules.TARGET_WORDS_MAX][]const u8 = undefined;
        const prepared: rules.Subject = .init(action_in, &buffer);
        const floor = policy.layer_decide(.floor, &prepared);
        if (floor) |index| return rule_verdict(&policy.rules[index]);
        return policy.decide_layers(action_in, &prepared);
    }

    /// The decision on one action without the floor rules: the policy layers, the mode and
    /// the role. The pre-run check of a call that a hard lock refuses when it runs.
    pub fn decide_rules(policy: *const Policy, action_in: Action) Verdict {
        var buffer: [rules.TARGET_WORDS_MAX][]const u8 = undefined;
        const prepared: rules.Subject = .init(action_in, &buffer);
        return policy.decide_layers(action_in, &prepared);
    }

    /// Read-only mode verdict only, without custom policy layers, floor rules, or `policy_default`.
    pub fn decide_read_only(action_in: Action) Verdict {
        const denial = read_only_denial(action_in) orelse return .{
            .decision = .allow,
            .layer = .mode,
        };
        return .{
            .decision = .deny,
            .layer = .mode,
            .rule = "mode read-only",
            .why = denial.why(),
        };
    }

    fn decide_layers(
        policy: *const Policy,
        action_in: Action,
        subject: *const rules.Subject,
    ) Verdict {
        if (action_in.kind == .powershell) {
            if (policy.opaque_shell_refusal()) |denied| return denied;
        }
        var verdict: ?Verdict = null;
        for ([_]Layer{ .session, .project_local, .global }) |layer| {
            if (policy.closed.contains(layer)) continue;
            if (policy.layer_decide(layer, subject)) |index| {
                verdict = rule_verdict(&policy.rules[index]);
                break;
            }
        }
        var result = verdict orelse policy.mode_verdict(action_in);
        // A rule's allow or ask never widens the read-only mode; a rule's deny keeps its text.
        if (verdict != null and result.decision != .deny and policy.mode == .read_only) {
            const mode = policy.mode_verdict(action_in);
            if (mode.decision == .deny) result = mode;
        }
        for ([_]Layer{
            .global,
            .project_shared,
            .project_local,
            .session,
            .subagent_chain,
        }) |layer| {
            const narrow = layer == .project_shared or layer == .subagent_chain or
                policy.closed.contains(layer);
            if (!narrow and action_in.kind != .powershell) continue;
            const index = policy.layer_decide(layer, subject) orelse continue;
            const rule = &policy.rules[index];
            // An opaque shell deny cannot be narrowed to an individual effect of the command.
            if (!narrow and rule.decision != .deny) continue;
            if (rule.decision != .allow and
                rule.decision.stronger(result.decision)) result = rule_verdict(rule);
        }
        if (policy.deny_caps_all.count() > 0 and result.decision != .deny) {
            if (policy.deny_caps_all.contains(.git) and is_git_exec(action_in)) {
                result = deny_cap_verdict(.git, policy.deny_cap_layer(.git) orelse .global);
            } else if (Capability.from_action_kind(action_in.kind)) |cap| {
                if (policy.deny_caps_all.contains(cap)) {
                    result = deny_cap_verdict(cap, policy.deny_cap_layer(cap) orelse .global);
                }
            }
        }
        const role = policy.role_verdict(action_in);
        if (role.decision.stronger(result.decision)) result = role;
        return result;
    }

    fn opaque_shell_refusal(policy: *const Policy) ?Verdict {
        if (policy.role == .subagent) return .{
            .decision = .deny,
            .layer = .role,
            .rule = "role subagent",
            .why = "cannot confine PowerShell writes to the subagent's worktree and temp folder",
        };
        for (policy.rules) |rule| {
            if (rule.layer == .floor or policy.closed.contains(rule.layer)) continue;
            if (!action.is_file(rule.kind) or rule.decision != .deny) continue;
            return .{
                .decision = .deny,
                .layer = rule.layer,
                .rule = rule.text,
                .why = "cannot verify the PowerShell command against this file deny",
            };
        }
        return null;
    }

    /// The index of the rule of `layer` that decides `subject`: the strongest decision, then
    /// the longest pattern. Null: no rule of the layer matches.
    fn layer_decide(policy: *const Policy, layer: Layer, subject: *const rules.Subject) ?u32 {
        const range = policy.kind_ranges.getPtrConst(layer).getPtrConst(subject.action.kind).*;
        var best: ?u32 = null;
        var index = range.start;
        while (index < range.start + range.count) : (index += 1) {
            const rule = &policy.rules[index];
            if (!policy.floor_kept(rule)) continue;
            if (!rules.rule_match(rule, policy.globs, policy.words, subject)) continue;
            if (best) |at| {
                const current = &policy.rules[at];
                const stronger = rule.decision.stronger(current.decision);
                const longer = rule.decision == current.decision and rule.weight > current.weight;
                if (stronger or longer) best = index;
            } else best = index;
        }
        return best;
    }

    fn mode_verdict(policy: *const Policy, subject: Action) Verdict {
        if (policy.use_policy_default) {
            return switch (policy.default_decision) {
                .ask => {
                    if (subject.kind == .file_read and policy.workspace_glob.len > 0 and
                        rules.glob_match(policy.workspace_glob, subject.target))
                    {
                        return .{ .decision = .allow, .layer = .mode };
                    }
                    return .{
                        .decision = .ask,
                        .layer = .mode,
                        .rule = "policy_default ask",
                        .why = "policy_default is ask and no rule matches this action",
                    };
                },
                .deny => .{
                    .decision = .deny,
                    .layer = .mode,
                    .rule = "policy_default deny",
                    .why = "policy_default is deny and no rule allows this action",
                },
            };
        }
        return switch (policy.mode) {
            .auto, .full => if (subject.kind == .powershell) .{
                .decision = .ask,
                .layer = .mode,
                .rule = "unclassified PowerShell command",
                .why = "PowerShell commands require approval unless a matching rule allows them",
            } else .{ .decision = .allow, .layer = .mode },
            .ask => {
                if (subject.kind == .file_read and policy.workspace_glob.len > 0 and
                    rules.glob_match(policy.workspace_glob, subject.target))
                {
                    return .{ .decision = .allow, .layer = .mode };
                }
                return .{
                    .decision = .ask,
                    .layer = .mode,
                    .rule = "mode ask",
                    .why = "the ask mode asks before this action",
                };
            },
            .read_only => decide_read_only(subject),
        };
    }

    fn descendant(path: []const u8, root: []const u8) bool {
        return root.len > 0 and path.len > root.len and std.mem.startsWith(u8, path, root) and
            (std.fs.path.isSep(root[root.len - 1]) or std.fs.path.isSep(path[root.len]));
    }

    fn reviewer_temp_writable(policy: *const Policy, path: []const u8) bool {
        return descendant(path, policy.roots.scratch);
    }

    fn has_shell_expansion(word: []const u8) bool {
        return std.mem.findAny(u8, word, "$`*?[]{}~") != null;
    }

    fn pattern_word_matches(actual: []const u8, expected: []const u8) bool {
        if (has_shell_expansion(actual)) return false;
        const open = std.mem.findScalar(u8, expected, '{');
        const close = std.mem.findScalarLast(u8, expected, '}');
        if (open == null and close == null) return std.mem.eql(u8, actual, expected);
        const start = open orelse return false;
        const end = close orelse return false;
        if (end <= start) return false;
        const prefix = expected[0..start];
        const suffix = expected[end + 1 ..];
        if (std.mem.findScalar(u8, prefix, '}') != null) return false;
        if (std.mem.findScalar(u8, suffix, '{') != null) return false;
        if (prefix.len == 0 and (actual.len == 0 or actual[0] == '-')) return false;
        if (prefix.len == 0 and suffix.len == 0) return true;
        return actual.len >= prefix.len + suffix.len and
            std.mem.startsWith(u8, actual, prefix) and
            std.mem.endsWith(u8, actual, suffix);
    }

    fn reviewer_check_allowed(policy: *const Policy, argv: []const []const u8) bool {
        if (policy.reviewer_checks.len == 0 or argv.len == 0) return false;
        if (has_shell_expansion(argv[0])) return false;
        if (std.mem.findScalar(u8, argv[0], '/') != null) return false;
        if (Program.of(argv[0]) == .git) return false;
        for (policy.reviewer_checks) |pattern| {
            if (pattern.len != argv.len) continue;
            if (!std.mem.eql(u8, argv[0], pattern[0])) continue;
            var matched = true;
            for (pattern[1..], argv[1..]) |expected, actual| {
                if (!pattern_word_matches(actual, expected)) {
                    matched = false;
                    break;
                }
            }
            if (matched) return true;
        }
        return false;
    }

    fn subagent_writable(policy: *const Policy, path: []const u8) bool {
        const scratch = policy.roots.scratch;
        if (descendant(path, scratch)) return true;
        const run_dir = policy.roots.run_dir;
        if (descendant(path, run_dir)) return true;
        const spill = policy.roots.spill;
        if (descendant(path, spill)) return true;
        const workspace = policy.roots.workspace;
        const paths = @import("../platform/paths.zig");
        if (workspace.len == 0) return false;
        if (std.fs.path.dirname(scratch)) |parent| {
            // In a shared checkout the workspace includes the scratch of every run.
            if (paths.is_inside(.native, parent, workspace) and
                paths.is_inside(.native, path, parent)) return false;
        }
        if (std.fs.path.dirname(run_dir)) |own_run| {
            // In a shared checkout the workspace includes the run folder of every run.
            const runs_parent = std.fs.path.dirname(own_run) orelse own_run;
            if (paths.is_inside(.native, runs_parent, workspace) and
                paths.is_inside(.native, path, runs_parent)) return false;
        }
        return descendant(path, workspace);
    }

    fn role_verdict(policy: *const Policy, subject: Action) Verdict {
        const allow: Verdict = .{ .decision = .allow, .layer = .role };
        switch (policy.role) {
            .main => return allow,
            .subagent => {
                if (subject.kind == .file_write) {
                    if (!policy.subagent_writable(subject.target)) return .{
                        .decision = .deny,
                        .layer = .role,
                        .rule = "role subagent",
                        .why = "a subagent writes only in its worktree, its temp folder and " ++
                            "its own runs/<id>/out folder",
                    };
                }
                if (subject.kind == .git and rules.words_match(
                    "push|push.*|branch.delete|worktree.remove",
                    subject.target,
                )) return .{
                    .decision = .ask,
                    .layer = .role,
                    .rule = "role subagent",
                    .why = "the parent merges: a subagent asks before a push, a branch " ++
                        "delete or a worktree remove",
                };
                return allow;
            },
            .reviewer => {
                // A reviewer may ask a consultant, as the reference lets it.
                const consultant = rules.words_match("consultant", subject.target);
                if (subject.kind == .spawn and !consultant) return .{
                    .decision = .deny,
                    .layer = .role,
                    .rule = "role reviewer",
                    .why = "a reviewer or a consultant starts no agents",
                };
                if (subject.kind == .file_write and policy.reviewer_temp_writable(subject.target)) {
                    return allow;
                }
                if (subject.kind == .exec and policy.reviewer_check_allowed(subject.simple_argv)) {
                    return allow;
                }
                const denial = read_only_denial(subject) orelse return allow;
                return .{
                    .decision = .deny,
                    .layer = .role,
                    .rule = "role reviewer",
                    .why = denial.why(),
                };
            },
            .consultant => {
                if (subject.kind == .spawn) return .{
                    .decision = .deny,
                    .layer = .role,
                    .rule = "role reviewer",
                    .why = "a reviewer or a consultant starts no agents",
                };
                const denial = read_only_denial(subject) orelse return allow;
                return .{
                    .decision = .deny,
                    .layer = .role,
                    .rule = "role reviewer",
                    .why = denial.why(),
                };
            },
        }
    }

    /// False for a floor rule whose lock the sandbox level took away. A floor rule's
    /// `source_position` is its index in `FLOOR`.
    fn floor_kept(policy: *const Policy, rule: *const Rule) bool {
        if (rule.layer != .floor) return true;
        assert(rule.source_position < FLOOR.len);
        return policy.floor_locks.contains(FLOOR[rule.source_position].group);
    }

    /// The paths that `kind` may not touch, from the floor and every deny rule of a layer
    /// (the narrow ones too). The sandbox lowers the literal ones; the code check keeps the
    /// rest. The globs are views into the policy.
    pub fn deny_paths(
        policy: *const Policy,
        gpa: std.mem.Allocator,
        kind: Kind,
        out: *std.ArrayList(DenyPath),
    ) std.mem.Allocator.Error!void {
        assert(action.is_file(kind));
        for (policy.rules) |*rule| {
            if (rule.kind != kind or rule.decision != .deny) continue;
            if (!policy.floor_kept(rule)) continue;
            for (policy.globs[rule.glob_start..][0..rule.glob_count]) |glob| {
                try out.append(gpa, .{ .glob = glob.text, .layer = rule.layer, .rule = rule.text });
            }
        }
    }
};

/// Why the read-only mode or a reviewer role denies an action.
pub const ReadOnlyDenial = enum {
    file_write,
    net,
    mcp,
    spawn,
    git,
    program,

    /// The text of the verdict.
    pub fn why(denial: ReadOnlyDenial) []const u8 {
        return switch (denial) {
            .file_write => "this mode does not write files",
            .net => "this mode opens no network connection",
            .mcp => "this mode runs no MCP tool",
            .spawn => "this mode starts only consultants",
            .git => "this mode runs only read-only git commands",
            .program => "this mode runs only read-only programs",
        };
    }
};

/// Why the read-only mode or a reviewer role denies `subject`; null: it only reads.
pub fn read_only_denial(subject: Action) ?ReadOnlyDenial {
    switch (subject.kind) {
        .file_read, .msg, .plan, .secret, .signal => return null,
        .file_write => return .file_write,
        .net => return .net,
        .mcp => return .mcp,
        .spawn => {
            if (rules.words_match("consultant", subject.target)) return null;
            return .spawn;
        },
        .git => {
            var words = std.mem.tokenizeScalar(u8, subject.target, ' ');
            const sub = words.next() orelse return null;
            if (READ_ONLY_GIT_SET.has(sub)) return null;
            return .git;
        },
        .powershell => return .program,
        .exec => {
            var words = std.mem.tokenizeScalar(u8, subject.target, ' ');
            const program = basename(words.next() orelse return null);
            if (Program.of(program) == .git) {
                if (READ_ONLY_GIT_SET.has(words.next() orelse "")) return null;
                return .git;
            }
            if (READ_ONLY_PROGRAM_SET.has(program)) return null;
            return .program;
        },
    }
}

const READ_ONLY_PROGRAM_SET = action.word_set(&READ_ONLY_PROGRAMS);
const READ_ONLY_GIT_SET = action.word_set(&READ_ONLY_GIT);

/// A layer's policy that does not parse.
const ParseError = std.mem.Allocator.Error || error{
    NotJson,
    NotObject,
    RuleNotObject,
    NoDecision,
    UnparsableRule,
    UnknownCapability,
};

/// The rule text of `UnparsableRule` or bad name of `UnknownCapability`.
const ParseDiagnostics = struct { rule: []const u8 = "" };

fn parse_failure_text(
    err: error{ NotJson, NotObject, RuleNotObject, NoDecision },
) []const u8 {
    return switch (err) {
        error.NotJson => "not JSON",
        error.NotObject => "not a policy object",
        error.RuleNotObject => "rule is not an object",
        error.NoDecision => "rule without deny, ask or allow",
    };
}

/// A policy's parse failure under the name of its source: "project : not JSON", or for a
/// rule "project: unparsable rule: <rule>".
fn failure_message(
    arena: std.mem.Allocator,
    name: []const u8,
    err: ParseError,
    diagnostics: ParseDiagnostics,
) std.mem.Allocator.Error![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnparsableRule => arena.print(
            "{s}: unparsable rule: {s}",
            .{ name, diagnostics.rule },
        ),
        error.UnknownCapability => arena.print(
            "{s}: unknown capability in deny_caps: {s}",
            .{ name, diagnostics.rule },
        ),
        else => |e| arena.print("{s} : {s}", .{ name, parse_failure_text(e) }),
    };
}

/// Why a start's own policy gives no subagent chain.
pub const ChainDiagnostics = struct { why: []const u8 = "" };

/// `OwnPolicy`: the start's own policy does not parse (`ChainDiagnostics.why`).
pub const ChainError = std.mem.Allocator.Error || error{OwnPolicy};

/// Where a coordinator gets the subagent chain of a start: the caller's policy in force.
pub const ChainSource = struct {
    context: *anyopaque,
    chain_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        own: []const u8,
        diagnostics: *ChainDiagnostics,
    ) ChainError![]const u8,

    pub fn chain(
        source: ChainSource,
        arena: std.mem.Allocator,
        own: []const u8,
        diagnostics: *ChainDiagnostics,
    ) ChainError![]const u8 {
        return source.chain_fn(source.context, arena, own, diagnostics);
    }
};

/// The subagent-chain layer that a subagent starts with, as policy JSON text: every deny and
/// ask rule of the caller's text layers (its own chain too, so a subagent's child gets the
/// chain again), then those of the start's own policy `own`. The allows are dropped: the
/// layer only narrows. "" when there are none.
pub fn subagent_chain(
    arena: std.mem.Allocator,
    policy: *const Policy,
    own: []const u8,
    diagnostics: *ChainDiagnostics,
) ChainError![]const u8 {
    var builder: Builder = .{ .arena = arena, .roots = policy.roots };
    if (own.len > 0) {
        var parse_diagnostics: ParseDiagnostics = .{};
        if (builder.parse(.subagent_chain, own, &parse_diagnostics)) |_| {} else |err| {
            diagnostics.why = try failure_message(arena, "subagent start", err, parse_diagnostics);
            return error.OwnPolicy;
        }
    }
    var chain: std.ArrayList(*const Rule) = .empty;
    for (action.TEXT_LAYERS) |layer| {
        for (policy.layer_rules(layer)) |*rule| {
            if (rule.decision != .allow) try chain.append(arena, rule);
        }
    }
    for (builder.rules.items) |*rule| {
        if (rule.decision != .allow) try chain.append(arena, rule);
    }
    var chain_deny_caps = policy.deny_caps_all;
    chain_deny_caps.setUnion(builder.layer_deny_caps.get(.subagent_chain));
    if (chain.items.len == 0 and chain_deny_caps.count() == 0) return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    write_chain(&out.writer, arena, chain.items, chain_deny_caps) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return out.written();
}

fn write_chain(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    chain: []const *const Rule,
    deny_caps: CapabilitySet,
) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    if (deny_caps.count() > 0) {
        try json.objectField("deny_caps");
        try json.beginArray();
        for (std.enums.values(Capability)) |cap| {
            if (deny_caps.contains(cap)) try json.write(cap.name());
        }
        try json.endArray();
    }
    try json.objectField("rules");
    try json.beginArray();
    for (chain) |rule| {
        try json.beginObject();
        try json.objectField(action.DECISION_WORDS.get(rule.decision));
        try json.write(try arena.print(
            "{s} {s}",
            .{ action.kind_word(rule.kind), rule.pattern },
        ));
        if (rule.why.len > 0) {
            try json.objectField("why");
            try json.write(rule.why);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// `/bin/rm` is `rm`.
pub fn basename(word: []const u8) []const u8 {
    var start = word.len;
    while (start > 0 and word[start - 1] != '/' and word[start - 1] != '\\') start -= 1;
    return word[start..];
}

fn rule_verdict(rule: *const Rule) Verdict {
    return .{
        .decision = rule.decision,
        .rule = rule.text,
        .layer = rule.layer,
        .why = rule.why,
        .lock = rule.lock,
    };
}

fn deny_cap_verdict(cap: Capability, layer: Layer) Verdict {
    return .{
        .decision = .deny,
        .rule = CAP_DENY_RULES.get(cap),
        .layer = layer,
        .why = CAP_DENY_WHYS.get(cap),
    };
}

fn is_git_exec(action_in: Action) bool {
    if (action_in.kind != .exec) return false;
    var words = std.mem.tokenizeAny(u8, action_in.target, " \t");
    const program = basename(words.next() orelse return false);
    return Program.of(program) == .git;
}

fn is_wildcard_pattern(kind: Kind, pattern: []const u8) bool {
    const trimmed = std.mem.trim(u8, pattern, " \t");
    if (action.is_file(kind)) {
        return std.mem.eql(u8, trimmed, "**") or std.mem.eql(u8, trimmed, "*");
    }
    return std.mem.eql(u8, trimmed, "*");
}

/// `<root>/**`; empty when the root is empty.
fn set_glob(arena: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![]const u8 {
    if (root.len == 0) return "";
    return arena.print("{s}/**", .{trim_separator(root)});
}

fn trim_separator(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    return path[0..end];
}

/// Is `path` absolute on some OS: `/x`, `\x`, `C:\x` or `C:/x`?
pub fn is_absolute(path: []const u8) bool {
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) return true;
    return path.len > 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and
        (path[2] == '/' or path[2] == '\\');
}

/// The home's login and startup files (`@startup`): each runs code at the user's next login
/// or git call, and no normal task writes one.
const STARTUP_FILES = [_][]const u8{
    "/.bashrc",
    "/.bash_profile",
    "/.bash_login",
    "/.profile",
    "/.zshrc",
    "/.zshenv",
    "/.zprofile",
    "/.zlogin",
    "/.config/fish/**",
    "/.gitconfig",
    "/.config/git/**",
    "/Library/LaunchAgents/**",
    "/.config/systemd/user/**",
    "/.config/autostart/**",
};

/// The globs of `@ymir_state`, `@secrets` and `@startup` under `roots` (the state folder
/// too), in `arena`. A set whose root is empty gives no glob.
pub fn floor_paths(
    arena: std.mem.Allocator,
    roots: Roots,
) std.mem.Allocator.Error![]const FloorPath {
    var out: std.ArrayList(FloorPath) = .empty;
    const project = trim_separator(roots.project);
    if (project.len > 0) {
        for ([_][]const u8{
            "/.ymir/settings.json",
            "/.ymir/settings.zon",
            "/.ymir/*.db*",
            "/.ymir/local/settings.json",
            "/.ymir/local/settings.zon",
            "/.ymir/local/*.db*",
            // A session's own settings (mode, sandbox), Claude settings and session db:
            // only ymir writes them.
            "/.ymir/local/sessions/*/settings.json",
            "/.ymir/local/sessions/*/settings.zon",
            "/.ymir/local/sessions/*/claude-settings.json",
            "/.ymir/local/runs/*/settings.json",
            "/.ymir/local/runs/*/settings.zon",
            "/.ymir/local/runs/*/claude-settings.json",
            "/.ymir/local/runs/*/session.db*",
        }) |suffix| {
            try out.append(arena, .{
                .set = .ymir_state,
                .glob = try std.mem.concat(arena, u8, &.{ project, suffix }),
            });
        }
    }
    // The runner's state folder (a `--state` or `YMIR_STATE_DIR` folder too): its settings and
    // trust store decide the level, so only ymir writes them.
    const state = trim_separator(roots.state);
    if (state.len > 0) {
        try out.append(arena, .{
            .set = .ymir_state,
            .glob = try std.mem.concat(arena, u8, &.{ state, "/**" }),
        });
    }
    for ([_][]const u8{ roots.home, roots.account_home }, 0..) |root, i| {
        const home = trim_separator(root);
        if (home.len == 0 or
            (i == 1 and std.mem.eql(u8, home, trim_separator(roots.home))))
        {
            continue;
        }
        try out.append(arena, .{
            .set = .ymir_state,
            .glob = try std.mem.concat(arena, u8, &.{ home, "/.ymir/**" }),
        });
        for ([_][]const u8{
            "/.ssh/**",
            "/.aws/**",
            "/.gnupg/**",
            "/.netrc",
            "/.docker/config.json",
            "/.config/gh/hosts.yml",
            "/.ymir/credentials*",
            "/.ymir/*.env",
            "/.ymir/env*",
            "/.claude/.credentials.json",
            "/.codex/auth.json",
            "/.kube/config",
        }) |suffix| {
            try out.append(
                arena,
                .{ .set = .secrets, .glob = try std.mem.concat(arena, u8, &.{ home, suffix }) },
            );
        }
        for (STARTUP_FILES) |suffix| {
            try out.append(
                arena,
                .{ .set = .startup, .glob = try std.mem.concat(arena, u8, &.{ home, suffix }) },
            );
        }
    }
    return out.items;
}

/// `lock`: a hard lock; its deny text is "Blocked by a hard lock: <lock>", the text the model
/// knows for it. The audit row keeps the floor layer and the rule.
const FloorRule = struct {
    /// The floor lock the rule belongs to: the sandbox level keeps or drops it.
    group: sandbox_level.FloorLock,
    decision: Decision = .deny,
    text: []const u8,
    why: []const u8,
    lock: []const u8 = "",
};

/// The floor: `full` mode keeps it; only the user's `sandbox_level` takes a lock of it away.
const FLOOR = [_]FloorRule{
    .{
        .group = .ymir_state,
        .text = "file.write @ymir_state",
        .why = "ymir's own state (databases, settings, policy files) is written only by ymir",
    },
    .{
        .group = .secrets,
        .text = "file.read @secrets",
        .why = "credentials stay out of the agent's reach",
    },
    .{
        .group = .secrets,
        .text = "file.write @secrets",
        .why = "credentials stay out of the agent's reach",
    },
    .{ .group = .secrets, .text = "secret *", .why = "credentials stay out of the agent's reach" },
    .{
        .group = .startup,
        .text = "file.write @startup",
        .why = "login and startup files run code at the user's next login; only the user " ++
            "changes them",
    },
    .{ .group = .ymir_state, .text = "signal ymir", .why = "the agent does not stop ymir itself" },
    .{
        .group = .commands,
        .text = "exec sudo|doas *",
        .why = "no command runs as another user",
        .lock = "sudo",
    },
    .{ .group = .commands, .text = "exec dd *", .why = "dd writes raw devices", .lock = "dd" },
    .{
        .group = .commands,
        .text = "exec mkfs* *",
        .why = "mkfs erases a file system",
        .lock = "mkfs",
    },
    .{
        .group = .secrets,
        .text = "exec security find-*-password|dump-keychain *",
        .why = "the keychain stays out of the agent's reach",
        .lock = "reads the keychain (security find-*-password)",
    },
};

const Builder = struct {
    arena: std.mem.Allocator,
    roots: Roots,
    rules: std.ArrayList(Rule) = .empty,
    globs: std.ArrayList(rules.Glob) = .empty,
    words: std.ArrayList(rules.Word) = .empty,
    ranges: std.EnumArray(Layer, Range) = .initFill(.{}),
    kind_ranges: std.EnumArray(Layer, std.EnumArray(Kind, Range)) = .initFill(.initFill(.{})),
    closed: std.EnumSet(Layer) = .empty,
    layer_deny_caps: std.EnumArray(Layer, CapabilitySet) = .initFill(.empty),
    errors: std.ArrayList([]const u8) = .empty,
    ask_timeout_ms: u32 = ASK_TIMEOUT_MS_DEFAULT,
    unattended: Unattended = .deny,
    escalations: std.ArrayList(Escalation) = .empty,

    fn deny_caps_all(builder: *const Builder) CapabilitySet {
        var all: CapabilitySet = .empty;
        for (action.TEXT_LAYERS) |layer_id| {
            if (builder.closed.contains(layer_id)) continue;
            all.setUnion(builder.layer_deny_caps.get(layer_id));
        }
        return all;
    }
    fn floor(builder: *Builder) std.mem.Allocator.Error!void {
        const start: u32 = @intCast(builder.rules.items.len);
        for (FLOOR) |entry| {
            const target = rules.parse_target(entry.text).?;
            try builder.add(.floor, entry.decision, target, entry.why);
            builder.rules.items[builder.rules.items.len - 1].lock = entry.lock;
        }
        builder.finish(.floor, start);
    }

    /// Sorts the layer's rules by kind (stable: file order stays inside a kind) and records
    /// the ranges.
    fn finish(builder: *Builder, layer_id: Layer, start: u32) void {
        const end: u32 = @intCast(builder.rules.items.len);
        const slice = builder.rules.items[start..end];
        assert(slice.len <= std.math.maxInt(u32));
        for (slice, 0..) |*rule, position| rule.source_position = @intCast(position);
        std.sort.block(Rule, slice, {}, struct {
            fn less(_: void, a: Rule, b: Rule) bool {
                return @backingInt(a.kind) < @backingInt(b.kind);
            }
        }.less);
        builder.ranges.set(layer_id, .{ .start = start, .count = end - start });
        var kinds: std.EnumArray(Kind, Range) = .initFill(.{});
        var index = start;
        while (index < end) : (index += 1) {
            const kind = builder.rules.items[index].kind;
            const range = kinds.getPtr(kind);
            if (range.count == 0) range.start = index;
            range.count += 1;
        }
        builder.kind_ranges.set(layer_id, kinds);
    }

    fn layer(builder: *Builder, layer_id: Layer, text: []const u8) std.mem.Allocator.Error!void {
        const start: u32 = @intCast(builder.rules.items.len);
        const escalations_start = builder.escalations.items.len;
        var diagnostics: ParseDiagnostics = .{};
        if (builder.parse(layer_id, text, &diagnostics)) |_| {} else |err| {
            builder.escalations.shrinkRetainingCapacity(escalations_start);
            builder.layer_deny_caps.set(layer_id, .empty);
            const name = action.layer_name(layer_id);
            const message = try failure_message(builder.arena, name, err, diagnostics);
            builder.rules.shrinkRetainingCapacity(start);
            builder.closed.insert(layer_id);
            try builder.errors.append(builder.arena, message);
            const closed_why = try builder.arena.print(
                "the policy does not parse, so it denies every action ({s})",
                .{message},
            );
            for (std.enums.values(Kind)) |kind| {
                const pattern = if (action.is_file(kind)) "**" else "*";
                try builder.add(layer_id, .deny, .{ .kind = kind, .pattern = pattern }, closed_why);
            }
        }
        builder.finish(layer_id, start);
    }

    /// Reads one layer's policy object; its first failure is an error. A `rules` value that
    /// is not an array gives no rules, and a decision key whose value is not a string is
    /// not read. The loops are bounded by the parsed text, whose source caps its size.
    fn parse(
        builder: *Builder,
        layer_id: Layer,
        text: []const u8,
        diagnostics: *ParseDiagnostics,
    ) ParseError!void {
        var document = Document.parse(builder.arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        };
        const root: Index = @fromBackingInt(0);
        if (document.tag(root) != .object) return error.NotObject;
        if (document.find(root, "ask_timeout_s")) |value| {
            // Whole or fractional seconds; a value that is not above 0 sets nothing.
            const seconds: f64 = switch (document.tag(value)) {
                .integer, .float => document.number(value),
                else => 0,
            };
            if (seconds > 0) {
                const capped = @min(seconds, @as(f64, ASK_TIMEOUT_S_MAX));
                builder.ask_timeout_ms = @intFromFloat(@ceil(capped * std.time.ms_per_s));
            }
        }
        if (document.find(root, "unattended")) |value| {
            // Any other word is the default: a deny at once.
            if (document.tag(value) == .string) {
                const word = document.string(value);
                builder.unattended = std.meta.stringToEnum(Unattended, word) orelse .deny;
            }
        }
        if (document.find(root, "escalate")) |entries| try builder.parse_escalate(
            layer_id,
            &document,
            entries,
        );
        try builder.parse_deny_caps(layer_id, &document, root, diagnostics);
        try builder.parse_simple_lists(layer_id, &document, root, diagnostics);
        const list = document.find(root, "rules") orelse return;
        if (document.tag(list) != .array) return;
        const count = document.len(list);
        for (0..count) |position| {
            const entry = document.element(list, @intCast(position));
            if (document.tag(entry) != .object) return error.RuleNotObject;
            var decision: Decision = undefined;
            var rule_text: ?[]const u8 = null;
            for ([_]Decision{ .deny, .ask, .allow }) |candidate| {
                const value = document.find(
                    entry,
                    action.DECISION_WORDS.get(candidate),
                ) orelse continue;
                if (document.tag(value) != .string) continue;
                decision = candidate;
                rule_text = document.string(value);
                break;
            }
            const written = rule_text orelse return error.NoDecision;
            const target = rules.parse_target(written) orelse {
                diagnostics.rule = written;
                return error.UnparsableRule;
            };
            var why: []const u8 = "";
            if (document.find(entry, "why")) |value| {
                if (document.tag(value) == .string) why = document.string(value);
            }
            try builder.add(layer_id, decision, target, why);
        }
    }

    /// Reads the closed-set `deny_caps` string array from `root`, rejecting unknown capability
    /// names as layer parse errors.
    fn parse_deny_caps(
        builder: *Builder,
        layer_id: Layer,
        document: *const Document,
        root: Index,
        diagnostics: *ParseDiagnostics,
    ) ParseError!void {
        const field = document.find(root, "deny_caps") orelse return;
        if (document.tag(field) != .array) {
            diagnostics.rule = "deny_caps";
            return error.UnparsableRule;
        }
        const count = document.len(field);
        for (0..count) |position| {
            const item = document.element(field, @intCast(position));
            if (document.tag(item) != .string) {
                diagnostics.rule = "deny_caps";
                return error.UnparsableRule;
            }
            const raw = std.mem.trim(u8, document.string(item), " \t");
            const cap = Capability.parse(raw) orelse {
                diagnostics.rule = raw;
                return error.UnknownCapability;
            };
            builder.layer_deny_caps.getPtr(layer_id).insert(cap);
        }
    }

    /// Reads the simple string-array rule lists (`allow_dirs`, `deny_dirs`, `allow_cmds`,
    /// `deny_cmds`, `allow_net`, `deny_net`) from `root` and lowers them into regular rules.
    fn parse_simple_lists(
        builder: *Builder,
        layer_id: Layer,
        document: *const Document,
        root: Index,
        diagnostics: *ParseDiagnostics,
    ) ParseError!void {
        for (std.enums.values(SimpleRuleList)) |list_kind| {
            const field = document.find(root, @tagName(list_kind)) orelse continue;
            if (document.tag(field) != .array) {
                diagnostics.rule = @tagName(list_kind);
                return error.UnparsableRule;
            }
            const count = document.len(field);
            for (0..count) |position| {
                const item = document.element(field, @intCast(position));
                if (document.tag(item) != .string) {
                    diagnostics.rule = @tagName(list_kind);
                    return error.UnparsableRule;
                }
                const raw = std.mem.trim(u8, document.string(item), " \t");
                if (raw.len == 0 or raw.len > rules.RULE_BYTES_MAX) {
                    diagnostics.rule = raw;
                    return error.UnparsableRule;
                }
                switch (list_kind) {
                    .allow_dirs, .deny_dirs => {
                        const decision: Decision = if (list_kind == .allow_dirs) .allow else .deny;
                        const pattern = try normalize_dir_pattern(builder.arena, raw);
                        try builder.add(
                            layer_id,
                            decision,
                            .{ .kind = .file_read, .pattern = pattern },
                            "",
                        );
                        try builder.add(
                            layer_id,
                            decision,
                            .{ .kind = .file_write, .pattern = pattern },
                            "",
                        );
                    },
                    .allow_cmds, .deny_cmds => {
                        const decision: Decision = if (list_kind == .allow_cmds) .allow else .deny;
                        try builder.add(layer_id, decision, .{ .kind = .exec, .pattern = raw }, "");
                    },
                    .allow_net, .deny_net => {
                        const decision: Decision = if (list_kind == .allow_net) .allow else .deny;
                        try builder.add(layer_id, decision, .{ .kind = .net, .pattern = raw }, "");
                    },
                }
            }
        }
    }

    fn normalize_dir_pattern(
        arena: std.mem.Allocator,
        raw: []const u8,
    ) std.mem.Allocator.Error![]const u8 {
        if (std.mem.findAny(u8, raw, "*|") != null) return raw;
        if (raw.len > 0 and raw[0] == '@') return raw;
        return arena.print("{s}/**", .{trim_separator(raw)});
    }
    /// Reads one layer's `escalate` list: each entry a `match` pattern, a `to` and an
    /// optional `why`. A list that is not an array and an entry without a valid match and
    /// `to` are skipped: they never change the layer's rules.
    fn parse_escalate(
        builder: *Builder,
        layer_id: Layer,
        document: *const Document,
        entries: Index,
    ) std.mem.Allocator.Error!void {
        if (document.tag(entries) != .array) return;
        const count = document.len(entries);
        for (0..count) |position| {
            const entry = document.element(entries, @intCast(position));
            if (document.tag(entry) != .object) continue;
            const match = string_of(document, entry, "match") orelse continue;
            const to = std.meta.stringToEnum(
                EscalateTo,
                string_of(document, entry, "to") orelse "",
            ) orelse continue;
            const target = rules.parse_target(match) orelse continue;
            const rule = try builder.rule_of(
                layer_id,
                .ask,
                target,
                string_of(document, entry, "why") orelse "",
            );
            try builder.escalations.append(builder.arena, .{ .rule = rule, .to = to });
        }
    }

    fn string_of(document: *const Document, object: Index, name: []const u8) ?[]const u8 {
        const value = document.find(object, name) orelse return null;
        if (document.tag(value) != .string) return null;
        return document.string(value);
    }

    fn add(
        builder: *Builder,
        layer_id: Layer,
        decision: Decision,
        target: rules.Target,
        why: []const u8,
    ) std.mem.Allocator.Error!void {
        try builder.rules.append(
            builder.arena,
            try builder.rule_of(layer_id, decision, target, why),
        );
    }

    /// A rule with its words and globs added to the shared lists.
    fn rule_of(
        builder: *Builder,
        layer_id: Layer,
        decision: Decision,
        target: rules.Target,
        why: []const u8,
    ) std.mem.Allocator.Error!Rule {
        const arena = builder.arena;
        var rule: Rule = .{
            .decision = decision,
            .kind = target.kind,
            .pattern = try arena.dupe(u8, target.pattern),
            .why = try arena.dupe(u8, why),
            .layer = layer_id,
        };
        rule.text = try arena.print("{s} {s} {s}", .{
            action.DECISION_WORDS.get(decision),
            action.kind_word(target.kind),
            rule.pattern,
        });
        rule.weight = @intCast(rule.pattern.len);
        if (rules.has_words(target.kind)) {
            rule.word_start = @intCast(builder.words.items.len);
            var words = std.mem.tokenizeScalar(u8, rule.pattern, ' ');
            var count: u32 = 0;
            while (words.next()) |word| : (count += 1) {
                if (count >= rules.WORDS_MAX) break;
                try builder.words.append(arena, .init(word));
            }
            rule.word_count = count;
        }
        if (action.is_file(target.kind)) {
            try builder.expand(&rule);
            rule.weight = 0;
            for (builder.globs.items[rule.glob_start..][0..rule.glob_count]) |glob| {
                rule.weight = @max(rule.weight, @as(u32, @intCast(glob.text.len)));
            }
        }
        return rule;
    }

    /// The globs of a file rule's pattern: a named set, `~/`, an absolute path, or a path
    /// under the workspace. A set with no root here matches nothing; with no workspace a relative
    /// pattern stays relative, so it still meets a relative target.
    fn expand(builder: *Builder, rule: *Rule) std.mem.Allocator.Error!void {
        const arena = builder.arena;
        const roots = builder.roots;
        rule.glob_start = @intCast(builder.globs.items.len);
        defer rule.glob_count = @as(u32, @intCast(builder.globs.items.len)) - rule.glob_start;
        const pattern = rule.pattern;
        const Set = struct { name: []const u8, root: []const u8 };
        const sets = [_]Set{
            .{ .name = "@project", .root = roots.project },
            .{ .name = "@worktree", .root = roots.workspace },
            .{ .name = "@workspace", .root = roots.workspace },
            .{ .name = "@tmp", .root = roots.tmp },
        };
        for (sets) |set| {
            if (!std.mem.startsWith(u8, pattern, set.name)) continue;
            const rest = pattern[set.name.len..];
            if (rest.len > 0 and rest[0] != '/') continue;
            if (set.root.len == 0) return;
            try builder.add_glob(try std.mem.concat(
                arena,
                u8,
                &.{ trim_separator(set.root), if (rest.len > 0) rest else "/**" },
            ));
            return;
        }
        const floor_set: ?FloorSet = if (pattern.len >= 2 and pattern[0] == '@')
            std.meta.stringToEnum(FloorSet, pattern[1..])
        else
            null;
        if (floor_set) |set| {
            for (try floor_paths(arena, roots)) |entry| {
                if (entry.set == set) try builder.add_glob(entry.glob);
            }
            if (set == .secrets) {
                rule.secret_names = true;
                rule.any_case = true;
            }
            if (set == .ymir_state) rule.any_case = true;
            return;
        }
        if (std.meta.stringToEnum(enum { @"**", @"*" }, pattern) != null) {
            try builder.add_glob("**");
            return;
        }
        if (std.mem.startsWith(u8, pattern, "~/")) {
            if (roots.home.len == 0) return;
            try builder.add_glob(try std.mem.concat(
                arena,
                u8,
                &.{ trim_separator(roots.home), pattern[1..] },
            ));
            return;
        }
        if (is_absolute(pattern)) {
            try builder.add_glob(trim_separator(pattern));
            return;
        }
        const relative = if (std.mem.startsWith(u8, pattern, "./")) pattern[2..] else pattern;
        if (roots.workspace.len == 0) {
            try builder.add_glob(trim_separator(relative));
            return;
        }
        try builder.add_glob(try std.mem.concat(
            arena,
            u8,
            &.{ trim_separator(roots.workspace), "/", trim_separator(relative) },
        ));
    }

    fn add_glob(builder: *Builder, glob: []const u8) std.mem.Allocator.Error!void {
        if (glob.len > GLOB_BYTES_MAX) return;
        try builder.globs.append(builder.arena, .init(glob));
    }
};
