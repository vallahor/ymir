//! The things a policy decides on. The check never matches tool names: each call becomes one
//! or more actions first, so `write`, `edit`, a nested `write{}` and `echo > f` in bash all
//! meet the same `file.write` rule.

const std = @import("std");
const assert = std.debug.assert;

/// What an action does. The word of each kind in a rule is `KIND_WORDS`.
pub const Kind = enum(u8) {
    /// A program and its argument words.
    exec,
    /// A real path that is read.
    file_read,
    /// A real path that is written.
    file_write,
    /// A host[:port] or `*`.
    net,
    /// A git sub-command, with its risky flag: `push.force`, `reset.hard`, `worktree.remove`.
    git,
    /// A subagent id that gets a signal.
    signal,
    /// A named secret set.
    secret,
    /// `<kind> model=<id> worktree=yes|no`.
    spawn,
    /// A recipient.
    msg,
    /// A plan verb: create, step, close, review, done, decide.
    plan,
    /// `server/tool`; a plugin tool is `plugin/tool`.
    mcp,
    /// An opaque PowerShell command. Bash rules and grants do not match it.
    powershell,
};

pub const KIND_WORDS = std.EnumArray(Kind, []const u8).init(.{
    .exec = "exec",
    .file_read = "file.read",
    .file_write = "file.write",
    .net = "net",
    .git = "git",
    .signal = "signal",
    .secret = "secret",
    .spawn = "spawn",
    .msg = "msg",
    .plan = "plan",
    .mcp = "mcp",
    .powershell = "powershell",
});

pub fn kind_word(kind: Kind) []const u8 {
    return KIND_WORDS.get(kind);
}

/// The kind of a rule word; null: not a kind.
pub fn kind_parse(word: []const u8) ?Kind {
    return KIND_BY_WORD.get(word);
}

const KIND_BY_WORD = blk: {
    const kinds = std.enums.values(Kind);
    var pairs: [kinds.len]struct { []const u8, Kind } = undefined;
    for (kinds, 0..) |kind, position| pairs[position] = .{ KIND_WORDS.get(kind), kind };
    break :blk std.StaticStringMap(Kind).initComptime(pairs);
};

/// A set of words for one lookup, built at compile time.
pub fn word_set(comptime words: []const []const u8) std.StaticStringMap(void) {
    var pairs: [words.len]struct { []const u8 } = undefined;
    for (words, 0..) |word, position| pairs[position] = .{word};
    return .initComptime(pairs);
}

/// The target of a file kind is a path; the other kinds have words.
pub fn is_file(kind: Kind) bool {
    return kind == .file_read or kind == .file_write;
}

/// One action. The target is a view: a real path for the file kinds, words for the others.
pub const Action = struct {
    kind: Kind,
    target: []const u8,
    /// When `kind == .exec`, the exact words of a single, unwrapped, non-compound bash command
    /// whose program word contains no `/`; empty otherwise.
    simple_argv: []const []const u8 = &.{},
};

/// The order is the strength: deny > ask > allow.
pub const Decision = enum(u8) {
    allow,
    ask,
    deny,

    pub fn stronger(a: Decision, b: Decision) bool {
        return @backingInt(a) > @backingInt(b);
    }
};

pub const DECISION_WORDS = std.EnumArray(Decision, []const u8).init(.{
    .allow = "allow",
    .ask = "ask",
    .deny = "deny",
});

/// Where a decision comes from, lowest first. The floor runs first and nothing overrides it.
/// The user-owned layers (global, project local, session) decide: the most local one with a
/// matching rule wins. The narrow layers (project shared, subagent chain, role) only add a deny
/// or an ask. The mode decides when no rule does.
pub const Layer = enum(u8) {
    floor,
    global,
    project_shared,
    project_local,
    session,
    subagent_chain,
    role,
    mode,
    /// The inline-code policy (`inline_code.zig`): a refusal before any rule.
    inline_code,
};

/// The layer names of the audit log and the texts.
pub const LAYER_NAMES = std.EnumArray(Layer, []const u8).init(.{
    .floor = "floor",
    .global = "global",
    .project_shared = "project_shared",
    .project_local = "project",
    .session = "session",
    .subagent_chain = "subagent",
    .role = "role",
    .mode = "mode",
    .inline_code = "inline_code",
});

pub fn layer_name(layer: Layer) []const u8 {
    return LAYER_NAMES.get(layer);
}

/// The layers that come from a settings JSON text, in the order of `Policy.load`'s argument.
pub const TEXT_LAYERS = [_]Layer{
    .global,
    .project_shared,
    .project_local,
    .session,
    .subagent_chain,
};

/// Does the layer belong to the user (it decides), or does it only narrow?
pub fn is_user_owned(layer: Layer) bool {
    return switch (layer) {
        .global, .project_local, .session => true,
        .floor, .project_shared, .subagent_chain, .role, .mode, .inline_code => false,
    };
}

/// The roots that the named path sets expand to. Empty: the set has no root here and matches
/// nothing. `workspace` is the subagent's worktree, else the project.
pub const Roots = struct {
    home: []const u8 = "",
    /// An additional lock root, never used to expand a tool argument.
    account_home: []const u8 = "",
    /// The runner state directory, including a user-supplied override.
    state: []const u8 = "",
    project: []const u8 = "",
    workspace: []const u8 = "",
    tmp: []const u8 = "",
    /// The per-run folder exported as YMIR_SCRATCH, not the system @tmp root.
    scratch: []const u8 = "",
    /// The subagent's own writable run output folder (`<project>/.ymir/local/runs/<own-id>/out`).
    run_dir: []const u8 = "",
    /// The session's own spill folder (`<spill-root>/<session>`).
    spill: []const u8 = "",
};

test "kind words parse back" {
    for (std.enums.values(Kind)) |kind| {
        try std.testing.expectEqual(kind, kind_parse(kind_word(kind)).?);
    }
    try std.testing.expect(kind_parse("file") == null);
    try std.testing.expect(Decision.deny.stronger(.ask));
    try std.testing.expect(!Decision.allow.stronger(.ask));
    assert(TEXT_LAYERS.len == 5);
}
