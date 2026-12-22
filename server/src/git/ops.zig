//! Typed native Git operations for codemode (`git.<verb>{...}`).
//!
//! Single source of truth for:
//! - closed enum sets (`Verb`, `ResetMode`, `MergeMode`, `CherryPickMode`, `RebaseMode`,
//!   `StashAction`, `BranchAction`, `TagAction`, `PushMode`),
//! - flag-injection and `.git/` path validation,
//! - policy classification (matching `policy/bash.zig` actions and hard locks 1-to-1),
//! - direct shell-free git execution via `git/run.zig` with structured results.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const git_run = @import("run.zig");
const model_text = @import("../harness/model_text.zig");
const assert = std.debug.assert;

/// Output byte cap for a single typed git operation (1 MiB).
pub const OUTPUT_BYTES_MAX: usize = 1 << 20;
const LIST_LIMIT_DEFAULT: usize = 50;
const LIST_LIMIT_MAX: usize = 500;
const SHOW_LINES_MAX: usize = 400;
const BLAME_LINES_MAX: usize = 400;

/// Closed set of native typed `git.<verb>` operations.
/// Never includes `worktree` (managed worktrees belong exclusively to `subagent.*`) or `clean`.
pub const Verb = enum {
    // Read-only structured verbs
    status,
    diff,
    log,
    show,
    blame,
    rev_parse,
    branches,
    tags,
    stashes,
    // Mutating / hybrid verbs
    add,
    commit,
    cherry_pick,
    merge,
    rebase,
    @"switch",
    branch,
    tag,
    stash,
    restore,
    reset,
    fetch,
    pull,
    push,
    rm,
    mv,

    pub fn name(v: Verb) []const u8 {
        return @tagName(v);
    }

    /// True if this verb can mutate repository state or contact a remote.
    /// Hybrid verbs (`branch`, `tag`, `stash`) return true here so static/prerun analysis fails
    /// closed; runtime checks inspect their `action` field.
    pub fn might_mutate(v: Verb) bool {
        return switch (v) {
            .status,
            .diff,
            .log,
            .show,
            .blame,
            .rev_parse,
            .branches,
            .tags,
            .stashes,
            => false,
            .add,
            .commit,
            .cherry_pick,
            .merge,
            .rebase,
            .@"switch",
            .branch,
            .tag,
            .stash,
            .restore,
            .reset,
            .fetch,
            .pull,
            .push,
            .rm,
            .mv,
            => true,
        };
    }

    /// True if this verb talks to a remote network endpoint (uses `NETWORK_TIMEOUT_MS`).
    pub fn is_network(v: Verb) bool {
        return switch (v) {
            .fetch, .pull, .push => true,
            else => false,
        };
    }

    /// The keys of the verb's argument table, in the order of its signature.
    pub fn allowed_fields(v: Verb) []const []const u8 {
        return switch (v) {
            inline else => |verb| comptime key_names(verb),
        };
    }

    /// The line that `signature("git.<verb>")` gives: the request, which the field table of the
    /// verb renders, then the result.
    pub fn signature_line(v: Verb) []const u8 {
        return switch (v) {
            inline else => |verb| comptime (request_text(verb) ++ " -> {ok, exit, action, " ++
                result_fields(verb) ++ "stdout, stderr, text}"),
        };
    }

    /// The result fields of the verb alone, each with `, ` after it; every result has the others.
    fn result_fields(v: Verb) []const u8 {
        return switch (v) {
            .status => "branch, head, upstream, ahead, behind, clean, items={{code, path}}, ",
            .diff => "files, add, del, items, hunks?, ",
            .log => "commits={{hash, subject, files?}}, more, ",
            .show => "rev?, path?, ",
            .blame => "path, items={{line, last, commit, author, date, text}}, ",
            .rev_parse => "sha, ref, ",
            .branches => "current, items={{name, sha, current, upstream, remote}}, ",
            .tags => "items={{name, sha, subject}}, ",
            .stashes => "items={{ref, index, subject}}, ",
            .add, .restore, .rm, .mv => "changed, ",
            .commit => "sha, branch, changed, ",
            .cherry_pick, .merge, .rebase, .pull => "sha?, branch?, conflicts?, ",
            .@"switch" => "branch?, sha?, ",
            .branch => "branch?, items?, ",
            .tag => "items?, ",
            .stash => "items?, conflicts?, ",
            .reset => "sha?, branch?, changed?, ",
            .fetch, .push => "",
        };
    }

    pub fn example_call(v: Verb) []const u8 {
        return switch (v) {
            .status => "text(git.status{})",
            .diff => "text(git.diff{staged=true, hunks=true})",
            .log => "text(git.log{limit=10})",
            .show => "text(git.show{spec=\"HEAD:src/main.zig\"})",
            .blame => "text(git.blame{path=\"src/main.zig\", from=1, to=40})",
            .rev_parse => "text(git.rev_parse{ref=\"HEAD\", short=true})",
            .branches => "text(git.branches{})",
            .tags => "text(git.tags{limit=20})",
            .stashes => "text(git.stashes{})",
            .add => "text(git.add{paths={\"src/main.zig\"}})",
            .commit => "text(git.commit{message=\"Fix parser edge case\"})",
            .cherry_pick => "text(git.cherry_pick{rev=\"abc1234\"})",
            .merge => "text(git.merge{ref=\"main\", mode=\"ff_only\"})",
            .rebase => "text(git.rebase{onto=\"main\"})",
            .@"switch" => "text(git.switch{branch=\"feature\", create=true})",
            .branch => "text(git.branch{action=\"create\", name=\"feature\"})",
            .tag => "text(git.tag{action=\"create\", name=\"v1.0.0\"})",
            .stash => "text(git.stash{action=\"push\", message=\"wip\"})",
            .restore => "text(git.restore{paths={\"src/main.zig\"}})",
            .reset => "text(git.reset{mode=\"mixed\", ref=\"HEAD~1\"})",
            .fetch => "text(git.fetch{remote=\"origin\", prune=true})",
            .pull => "text(git.pull{remote=\"origin\", ff_only=true})",
            .push => "text(git.push{remote=\"origin\"})",
            .rm => "text(git.rm{paths={\"old.txt\"}})",
            .mv => "text(git.mv{source=\"old.txt\", destination=\"new.txt\"})",
        };
    }
};

/// A key of a verb's argument table. The field check and the signature of a verb take the name
/// of a key from its tag, so the two cannot name different fields.
const FieldKey = enum {
    dir,
    paths,
    untracked,
    ignored,
    flags,
    base,
    rev,
    range,
    staged,
    names,
    stat,
    hunks,
    context,
    ignore_space,
    limit,
    files,
    grep,
    author,
    since,
    until,
    no_merges,
    first_parent,
    all,
    pickaxe,
    spec,
    path,
    from,
    to,
    ref,
    short,
    verify,
    abbrev_ref,
    top_level,
    remotes,
    pattern,
    update,
    intent_to_add,
    message,
    amend,
    allow_empty,
    no_edit,
    no_verify,
    revs,
    mode,
    no_commit,
    onto,
    autostash,
    branch,
    create,
    start_point,
    detach,
    force,
    action,
    name,
    new_name,
    target,
    index,
    include_untracked,
    keep_index,
    worktree,
    source,
    remote,
    refspec,
    prune,
    tags,
    rebase,
    ff_only,
    set_upstream,
    cached,
    recursive,
    destination,
};

/// A word that Lua 5.4 reserves: a table constructor cannot write it as `name=`.
const LuaReserved = enum {
    @"and",
    @"break",
    do,
    @"else",
    elseif,
    end,
    false,
    @"for",
    function,
    goto,
    @"if",
    in,
    local,
    nil,
    not,
    @"or",
    repeat,
    @"return",
    then,
    true,
    until,
    @"while",
};

/// One field of a verb's argument table, and how the signature shows it.
const FieldSpec = struct {
    key: FieldKey,
    /// The call must give the field: the signature shows no `?`.
    required: bool = false,
    hint: Hint = .none,
    /// The call gives this field or the next one: the signature joins the two with `|`.
    or_next: bool = false,
    /// The alias that the signature shows for a key that Lua cannot write as `key=`.
    shown_as: ?Alias = null,

    const Hint = union(enum) {
        none,
        /// The closed set of the values: `="a"|"b"`.
        one_of: []const []const u8,
        /// The default or the form of the value: `="HEAD"`.
        text: []const u8,
        /// A list that takes one item: `={one}`.
        one_item,
    };

    fn opt(key: FieldKey) FieldSpec {
        return .{ .key = key };
    }

    fn req(key: FieldKey) FieldSpec {
        return .{ .key = key, .required = true };
    }

    fn one(key: FieldKey) FieldSpec {
        return .{ .key = key, .required = true, .hint = .one_item };
    }

    fn like(key: FieldKey, text: []const u8) FieldSpec {
        return .{ .key = key, .hint = .{ .text = text } };
    }

    /// The values are the tags of `Set`; `first` leads the list.
    fn choice(key: FieldKey, comptime Set: type, comptime first: Set) FieldSpec {
        return .{ .key = key, .hint = .{ .one_of = comptime value_names(Set, first) } };
    }

    fn shown(key: FieldKey, alias: Alias) FieldSpec {
        return .{ .key = key, .shown_as = alias };
    }

    fn alt(spec: FieldSpec) FieldSpec {
        var joined = spec;
        joined.or_next = true;
        return joined;
    }
};

/// The argument table of each verb, in the order of its signature. Only comptime code reads it:
/// `Verb.allowed_fields` and `Verb.signature_line` keep what it renders.
fn field_table(v: Verb) []const FieldSpec {
    return switch (v) {
        .status => &.{
            .opt(.dir),     .opt(.paths), .choice(.untracked, UntrackedMode, .normal),
            .opt(.ignored), .opt(.flags),
        },
        .diff => &.{
            .opt(.dir),    .opt(.base),    .opt(.rev),          .opt(.range),
            .opt(.staged), .opt(.paths),   .opt(.names),        .opt(.stat),
            .opt(.hunks),  .opt(.context), .opt(.ignore_space), .opt(.flags),
        },
        .log => &.{
            .opt(.dir),       .opt(.base),         .opt(.rev),              .opt(.range),
            .opt(.paths),     .opt(.limit),        .opt(.files),            .opt(.grep),
            .opt(.author),    .opt(.since),        .shown(.until, .before), .opt(.stat),
            .opt(.no_merges), .opt(.first_parent), .opt(.all),              .opt(.pickaxe),
            .opt(.flags),
        },
        .show => &.{
            .opt(.dir),   .alt(.like(.spec, "REV:PATH")), .opt(.rev),  .opt(.path),
            .opt(.paths), .opt(.from),                    .opt(.stat), .opt(.hunks),
            .opt(.names), .opt(.flags),
        },
        .blame => &.{
            .opt(.dir), .alt(.req(.path)), .one(.paths),        .opt(.from),
            .opt(.to),  .opt(.rev),        .opt(.ignore_space), .opt(.flags),
        },
        .rev_parse => &.{
            .opt(.dir),        .like(.ref, "HEAD"), .opt(.short), .opt(.verify),
            .opt(.abbrev_ref), .opt(.top_level),    .opt(.flags),
        },
        .branches => &.{ .opt(.dir), .opt(.all), .opt(.remotes), .opt(.limit), .opt(.flags) },
        .tags => &.{ .opt(.dir), .opt(.pattern), .opt(.limit) },
        .stashes => &.{ .opt(.dir), .opt(.limit) },
        .add => &.{
            .opt(.dir),    .opt(.paths),         .opt(.all),
            .opt(.update), .opt(.intent_to_add), .opt(.flags),
        },
        .commit => &.{
            .opt(.dir),       .opt(.message),     .opt(.all),
            .opt(.amend),     .opt(.allow_empty), .opt(.no_edit),
            .opt(.no_verify), .opt(.paths),       .opt(.flags),
        },
        .cherry_pick => &.{
            .opt(.dir),                            .alt(.opt(.rev)), .opt(.revs),
            .choice(.mode, CherryPickMode, .pick), .opt(.no_commit), .opt(.flags),
        },
        .merge => &.{
            .opt(.dir),     .opt(.ref),   .choice(.mode, MergeMode, .default),
            .opt(.message), .opt(.flags),
        },
        .rebase => &.{
            .opt(.dir),       .opt(.onto),  .choice(.mode, RebaseMode, .start),
            .opt(.autostash), .opt(.flags),
        },
        .@"switch" => &.{
            .opt(.dir),    .opt(.branch), .opt(.create), .opt(.start_point),
            .opt(.detach), .opt(.force),  .opt(.flags),
        },
        .branch => &.{
            .opt(.dir),      .choice(.action, BranchAction, .list), .opt(.name),
            .opt(.new_name), .opt(.start_point),                    .opt(.force),
            .opt(.all),      .opt(.remotes),                        .opt(.limit),
            .opt(.flags),
        },
        .tag => &.{
            .opt(.dir),    .choice(.action, TagAction, .list), .opt(.name),
            .opt(.target), .opt(.message),                     .opt(.pattern),
            .opt(.limit),  .opt(.force),                       .opt(.flags),
        },
        .stash => &.{
            .opt(.dir),        .choice(.action, StashAction, .list), .opt(.message),
            .opt(.index),      .opt(.paths),                         .opt(.include_untracked),
            .opt(.keep_index), .opt(.staged),                        .opt(.limit),
            .opt(.flags),
        },
        .restore => &.{
            .opt(.dir),      .req(.paths),  .opt(.staged),
            .opt(.worktree), .opt(.source), .opt(.flags),
        },
        .reset => &.{
            .opt(.dir),   .choice(.mode, ResetMode, .mixed), .opt(.ref),
            .opt(.paths), .opt(.flags),
        },
        .fetch => &.{
            .opt(.dir),  .opt(.remote), .opt(.refspec), .opt(.prune),
            .opt(.tags), .opt(.all),    .opt(.flags),
        },
        .pull => &.{
            .opt(.dir),    .opt(.remote),  .opt(.branch),
            .opt(.rebase), .opt(.ff_only), .opt(.flags),
        },
        .push => &.{
            .opt(.dir),                        .opt(.remote),       .opt(.refspec),
            .choice(.mode, PushMode, .normal), .opt(.set_upstream), .opt(.flags),
        },
        .rm => &.{
            .opt(.dir),       .req(.paths), .opt(.cached),
            .opt(.recursive), .opt(.force), .opt(.flags),
        },
        .mv => &.{
            .opt(.dir), .req(.source), .req(.destination), .opt(.force), .opt(.flags),
        },
    };
}

/// The tag names of `Set`, `first` before the others.
fn value_names(comptime Set: type, comptime first: Set) []const []const u8 {
    const values = std.enums.values(Set);
    var names: [values.len][]const u8 = undefined;
    names[0] = @tagName(first);
    var count: usize = 1;
    for (values) |value| {
        if (value == first) continue;
        names[count] = @tagName(value);
        count += 1;
    }
    const done = names;
    return &done;
}

fn key_names(comptime v: Verb) []const []const u8 {
    const table = field_table(v);
    var names: [table.len][]const u8 = undefined;
    for (table, &names) |spec, *name| name.* = @tagName(spec.key);
    const done = names;
    return &done;
}

/// True when the verb reads the alias as the value of the field `key`.
fn alias_reads(comptime alias: Alias, comptime v: Verb, comptime key: FieldKey) bool {
    const read_as = alias.target(v) orelse return false;
    return switch (read_as) {
        // The two enums name a field with the same tag; a tag that only one has does not compile.
        .value => |field| @field(FieldKey, @tagName(field)) == key,
        .mode => false,
    };
}

fn hint_text(comptime hint: FieldSpec.Hint) []const u8 {
    return switch (hint) {
        .none => "",
        .one_of => |names| {
            var text: []const u8 = "=";
            for (names, 0..) |name, index| {
                text = text ++ (if (index == 0) "" else "|") ++ "\"" ++ name ++ "\"";
            }
            return text;
        },
        .text => |value| "=\"" ++ value ++ "\"",
        .one_item => "={one}",
    };
}

/// The request half of a signature line: `git.tags{dir?, pattern?, limit?}`. A shown name that
/// is a Lua reserved word does not compile: a call cannot write it as `name=`.
fn request_text(comptime v: Verb) []const u8 {
    @setEvalBranchQuota(20_000);
    const table = field_table(v);
    var text: []const u8 = "git." ++ @tagName(v) ++ "{";
    for (table, 0..) |spec, index| {
        const shown = if (spec.shown_as) |alias| @tagName(alias) else @tagName(spec.key);
        const where = "git." ++ @tagName(v) ++ " field `" ++ shown ++ "`: ";
        if (@hasField(LuaReserved, shown)) @compileError(where ++
            "a Lua reserved word cannot be a `name=` key; show an alias with FieldSpec.shown");
        if (spec.shown_as) |alias| {
            if (!alias_reads(alias, v, spec.key)) @compileError(where ++
                "the verb does not read this alias as " ++ @tagName(spec.key));
        }
        const last = index + 1 == table.len;
        if (last and spec.or_next) @compileError(where ++ "no field follows the `|`");
        text = text ++ shown ++ (if (spec.required) "" else "?") ++ hint_text(spec.hint) ++
            (if (last) "" else if (spec.or_next) "|" else ", ");
    }
    return text ++ "}";
}

/// A key that is not a field of the verb, and that the verb reads as one of its fields when
/// the call does not give that field. One vocabulary for the verbs: a count is `limit` or `n`,
/// a commit is `rev` or `ref`.
pub const Alias = enum {
    n,
    max_count,
    rev,
    ref,
    abort,
    cwd,
    path,
    file,
    ff_only,
    skip,
    branch,
    patch,
    full,
    cached,
    name_only,
    m,
    search,
    after,
    before,
    soft,
    mixed,
    hard,
    force_with_lease,
    delete,
    tags,
    no_ff,
    squash,
    @"continue",
    u,
    w,
    S,
    pub const Field = enum {
        limit,
        rev,
        ref,
        mode,
        dir,
        paths,
        path,
        onto,
        source,
        hunks,
        staged,
        names,
        message,
        grep,
        since,
        until,
        set_upstream,
        update,
        include_untracked,
        ignore_space,
        pickaxe,
    };
    pub const Target = union(enum) {
        /// The field takes the value of the alias: `n=5` is `limit=5`.
        value: Field,
        /// The alias is a flag, and `mode` takes its name: `abort=true` is `mode="abort"`.
        mode,

        pub fn field(read_as: Target) Field {
            return switch (read_as) {
                .value => |named| named,
                .mode => .mode,
            };
        }
    };

    /// What the verb reads for the alias; null when the verb does not take it.
    pub fn target(alias: Alias, verb: Verb) ?Target {
        return switch (alias) {
            .n => switch (verb) {
                .log, .branches, .tags, .stashes, .branch, .tag, .stash => .{ .value = .limit },
                else => null,
            },
            .max_count => switch (verb) {
                .log => .{ .value = .limit },
                else => null,
            },
            .cwd => .{ .value = .dir },
            .path => switch (verb) {
                .status,
                .diff,
                .log,
                .add,
                .commit,
                .stash,
                .restore,
                .reset,
                .rm,
                => .{ .value = .paths },
                else => null,
            },
            .file => switch (verb) {
                .status,
                .diff,
                .log,
                .add,
                .commit,
                .stash,
                .restore,
                .reset,
                .rm,
                => .{ .value = .paths },
                .show, .blame => .{ .value = .path },
                else => null,
            },
            .rev => switch (verb) {
                .rev_parse, .merge, .reset => .{ .value = .ref },
                .rebase => .{ .value = .onto },
                .restore => .{ .value = .source },
                else => null,
            },
            .ref => switch (verb) {
                .diff, .log, .show, .blame, .cherry_pick => .{ .value = .rev },
                .rebase => .{ .value = .onto },
                .restore => .{ .value = .source },
                else => null,
            },
            .abort => switch (verb) {
                .cherry_pick, .merge, .rebase => .mode,
                else => null,
            },
            .ff_only => switch (verb) {
                .merge => .mode,
                else => null,
            },
            .skip => switch (verb) {
                .cherry_pick, .rebase => .mode,
                else => null,
            },
            .branch => switch (verb) {
                .merge => .{ .value = .ref },
                else => null,
            },
            .patch, .full => switch (verb) {
                .diff, .show => .{ .value = .hunks },
                else => null,
            },
            .cached => switch (verb) {
                .diff, .restore => .{ .value = .staged },
                else => null,
            },
            .name_only => switch (verb) {
                .diff, .show => .{ .value = .names },
                else => null,
            },
            .m => switch (verb) {
                .commit, .merge, .tag, .stash => .{ .value = .message },
                else => null,
            },
            .search => switch (verb) {
                .log => .{ .value = .grep },
                else => null,
            },
            .after => switch (verb) {
                .log => .{ .value = .since },
                else => null,
            },
            .before => switch (verb) {
                .log => .{ .value = .until },
                else => null,
            },
            .soft, .mixed, .hard => switch (verb) {
                .reset => .mode,
                else => null,
            },
            .force_with_lease, .delete, .tags => switch (verb) {
                .push => .mode,
                else => null,
            },
            .no_ff, .squash => switch (verb) {
                .merge => .mode,
                else => null,
            },
            .@"continue" => switch (verb) {
                .merge, .rebase, .cherry_pick => .mode,
                else => null,
            },
            .u => switch (verb) {
                .push => .{ .value = .set_upstream },
                .add => .{ .value = .update },
                .stash => .{ .value = .include_untracked },
                else => null,
            },
            .w => switch (verb) {
                .diff, .blame => .{ .value = .ignore_space },
                else => null,
            },
            .S => switch (verb) {
                .log => .{ .value = .pickaxe },
                else => null,
            },
        };
    }
};

pub const UntrackedMode = enum { normal, all, no };
pub const ResetMode = enum { soft, mixed, hard, merge, keep };
pub const MergeMode = enum { default, ff_only, no_ff, squash, abort, @"continue" };
pub const CherryPickMode = enum { pick, abort, @"continue", skip };
pub const RebaseMode = enum { start, abort, @"continue", skip };
pub const StashAction = enum { list, push, pop, apply, drop, show };
pub const BranchAction = enum { list, create, delete, rename };
pub const TagAction = enum { list, create, delete };
pub const PushMode = enum { normal, force_with_lease, tags, delete };

/// Fields extracted from a `git_op` policy payload for PolicyGate classification.
pub const PolicyFields = struct {
    verb: Verb,
    mode: []const u8 = "",
    action: []const u8 = "",
    name: []const u8 = "",
    paths: []const []const u8 = &.{},
    source: []const u8 = "",
    destination: []const u8 = "",
    staged: bool = false,
    worktree: bool = false,
    refspec: []const u8 = "",
    no_verify: bool = false,
    flags: []const []const u8 = &.{},
};

/// Policy actions and optional hard lock for one `git_op` call.
/// Matches `policy/bash.zig`'s `git_action` and `git_lock` semantics 1-to-1.
pub const PolicySpec = struct {
    /// Action with `.kind = .exec` (e.g. `"git commit"`, `"git push --force-with-lease"`).
    exec_target: []const u8,
    /// Action with `.kind = .git` (e.g. `"push.force"`, `"reset.hard"`, `"branch.delete"`).
    /// Null for pure read-only operations.
    git_target: ?[]const u8 = null,
    /// Hard-lock reason matching `policy/bash.zig` / `policy/check.zig`, or null.
    hard_lock: ?[]const u8 = null,
    /// True if this specific invocation mutates repository or remote state.
    mutating: bool = false,
};

/// True if `path` touches `.git` directly (e.g. `.git`, `.git/config`, `foo/.git/HEAD`).
pub fn is_dot_git_path(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.ascii.eqlIgnoreCase(seg, ".git")) return true;
    }
    return false;
}

fn any_dot_git_path(fields: PolicyFields) bool {
    for (fields.paths) |p| if (is_dot_git_path(p)) return true;
    if (fields.source.len > 0 and is_dot_git_path(fields.source)) return true;
    if (fields.destination.len > 0 and is_dot_git_path(fields.destination)) return true;
    return false;
}

fn restores_whole_worktree(paths: []const []const u8) bool {
    for (paths) |p| {
        const cleaned = std.mem.trim(u8, p, " \t");
        if (std.mem.eql(u8, cleaned, ".") or std.mem.eql(u8, cleaned, "./")) return true;
    }
    return false;
}

/// Classifies a `git_op` call into the exact PolicyGate actions and hard locks equivalent to
/// running the corresponding `git` CLI command in bash.
pub fn classify_policy(raw_fields: PolicyFields) PolicySpec {
    var fields = raw_fields;
    for (fields.flags) |raw_flag| {
        const resolved = resolve_flag_for_verb(fields.verb, raw_flag) orelse continue;
        switch (resolved) {
            .bool_field => |bf| switch (bf) {
                .staged => fields.staged = true,
                .worktree => fields.worktree = true,
                .no_verify => fields.no_verify = true,
                else => {},
            },
            .mode => |m| {
                const escalate = switch (fields.verb) {
                    .reset => std.meta.stringToEnum(ResetMode, m) == .hard,
                    .push => switch (std.meta.stringToEnum(PushMode, m) orelse .normal) {
                        .force_with_lease, .delete => true,
                        .normal, .tags => false,
                    },
                    else => false,
                };
                if (fields.mode.len == 0 or escalate) fields.mode = m;
            },
            .action => |a| {
                const escalate = fields.verb == .branch and
                    std.meta.stringToEnum(BranchAction, a.action) == .delete;
                if (fields.action.len == 0 or escalate) fields.action = a.action;
            },
            .refused_hint => {
                if (fields.verb == .push) fields.mode = "force_with_lease";
            },
            .untracked, .needs_value => {},
        }
    }
    switch (fields.verb) {
        .status => return .{ .exec_target = "git status" },
        .diff => return .{ .exec_target = "git diff" },
        .log => return .{ .exec_target = "git log" },
        .show => return .{ .exec_target = "git show" },
        .blame => return .{ .exec_target = "git blame" },
        .rev_parse => return .{ .exec_target = "git rev-parse" },
        .branches => return .{ .exec_target = "git for-each-ref" },
        .tags => return .{ .exec_target = "git tag.list" },
        .stashes => return .{ .exec_target = "git stash.list" },

        .branch => {
            const act: ?BranchAction = if (fields.action.len == 0)
                (if (fields.name.len > 0) .create else .list)
            else
                std.meta.stringToEnum(BranchAction, fields.action);
            return switch (act orelse .create) {
                .list => .{ .exec_target = "git for-each-ref" },
                .delete => .{
                    .exec_target = "git branch -d",
                    .git_target = "branch.delete",
                    .mutating = true,
                },
                .create, .rename => .{
                    .exec_target = "git branch",
                    .git_target = "branch",
                    .mutating = true,
                },
            };
        },
        .tag => {
            const act: ?TagAction = if (fields.action.len == 0)
                (if (fields.name.len > 0) .create else .list)
            else
                std.meta.stringToEnum(TagAction, fields.action);
            return switch (act orelse .create) {
                .list => .{ .exec_target = "git tag.list" },
                .create, .delete => .{
                    .exec_target = "git tag",
                    .git_target = "tag",
                    .mutating = true,
                },
            };
        },
        .stash => {
            const act: ?StashAction = if (fields.action.len == 0)
                .list
            else
                std.meta.stringToEnum(StashAction, fields.action);
            return switch (act orelse .push) {
                .list => .{ .exec_target = "git stash.list" },
                .show => .{ .exec_target = "git stash.show" },
                .drop => .{
                    .exec_target = "git stash drop",
                    .git_target = "stash.drop",
                    .mutating = true,
                },
                .push => .{
                    .exec_target = "git stash push",
                    .git_target = "stash.push",
                    .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
                    .mutating = true,
                },
                .pop => .{
                    .exec_target = "git stash pop",
                    .git_target = "stash.pop",
                    .mutating = true,
                },
                .apply => .{
                    .exec_target = "git stash apply",
                    .git_target = "stash.apply",
                    .mutating = true,
                },
            };
        },
        .push => {
            const mode = std.meta.stringToEnum(PushMode, fields.mode) orelse .normal;
            const force_ref = fields.refspec.len > 0 and fields.refspec[0] == '+';
            const del_ref = fields.refspec.len > 0 and fields.refspec[0] == ':';
            if (mode == .force_with_lease or force_ref) {
                return .{
                    .exec_target = "git push --force-with-lease",
                    .git_target = "push.force",
                    .hard_lock = "git push --force / --delete / +refspec",
                    .mutating = true,
                };
            }
            if (mode == .delete or del_ref) {
                return .{
                    .exec_target = "git push --delete",
                    .git_target = "push.delete",
                    .hard_lock = "git push --force / --delete / +refspec",
                    .mutating = true,
                };
            }
            return .{ .exec_target = "git push", .git_target = "push", .mutating = true };
        },
        .reset => {
            const mode = std.meta.stringToEnum(ResetMode, fields.mode) orelse .mixed;
            if (mode == .hard) {
                return .{
                    .exec_target = "git reset --hard",
                    .git_target = "reset.hard",
                    .hard_lock = "git reset --hard",
                    .mutating = true,
                };
            }
            return .{
                .exec_target = "git reset",
                .git_target = "reset",
                .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
                .mutating = true,
            };
        },
        .restore => {
            const touches_worktree = fields.worktree or !fields.staged;
            const lock: ?[]const u8 = if (any_dot_git_path(fields))
                "writes to .git/"
            else if (touches_worktree and restores_whole_worktree(fields.paths))
                "git restore . (discards every change)"
            else
                null;
            return .{
                .exec_target = "git restore",
                .git_target = "restore",
                .hard_lock = lock,
                .mutating = true,
            };
        },
        .add => return .{
            .exec_target = "git add",
            .git_target = "add",
            .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
            .mutating = true,
        },
        .commit => {
            if (fields.no_verify) {
                return .{
                    .exec_target = "git commit --no-verify",
                    .git_target = "commit.no_verify",
                    .hard_lock = "git commit --no-verify (skips git hooks)",
                    .mutating = true,
                };
            }
            return .{
                .exec_target = "git commit",
                .git_target = "commit",
                .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
                .mutating = true,
            };
        },
        .cherry_pick => return .{
            .exec_target = "git cherry-pick",
            .git_target = "cherry-pick",
            .mutating = true,
        },
        .merge => return .{
            .exec_target = "git merge",
            .git_target = "merge",
            .mutating = true,
        },
        .rebase => return .{
            .exec_target = "git rebase",
            .git_target = "rebase",
            .mutating = true,
        },
        .@"switch" => return .{
            .exec_target = "git switch",
            .git_target = "switch",
            .mutating = true,
        },
        .fetch => return .{
            .exec_target = "git fetch",
            .git_target = "fetch",
            .mutating = true,
        },
        .pull => return .{
            .exec_target = "git pull",
            .git_target = "pull",
            .mutating = true,
        },
        .rm => return .{
            .exec_target = "git rm",
            .git_target = "rm",
            .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
            .mutating = true,
        },
        .mv => return .{
            .exec_target = "git mv",
            .git_target = "mv",
            .hard_lock = if (any_dot_git_path(fields)) "writes to .git/" else null,
            .mutating = true,
        },
    }
}

/// Validates a closed enum field value, returning an actionable Error + Next step on mismatch.
pub fn parse_enum(
    comptime E: type,
    arena: Allocator,
    verb: Verb,
    field: []const u8,
    raw: []const u8,
) Allocator.Error!union(enum) { ok: E, err: []const u8 } {
    if (std.meta.stringToEnum(E, raw)) |v| return .{ .ok = v };
    const names = @typeInfo(E).@"enum".field_names;
    var valid: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| {
        if (i > 0) try valid.appendSlice(arena, ", ");
        try valid.appendSlice(arena, n);
    }
    const first = if (names.len > 0) names[0] else "";
    return .{ .err = try std.fmt.allocPrint(
        arena,
        "Error: git.{s}: unknown {s} \"{s}\" (valid: {s}).\nNext step: git.{s}{{{s}=\"{s}\"}}",
        .{ verb.name(), field, raw, valid.items, verb.name(), field, first },
    ) };
}

fn has_control_byte(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x20 or b == 0x7f) return true;
    }
    return false;
}

fn has_whitespace(s: []const u8) bool {
    for (s) |b| {
        if (b == ' ' or b == '\t' or b == '\r' or b == '\n') return true;
    }
    return false;
}

pub fn validate_ref(
    arena: Allocator,
    verb: Verb,
    field: []const u8,
    ref: []const u8,
) Allocator.Error!?[]const u8 {
    if (ref.len == 0) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: {s} cannot be empty.\nNext step: {s}",
            .{ verb.name(), field, verb.example_call() },
        );
    }
    if (ref[0] == '-') {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: invalid {s} \"{s}\" (cannot start " ++
                "with '-').\nNext step: pass a ref or branch name " ++
                "without a leading '-'.",
            .{ verb.name(), field, ref },
        );
    }
    if (has_control_byte(ref)) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: invalid {s} (contains control " ++
                "characters).\nNext step: pass a clean git ref.",
            .{ verb.name(), field },
        );
    }
    return null;
}

pub fn validate_name(
    arena: Allocator,
    verb: Verb,
    field: []const u8,
    s: []const u8,
) Allocator.Error!?[]const u8 {
    if (try validate_ref(arena, verb, field, s)) |why| return why;
    if (has_whitespace(s)) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: invalid {s} \"{s}\" (cannot contain " ++
                "whitespace).\nNext step: pass a clean name without " ++
                "spaces.",
            .{ verb.name(), field, s },
        );
    }
    return null;
}

pub fn validate_refspec(
    arena: Allocator,
    verb: Verb,
    refspec: []const u8,
) Allocator.Error!?[]const u8 {
    if (try validate_name(arena, verb, "refspec", refspec)) |why| return why;
    if (verb == .push) {
        if (refspec[0] == '+') {
            return try std.fmt.allocPrint(
                arena,
                "Error: git.push: refspec \"{s}\" cannot start " ++
                    "with '+'.\nNext step: use mode=\"force_with_lease\" " ++
                    "instead of a '+' refspec.",
                .{refspec},
            );
        }
        if (refspec[0] == ':') {
            return try std.fmt.allocPrint(
                arena,
                "Error: git.push: refspec \"{s}\" cannot start " ++
                    "with ':'.\nNext step: use mode=\"delete\" with " ++
                    "refspec=\"{s}\" instead.",
                .{ refspec, refspec[1..] },
            );
        }
    }
    return null;
}

pub fn validate_path(
    arena: Allocator,
    verb: Verb,
    path: []const u8,
    check_dot_git: bool,
) Allocator.Error!?[]const u8 {
    if (path.len == 0) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: path cannot be empty.\nNext step: {s}",
            .{ verb.name(), verb.example_call() },
        );
    }
    if (has_control_byte(path)) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: invalid path (contains control " ++
                "characters).\nNext step: pass clean repository " ++
                "paths.",
            .{verb.name()},
        );
    }
    if (check_dot_git and is_dot_git_path(path)) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: direct access to .git/ path \"{s}\" " ++
                "is blocked.\nNext step: operate on tracked repository " ++
                "files instead.",
            .{ verb.name(), path },
        );
    }
    return null;
}

/// Closed set of boolean fields on `Input` that a CLI flag can enable.
pub const BoolField = enum {
    all,
    update,
    intent_to_add,
    staged,
    worktree,
    stat,
    names_only,
    hunks,
    files,
    short,
    verify,
    abbrev_ref,
    top_level,
    remotes,
    amend,
    allow_empty,
    no_edit,
    no_verify,
    no_commit,
    autostash,
    create,
    detach,
    force,
    include_untracked,
    keep_index,
    prune,
    tags_flag,
    rebase_flag,
    ff_only,
    set_upstream,
    cached,
    recursive,
    ignored,
    ignore_space,
    no_merges,
    first_parent,
    name_status,
    no_patch,

    pub fn field_name(f: BoolField) []const u8 {
        return switch (f) {
            .names_only => "names",
            .tags_flag => "tags",
            .rebase_flag => "rebase",
            else => @tagName(f),
        };
    }

    pub fn set(f: BoolField, in: *Input) void {
        switch (f) {
            .all => in.all = true,
            .update => in.update = true,
            .intent_to_add => in.intent_to_add = true,
            .staged => in.staged = true,
            .worktree => in.worktree = true,
            .stat => in.stat = true,
            .names_only => in.names_only = true,
            .hunks => in.hunks = true,
            .files => in.files = true,
            .short => in.short = true,
            .verify => in.verify = true,
            .abbrev_ref => in.abbrev_ref = true,
            .top_level => in.top_level = true,
            .remotes => in.remotes = true,
            .amend => in.amend = true,
            .allow_empty => in.allow_empty = true,
            .no_edit => in.no_edit = true,
            .no_verify => in.no_verify = true,
            .no_commit => in.no_commit = true,
            .autostash => in.autostash = true,
            .create => in.create = true,
            .detach => in.detach = true,
            .force => in.force = true,
            .include_untracked => in.include_untracked = true,
            .keep_index => in.keep_index = true,
            .prune => in.prune = true,
            .tags_flag => in.tags_flag = true,
            .rebase_flag => in.rebase_flag = true,
            .ff_only => in.ff_only = true,
            .set_upstream => in.set_upstream = true,
            .cached => in.cached = true,
            .recursive => in.recursive = true,
            .ignored => in.ignored = true,
            .ignore_space => in.ignore_space = true,
            .no_merges => in.no_merges = true,
            .first_parent => in.first_parent = true,
            .name_status => in.name_status = true,
            .no_patch => in.no_patch = true,
        }
    }
};

pub const ActionFlag = struct {
    action: []const u8,
    force: bool = false,
};

/// Closed typed resolution for a CLI flag passed in `flags={...}` or mistakenly in `paths={...}`.
/// A flag of these tables maps to typed `Input` fields; only a display flag of a read-only verb
/// (`is_display_flag`) goes to git argv as given.
pub const ResolvedFlag = union(enum) {
    bool_field: BoolField,
    mode: []const u8,
    action: ActionFlag,
    untracked: []const u8,
    needs_value: []const u8,
    refused_hint: []const u8,
};

const FlagEntry = struct { []const u8, ResolvedFlag };

fn flag_map(comptime entries: []const FlagEntry) std.StaticStringMap(ResolvedFlag) {
    return std.StaticStringMap(ResolvedFlag).initComptime(entries);
}

const STATUS_FLAGS = flag_map(&.{
    .{ "-uall", .{ .untracked = "all" } },
    .{ "--untracked-files=all", .{ .untracked = "all" } },
    .{ "-uno", .{ .untracked = "no" } },
    .{ "--untracked-files=no", .{ .untracked = "no" } },
    .{ "-unormal", .{ .untracked = "normal" } },
    .{ "--untracked-files=normal", .{ .untracked = "normal" } },
    .{ "--ignored", .{ .bool_field = .ignored } },
});

const DIFF_FLAGS = flag_map(&.{
    .{ "--staged", .{ .bool_field = .staged } },
    .{ "--cached", .{ .bool_field = .staged } },
    .{ "--stat", .{ .bool_field = .stat } },
    .{ "--name-only", .{ .bool_field = .names_only } },
    .{ "--name-status", .{ .bool_field = .name_status } },
    .{ "-p", .{ .bool_field = .hunks } },
    .{ "--patch", .{ .bool_field = .hunks } },
    .{ "-w", .{ .bool_field = .ignore_space } },
    .{ "--ignore-all-space", .{ .bool_field = .ignore_space } },
});

const LOG_FLAGS = flag_map(&.{
    .{ "--stat", .{ .bool_field = .stat } },
    .{ "--name-only", .{ .bool_field = .files } },
    .{ "--name-status", .{ .bool_field = .name_status } },
    .{ "--no-merges", .{ .bool_field = .no_merges } },
    .{ "--first-parent", .{ .bool_field = .first_parent } },
    .{ "--all", .{ .bool_field = .all } },
    .{ "-n", .{ .needs_value = "limit" } },
    .{ "--max-count", .{ .needs_value = "limit" } },
    .{ "--grep", .{ .needs_value = "grep" } },
    .{ "--author", .{ .needs_value = "author" } },
    .{ "--since", .{ .needs_value = "since" } },
    .{ "--after", .{ .needs_value = "since" } },
    .{ "--until", .{ .needs_value = "until" } },
    .{ "--before", .{ .needs_value = "until" } },
    .{ "-S", .{ .needs_value = "pickaxe" } },
});

const SHOW_FLAGS = flag_map(&.{
    .{ "--stat", .{ .bool_field = .stat } },
    .{ "--name-only", .{ .bool_field = .names_only } },
    .{ "--name-status", .{ .bool_field = .name_status } },
    .{ "-s", .{ .bool_field = .no_patch } },
    .{ "--no-patch", .{ .bool_field = .no_patch } },
    .{ "-p", .{ .bool_field = .hunks } },
    .{ "--patch", .{ .bool_field = .hunks } },
});

const BLAME_FLAGS = flag_map(&.{
    .{ "-w", .{ .bool_field = .ignore_space } },
    .{ "--ignore-all-space", .{ .bool_field = .ignore_space } },
    .{ "-L", .{ .needs_value = "from/to" } },
});

const REV_PARSE_FLAGS = flag_map(&.{
    .{ "--short", .{ .bool_field = .short } },
    .{ "--verify", .{ .bool_field = .verify } },
    .{ "--abbrev-ref", .{ .bool_field = .abbrev_ref } },
    .{ "--show-toplevel", .{ .bool_field = .top_level } },
});

const BRANCHES_FLAGS = flag_map(&.{
    .{ "-a", .{ .bool_field = .all } },
    .{ "--all", .{ .bool_field = .all } },
    .{ "-r", .{ .bool_field = .remotes } },
    .{ "--remotes", .{ .bool_field = .remotes } },
});

const ADD_FLAGS = flag_map(&.{
    .{ "-A", .{ .bool_field = .all } },
    .{ "--all", .{ .bool_field = .all } },
    .{ "-u", .{ .bool_field = .update } },
    .{ "--update", .{ .bool_field = .update } },
    .{ "-N", .{ .bool_field = .intent_to_add } },
    .{ "--intent-to-add", .{ .bool_field = .intent_to_add } },
});

const COMMIT_FLAGS = flag_map(&.{
    .{ "-a", .{ .bool_field = .all } },
    .{ "--all", .{ .bool_field = .all } },
    .{ "--amend", .{ .bool_field = .amend } },
    .{ "--allow-empty", .{ .bool_field = .allow_empty } },
    .{ "--no-edit", .{ .bool_field = .no_edit } },
    .{ "--no-verify", .{ .bool_field = .no_verify } },
    .{ "-m", .{ .needs_value = "message" } },
    .{ "--message", .{ .needs_value = "message" } },
});

const CHERRY_PICK_FLAGS = flag_map(&.{
    .{ "--abort", .{ .mode = "abort" } },
    .{ "--continue", .{ .mode = "continue" } },
    .{ "--skip", .{ .mode = "skip" } },
    .{ "-n", .{ .bool_field = .no_commit } },
    .{ "--no-commit", .{ .bool_field = .no_commit } },
});

const MERGE_FLAGS = flag_map(&.{
    .{ "--ff-only", .{ .mode = "ff_only" } },
    .{ "--no-ff", .{ .mode = "no_ff" } },
    .{ "--squash", .{ .mode = "squash" } },
    .{ "--abort", .{ .mode = "abort" } },
    .{ "--continue", .{ .mode = "continue" } },
    .{ "-m", .{ .needs_value = "message" } },
    .{ "--message", .{ .needs_value = "message" } },
});

const REBASE_FLAGS = flag_map(&.{
    .{ "--abort", .{ .mode = "abort" } },
    .{ "--continue", .{ .mode = "continue" } },
    .{ "--skip", .{ .mode = "skip" } },
    .{ "--autostash", .{ .bool_field = .autostash } },
});

const SWITCH_FLAGS = flag_map(&.{
    .{ "-c", .{ .bool_field = .create } },
    .{ "--create", .{ .bool_field = .create } },
    .{ "-d", .{ .bool_field = .detach } },
    .{ "--detach", .{ .bool_field = .detach } },
    .{ "-f", .{ .bool_field = .force } },
    .{ "--force", .{ .bool_field = .force } },
});

const BRANCH_FLAGS = flag_map(&.{
    .{ "-a", .{ .bool_field = .all } },
    .{ "--all", .{ .bool_field = .all } },
    .{ "-r", .{ .bool_field = .remotes } },
    .{ "--remotes", .{ .bool_field = .remotes } },
    .{ "-f", .{ .bool_field = .force } },
    .{ "--force", .{ .bool_field = .force } },
    .{ "-d", .{ .action = .{ .action = "delete" } } },
    .{ "--delete", .{ .action = .{ .action = "delete" } } },
    .{ "-D", .{ .action = .{ .action = "delete", .force = true } } },
    .{ "-m", .{ .action = .{ .action = "rename" } } },
    .{ "--move", .{ .action = .{ .action = "rename" } } },
    .{ "-M", .{ .action = .{ .action = "rename", .force = true } } },
});

const TAG_FLAGS = flag_map(&.{
    .{ "-f", .{ .bool_field = .force } },
    .{ "--force", .{ .bool_field = .force } },
    .{ "-d", .{ .action = .{ .action = "delete" } } },
    .{ "--delete", .{ .action = .{ .action = "delete" } } },
    .{ "-l", .{ .action = .{ .action = "list" } } },
    .{ "--list", .{ .action = .{ .action = "list" } } },
    .{ "-m", .{ .needs_value = "message" } },
    .{ "--message", .{ .needs_value = "message" } },
});

const STASH_FLAGS = flag_map(&.{
    .{ "-u", .{ .bool_field = .include_untracked } },
    .{ "--include-untracked", .{ .bool_field = .include_untracked } },
    .{ "-k", .{ .bool_field = .keep_index } },
    .{ "--keep-index", .{ .bool_field = .keep_index } },
    .{ "-S", .{ .bool_field = .staged } },
    .{ "--staged", .{ .bool_field = .staged } },
    .{ "-m", .{ .needs_value = "message" } },
    .{ "--message", .{ .needs_value = "message" } },
    .{ "push", .{ .action = .{ .action = "push" } } },
    .{ "pop", .{ .action = .{ .action = "pop" } } },
    .{ "apply", .{ .action = .{ .action = "apply" } } },
    .{ "drop", .{ .action = .{ .action = "drop" } } },
    .{ "list", .{ .action = .{ .action = "list" } } },
    .{ "show", .{ .action = .{ .action = "show" } } },
});

const RESTORE_FLAGS = flag_map(&.{
    .{ "-S", .{ .bool_field = .staged } },
    .{ "--staged", .{ .bool_field = .staged } },
    .{ "--cached", .{ .bool_field = .staged } },
    .{ "-W", .{ .bool_field = .worktree } },
    .{ "--worktree", .{ .bool_field = .worktree } },
    .{ "--source", .{ .needs_value = "source" } },
});

const RESET_FLAGS = flag_map(&.{
    .{ "--soft", .{ .mode = "soft" } },
    .{ "--mixed", .{ .mode = "mixed" } },
    .{ "--hard", .{ .mode = "hard" } },
    .{ "--merge", .{ .mode = "merge" } },
    .{ "--keep", .{ .mode = "keep" } },
});

const FETCH_FLAGS = flag_map(&.{
    .{ "-p", .{ .bool_field = .prune } },
    .{ "--prune", .{ .bool_field = .prune } },
    .{ "-t", .{ .bool_field = .tags_flag } },
    .{ "--tags", .{ .bool_field = .tags_flag } },
    .{ "--all", .{ .bool_field = .all } },
});

const PULL_FLAGS = flag_map(&.{
    .{ "-r", .{ .bool_field = .rebase_flag } },
    .{ "--rebase", .{ .bool_field = .rebase_flag } },
    .{ "--ff-only", .{ .bool_field = .ff_only } },
});

const PUSH_FORCE_HINT =
    "pass mode=\"force_with_lease\" or flags={\"--force-with-lease\"} instead " ++
    "(raw --force is blocked)";

const PUSH_FLAGS = flag_map(&.{
    .{ "--force-with-lease", .{ .mode = "force_with_lease" } },
    .{ "--tags", .{ .mode = "tags" } },
    .{ "-d", .{ .mode = "delete" } },
    .{ "--delete", .{ .mode = "delete" } },
    .{ "-u", .{ .bool_field = .set_upstream } },
    .{ "--set-upstream", .{ .bool_field = .set_upstream } },
    .{ "-f", .{ .refused_hint = PUSH_FORCE_HINT } },
    .{ "--force", .{ .refused_hint = PUSH_FORCE_HINT } },
});

const RM_FLAGS = flag_map(&.{
    .{ "--cached", .{ .bool_field = .cached } },
    .{ "-r", .{ .bool_field = .recursive } },
    .{ "--recursive", .{ .bool_field = .recursive } },
    .{ "-f", .{ .bool_field = .force } },
    .{ "--force", .{ .bool_field = .force } },
});

const MV_FLAGS = flag_map(&.{
    .{ "-f", .{ .bool_field = .force } },
    .{ "--force", .{ .bool_field = .force } },
});

const COMMON_VALUE_FLAGS = flag_map(&.{
    .{ "-C", .{ .needs_value = "dir" } },
});

/// Resolves a CLI flag string for `verb` using closed comptime tables.
pub fn resolve_flag_for_verb(verb: Verb, flag: []const u8) ?ResolvedFlag {
    const per_verb: ?ResolvedFlag = switch (verb) {
        .status => STATUS_FLAGS.get(flag),
        .diff => DIFF_FLAGS.get(flag),
        .log => LOG_FLAGS.get(flag),
        .show => SHOW_FLAGS.get(flag),
        .blame => BLAME_FLAGS.get(flag),
        .rev_parse => REV_PARSE_FLAGS.get(flag),
        .branches => BRANCHES_FLAGS.get(flag),
        .tags, .stashes => null,
        .add => ADD_FLAGS.get(flag),
        .commit => COMMIT_FLAGS.get(flag),
        .cherry_pick => CHERRY_PICK_FLAGS.get(flag),
        .merge => MERGE_FLAGS.get(flag),
        .rebase => REBASE_FLAGS.get(flag),
        .@"switch" => SWITCH_FLAGS.get(flag),
        .branch => BRANCH_FLAGS.get(flag),
        .tag => TAG_FLAGS.get(flag),
        .stash => STASH_FLAGS.get(flag),
        .restore => RESTORE_FLAGS.get(flag),
        .reset => RESET_FLAGS.get(flag),
        .fetch => FETCH_FLAGS.get(flag),
        .pull => PULL_FLAGS.get(flag),
        .push => PUSH_FLAGS.get(flag),
        .rm => RM_FLAGS.get(flag),
        .mv => MV_FLAGS.get(flag),
    };
    return per_verb orelse COMMON_VALUE_FLAGS.get(flag);
}

/// Human-readable list of supported `flags={...}` strings for `verb`.
pub fn list_flags(verb: Verb) []const u8 {
    return switch (verb) {
        .status => "-uall, --untracked-files=all, -uno, --untracked-files=no," ++
            " -unormal, --untracked-files=normal, --ignored",
        .diff => "--staged, --cached, --stat, --name-only, --name-status, -p, --patch, " ++
            "-w, --ignore-all-space",
        .log => "--stat, --name-only, --name-status, --no-merges, --first-parent, --all",
        .show => "--stat, --name-only, --name-status, -s, --no-patch, -p, --patch",
        .blame => "-w, --ignore-all-space",
        .rev_parse => "--short, --verify, --abbrev-ref, --show-toplevel",
        .branches => "-a, --all, -r, --remotes",
        .tags, .stashes => "",
        .add => "-A, --all, -u, --update, -N, --intent-to-add",
        .commit => "-a, --all, --amend, --allow-empty, --no-edit, --no-verify",
        .cherry_pick => "--abort, --continue, --skip, -n, --no-commit",
        .merge => "--ff-only, --no-ff, --squash, --abort, --continue",
        .rebase => "--abort, --continue, --skip, --autostash",
        .@"switch" => "-c, --create, -d, --detach, -f, --force",
        .branch => "-a, --all, -r, --remotes, -f, --force, -d, --delete, -D, -m, --move, -M",
        .tag => "-f, --force, -d, --delete, -l, --list",
        .stash => "-u, --include-untracked, -k, --keep-index, -S, --staged, " ++
            "push, pop, apply, drop, list, show",
        .restore => "-S, --staged, --cached, -W, --worktree",
        .reset => "--soft, --mixed, --hard, --merge, --keep",
        .fetch => "-p, --prune, -t, --tags, --all",
        .pull => "-r, --rebase, --ff-only",
        .push => "--force-with-lease, --tags, -d, --delete, -u, --set-upstream",
        .rm => "--cached, -r, --recursive, -f, --force",
        .mv => "-f, --force",
    };
}

/// Expands `in.flags` into typed fields on `in`, rejecting unknown, value-requiring,
/// refused, blocked, or conflicting flags with actionable errors. A display flag of a
/// read-only verb goes to `in.passthrough`.
pub fn apply_flags(arena: Allocator, in: *Input) Allocator.Error!?[]const u8 {
    var passthrough: std.ArrayList([]const u8) = .empty;
    for (in.flags) |raw_flag| {
        if (resolve_flag_for_verb(in.verb, raw_flag) == null) {
            if (std.mem.cutScalar(u8, raw_flag, '=')) |parts| {
                const eq_key, const eq_val = parts;
                if (resolve_flag_for_verb(in.verb, eq_key)) |eq_res| {
                    if (eq_res == .needs_value) {
                        if (try apply_inline_value_flag(
                            arena,
                            in,
                            raw_flag,
                            eq_res.needs_value,
                            eq_val,
                        )) |err| {
                            return err;
                        }
                        continue;
                    }
                }
            }
        }
        if (resolve_flag_for_verb(in.verb, raw_flag) == null) {
            if (blocked_flag(raw_flag)) |blocked| {
                const call = try arena.print("git.{s}", .{in.verb.name()});
                return try blocked_flag_text(arena, call, raw_flag, blocked);
            }
            if (takes_display_flags(in.verb) and is_display_flag(raw_flag)) {
                try passthrough.append(arena, raw_flag);
                continue;
            }
        }
        const resolved = resolve_flag_for_verb(in.verb, raw_flag) orelse {
            const supported = list_flags(in.verb);
            if (supported.len == 0) {
                return try std.fmt.allocPrint(
                    arena,
                    "Error: git.{s}: flag \"{s}\" is not supported (this verb takes no flags).\n" ++
                        "Next step: {s}",
                    .{ in.verb.name(), raw_flag, in.verb.example_call() },
                );
            }
            const display = if (takes_display_flags(in.verb)) DISPLAY_FLAGS_HINT else "";
            return try std.fmt.allocPrint(
                arena,
                "Error: git.{s}: unknown flag \"{s}\" (valid flags: {s}{s}).\nNext step: {s}",
                .{ in.verb.name(), raw_flag, supported, display, in.verb.example_call() },
            );
        };
        switch (resolved) {
            .bool_field => |bf| bf.set(in),
            .mode => |m| {
                if (in.mode.len > 0 and !std.mem.eql(u8, in.mode, m)) {
                    return try std.fmt.allocPrint(
                        arena,
                        "Error: git.{s}: conflicting mode \"{s}\" and flag \"{s}\" " ++
                            "(sets mode=\"{s}\").\nNext step: pass only one mode.",
                        .{ in.verb.name(), in.mode, raw_flag, m },
                    );
                }
                in.mode = m;
            },
            .action => |a| {
                if (in.action.len > 0 and !std.mem.eql(u8, in.action, a.action)) {
                    return try std.fmt.allocPrint(
                        arena,
                        "Error: git.{s}: conflicting action \"{s}\" and flag \"{s}\" " ++
                            "(sets action=\"{s}\").\nNext step: pass only one action.",
                        .{ in.verb.name(), in.action, raw_flag, a.action },
                    );
                }
                in.action = a.action;
                if (a.force) in.force = true;
            },
            .untracked => |u| {
                if (in.untracked.len > 0 and !std.mem.eql(u8, in.untracked, u)) {
                    return try std.fmt.allocPrint(
                        arena,
                        "Error: git.{s}: conflicting untracked \"{s}\" and flag \"{s}\" " ++
                            "(sets untracked=\"{s}\").\nNext step: pass only one untracked mode.",
                        .{ in.verb.name(), in.untracked, raw_flag, u },
                    );
                }
                in.untracked = u;
            },
            .needs_value => |field| {
                return try std.fmt.allocPrint(
                    arena,
                    "Error: git.{s}: flag \"{s}\" requires a value; pass {s}=... as a field " ++
                        "instead.\nNext step: {s}",
                    .{ in.verb.name(), raw_flag, field, in.verb.example_call() },
                );
            },
            .refused_hint => |hint| {
                return try std.fmt.allocPrint(
                    arena,
                    "Error: git.{s}: flag \"{s}\" is refused; {s}.\nNext step: {s}",
                    .{ in.verb.name(), raw_flag, hint, in.verb.example_call() },
                );
            },
        }
    }
    in.passthrough = passthrough.items;
    // A spec with no ':' names a revision, not REV:PATH: it is the rev, so paths may follow.
    if (in.verb == .show and in.rev.len == 0 and in.spec.len > 0 and
        std.mem.findScalar(u8, in.spec, ':') == null)
    {
        in.rev = in.spec;
        in.spec = "";
    }
    return null;
}

const InlineValueField = enum { grep, author, since, until, message, pickaxe, limit, source };

fn apply_inline_value_flag(
    arena: Allocator,
    in: *Input,
    raw_flag: []const u8,
    field_name: []const u8,
    val: []const u8,
) Allocator.Error!?[]const u8 {
    if (val.len == 0) {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: flag \"{s}\" requires a non-empty value; pass {s}=... as a field.\n" ++
                "Next step: {s}",
            .{ in.verb.name(), raw_flag, field_name, in.verb.example_call() },
        );
    }
    const field = std.meta.stringToEnum(InlineValueField, field_name) orelse {
        return try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: flag \"{s}\" requires a value; pass {s}=... as a field instead.\n" ++
                "Next step: {s}",
            .{ in.verb.name(), raw_flag, field_name, in.verb.example_call() },
        );
    };
    switch (field) {
        .grep => if (in.grep.len == 0) {
            in.grep = val;
        },
        .author => if (in.author.len == 0) {
            in.author = val;
        },
        .since => if (in.since.len == 0) {
            in.since = val;
        },
        .until => if (in.until.len == 0) {
            in.until = val;
        },
        .message => if (in.message.len == 0) {
            in.message = val;
        },
        .pickaxe => if (in.pickaxe.len == 0) {
            in.pickaxe = val;
        },
        .source => if (in.source.len == 0) {
            in.source = val;
        },
        .limit => {
            const parsed = std.fmt.parseInt(i64, val, 10) catch {
                return try std.fmt.allocPrint(
                    arena,
                    "Error: git.{s}: invalid integer in \"{s}\"; pass limit=N.\nNext step: {s}",
                    .{ in.verb.name(), raw_flag, in.verb.example_call() },
                );
            };
            if (in.limit == null) in.limit = parsed;
        },
    }
    return null;
}

/// Returns an actionable error when a caller mistakenly passes a known CLI flag inside
/// `paths={...}` or `path="..."`.
fn path_flag_error(arena: Allocator, verb: Verb, path: []const u8) Allocator.Error!?[]const u8 {
    if (path.len == 0 or path[0] != '-') return null;
    const resolved = resolve_flag_for_verb(verb, path) orelse return null;
    return switch (resolved) {
        .bool_field => |bf| try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass {s}=true or " ++
                "flags={{\"{s}\"}} instead.\nNext step: {s}",
            .{ verb.name(), path, bf.field_name(), path, verb.example_call() },
        ),
        .mode => |m| try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass mode=\"{s}\" or " ++
                "flags={{\"{s}\"}} instead.\nNext step: {s}",
            .{ verb.name(), path, m, path, verb.example_call() },
        ),
        .action => |a| if (a.force)
            try std.fmt.allocPrint(
                arena,
                "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass action=\"{s}\", " ++
                    "force=true or flags={{\"{s}\"}} instead.\nNext step: {s}",
                .{ verb.name(), path, a.action, path, verb.example_call() },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass action=\"{s}\" or " ++
                    "flags={{\"{s}\"}} instead.\nNext step: {s}",
                .{ verb.name(), path, a.action, path, verb.example_call() },
            ),
        .untracked => |u| try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass untracked=\"{s}\" or " ++
                "flags={{\"{s}\"}} instead.\nNext step: {s}",
            .{ verb.name(), path, u, path, verb.example_call() },
        ),
        .needs_value => |field| try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; pass {s}=... instead.\n" ++
                "Next step: {s}",
            .{ verb.name(), path, field, verb.example_call() },
        ),
        .refused_hint => |hint| try std.fmt.allocPrint(
            arena,
            "Error: git.{s}: \"{s}\" is a CLI flag, not a file path; {s}.\nNext step: {s}",
            .{ verb.name(), path, hint, verb.example_call() },
        ),
    };
}

/// Typed input options for all `git.<verb>` operations.
pub const Input = struct {
    verb: Verb,
    // Common
    dir: []const u8 = "",
    paths: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    flags: []const []const u8 = &.{},
    /// The display flags of `flags` that go to git as given (set by `apply_flags`).
    passthrough: []const []const u8 = &.{},
    // Refs & specs
    base: []const u8 = "",
    rev: []const u8 = "",
    revs: []const []const u8 = &.{},
    range: []const u8 = "",
    ref: []const u8 = "",
    spec: []const u8 = "",
    path: []const u8 = "",
    source: []const u8 = "",
    destination: []const u8 = "",
    onto: []const u8 = "",
    branch: []const u8 = "",
    name: []const u8 = "",
    new_name: []const u8 = "",
    start_point: []const u8 = "",
    target: []const u8 = "",
    remote: []const u8 = "",
    refspec: []const u8 = "",
    pattern: []const u8 = "",
    message: []const u8 = "",
    grep: []const u8 = "",
    author: []const u8 = "",
    since: []const u8 = "",
    until: []const u8 = "",
    pickaxe: []const u8 = "",
    // Enums (raw strings validated by parse_enum)
    mode: []const u8 = "",
    action: []const u8 = "",
    untracked: []const u8 = "",
    // Flags
    staged: bool = false,
    worktree: bool = false,
    stat: bool = false,
    names_only: bool = false,
    hunks: bool = false,
    no_hunks: bool = false,
    files: bool = false,
    short: bool = false,
    verify: bool = false,
    abbrev_ref: bool = false,
    top_level: bool = false,
    all: bool = false,
    remotes: bool = false,
    update: bool = false,
    intent_to_add: bool = false,
    amend: bool = false,
    allow_empty: bool = false,
    no_edit: bool = false,
    no_verify: bool = false,
    no_commit: bool = false,
    autostash: bool = false,
    create: bool = false,
    detach: bool = false,
    force: bool = false,
    include_untracked: bool = false,
    keep_index: bool = false,
    prune: bool = false,
    tags_flag: bool = false,
    rebase_flag: bool = false,
    ff_only: bool = false,
    set_upstream: bool = false,
    cached: bool = false,
    recursive: bool = false,
    ignored: bool = false,
    ignore_space: bool = false,
    no_merges: bool = false,
    first_parent: bool = false,
    name_status: bool = false,
    no_patch: bool = false,
    // Integers
    limit: ?i64 = null,
    context: ?i64 = null,
    from: ?i64 = null,
    to: ?i64 = null,
    index: ?i64 = null,

    /// The one file of git.blame: `path`, or the single entry of `paths`.
    fn blame_path(in: Input) []const u8 {
        if (in.path.len > 0) return in.path;
        return if (in.paths.len == 1) in.paths[0] else "";
    }
};

pub const StatusItem = struct {
    code: []const u8,
    path: []const u8,
};

pub const DiffItem = struct {
    path: []const u8,
    add: i64 = 0,
    del: i64 = 0,
    binary: bool = false,
};

pub const CommitItem = struct {
    hash: []const u8,
    subject: []const u8,
    files: []const []const u8 = &.{},
};

pub const BranchItem = struct {
    name: []const u8,
    sha: []const u8,
    current: bool = false,
    upstream: []const u8 = "",
    remote: bool = false,
};

pub const TagItem = struct {
    name: []const u8,
    sha: []const u8,
    subject: []const u8 = "",
};

pub const StashItem = struct {
    ref: []const u8,
    index: i64,
    subject: []const u8,
};

pub const BlameItem = struct {
    line: i64,
    last: i64,
    commit: []const u8,
    author: []const u8,
    date: []const u8,
    text: []const u8,
};

pub const Items = union(enum) {
    none,
    status: []const StatusItem,
    diff: []const DiffItem,
    commits: []const CommitItem,
    branches: []const BranchItem,
    tags: []const TagItem,
    stashes: []const StashItem,
    blame: []const BlameItem,
};

/// Structured output returned by every `git.<verb>` call.
pub const OpResult = struct {
    ok: bool = false,
    exit: i32 = -1,
    action: []const u8 = "",
    sha: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    upstream: ?[]const u8 = null,
    ahead: ?i64 = null,
    behind: ?i64 = null,
    clean: ?bool = null,
    current: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    path: ?[]const u8 = null,
    rev: ?[]const u8 = null,
    more: ?bool = null,
    files_count: ?i64 = null,
    add_lines: ?i64 = null,
    del_lines: ?i64 = null,
    changed: []const []const u8 = &.{},
    conflicts: []const []const u8 = &.{},
    items: Items = .none,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    text: []const u8 = "",
};

/// Either a validated command plan or an actionable validation error (before policy/execution).
pub const Validation = union(enum) {
    ok: Plan,
    err: []const u8,
};

/// A validated, ready-to-run git invocation plan.
pub const Plan = struct {
    verb: Verb,
    action: []const u8,
    argv: []const []const u8,
    mutating: bool,
    policy: PolicySpec,
    /// Query HEAD sha + branch after success (commit, merge, cherry-pick, rebase, switch,
    /// reset, pull).
    query_head: bool = false,
    /// Query unmerged conflicts on failure (merge, cherry-pick, rebase, pull, stash pop/apply).
    query_conflicts: bool = false,
    /// Limit used by list/log verbs.
    limit: usize = LIST_LIMIT_DEFAULT,
    /// Paths echoed into `changed` when relevant.
    hint_paths: []const []const u8 = &.{},
    /// For `show` line pagination.
    from_line: i64 = 1,
    /// The same diff with its patch (`-p`), planned for a stat-only diff: `execute` runs it
    /// when the stat is small. Empty: no patch is planned.
    patch_argv: []const []const u8 = &.{},
    /// Structured parser mode for hybrid verbs (`branch`, `tag`, `stash`).
    parse_mode: ParseMode = .default,
    /// The plan carries display flags from `flags`: the output is returned as git wrote it.
    raw: bool = false,
};

pub const ParseMode = enum { default, branches, tags, stashes, stash_show };

/// Validates all inputs for `in.verb` and builds the exact shell-free `argv` and policy spec.
/// Does not spawn any subprocess.
pub fn validate(arena: Allocator, raw_in: Input) Allocator.Error!Validation {
    var in = raw_in;
    if (try apply_flags(arena, &in)) |why| return .{ .err = why };
    var result = try validate_fields(arena, in);
    switch (result) {
        .ok => |*plan| if (in.passthrough.len > 0) {
            try add_passthrough(arena, plan, in.passthrough);
        },
        .err => {},
    }
    return result;
}

/// The plan of `raw_in` from its typed fields.
fn validate_fields(arena: Allocator, in: Input) Allocator.Error!Validation {
    var argv: std.ArrayList([]const u8) = .empty;
    const pol = classify_policy(.{
        .verb = in.verb,
        .mode = in.mode,
        .action = in.action,
        .name = in.name,
        .paths = in.paths,
        .source = in.source,
        .destination = in.destination,
        .staged = in.staged,
        .worktree = in.worktree,
        .refspec = in.refspec,
        .no_verify = in.no_verify,
    });

    switch (in.verb) {
        .status => {
            const untracked: UntrackedMode = if (in.untracked.len == 0)
                .normal
            else switch (try parse_enum(
                UntrackedMode,
                arena,
                in.verb,
                "untracked",
                in.untracked,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            const untracked_arg: []const u8 = switch (untracked) {
                .normal => "--untracked-files=normal",
                .all => "--untracked-files=all",
                .no => "--untracked-files=no",
            };
            try argv.appendSlice(arena, &.{
                "status",
                "--porcelain=v2",
                "--branch",
                untracked_arg,
            });
            if (in.ignored) try argv.append(arena, "--ignored");
            if (in.paths.len > 0) {
                try argv.append(arena, "--");
                for (in.paths) |p| {
                    if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                    if (try validate_path(arena, in.verb, p, false)) |why| return .{ .err = why };
                    try argv.append(arena, p);
                }
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "status",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                },
            };
        },

        .diff => {
            const count = @as(u8, @intFromBool(in.base.len > 0)) +
                @as(u8, @intFromBool(in.rev.len > 0)) +
                @as(u8, @intFromBool(in.range.len > 0));
            if (count > 1) {
                return .{ .err = "Error: git.diff: give at most one of base, rev," ++
                    " or range.\nNext step: git.diff{base=\"main\"} " ++
                    "or git.diff{staged=true}" };
            }
            if (in.staged and count > 0) {
                return .{ .err = "Error: git.diff: staged=true cannot be combined " ++
                    "with base, rev, or range.\nNext step: git.diff{staged=true," ++
                    " hunks=true}" };
            }
            if (in.base.len > 0) if (try validate_ref(arena, in.verb, "base", in.base)) |w|
                return .{ .err = w };
            if (in.rev.len > 0) if (try validate_ref(arena, in.verb, "rev", in.rev)) |w|
                return .{ .err = w };
            if (in.range.len > 0) {
                if (std.mem.find(u8, in.range, "..") == null) {
                    return .{ .err = "Error: git.diff: range must contain '..' (A..B " ++
                        "or A...B).\nNext step: git.diff{range=\"main..HEAD\"}" };
                }
                if (try validate_ref(arena, in.verb, "range", in.range)) |w| return .{ .err = w };
                const i = std.mem.find(u8, in.range, "..").?;
                var rhs = in.range[i + 2 ..];
                if (std.mem.startsWith(u8, rhs, ".")) rhs = rhs[1..];
                if (rhs.len > 0) if (try validate_ref(arena, in.verb, "range", rhs)) |w|
                    return .{ .err = w };
            }
            const ctx: i64 = std.math.clamp(in.context orelse 3, 0, 20);
            const name_status = in.name_status and !in.hunks;
            const names_only = in.names_only and !in.hunks and !name_status;
            const diff_mode_arg: []const u8 = if (name_status)
                "--name-status"
            else if (names_only)
                "--name-only"
            else
                "--numstat";
            // The end of the mode argument: where the planned patch puts its -p.
            var mode_end: usize = 0;
            if (in.rev.len > 0) {
                try argv.appendSlice(arena, &.{
                    "show",
                    "--format=",
                    "--no-color",
                    "--no-ext-diff",
                    "--no-textconv",
                    diff_mode_arg,
                });
                mode_end = argv.items.len;
                if (in.ignore_space) try argv.append(arena, "-w");
                if (in.hunks) try argv.appendSlice(arena, &.{
                    "-p",
                    try arena.print("-U{d}", .{ctx}),
                });
                try argv.append(arena, in.rev);
            } else {
                try argv.appendSlice(arena, &.{
                    "diff",
                    "--no-color",
                    "--no-ext-diff",
                    "--no-textconv",
                });
                if (in.staged) try argv.append(arena, "--cached");
                if (in.ignore_space) try argv.append(arena, "-w");
                try argv.append(arena, diff_mode_arg);
                mode_end = argv.items.len;
                if (in.hunks) try argv.appendSlice(arena, &.{
                    "-p",
                    try arena.print("-U{d}", .{ctx}),
                });
                if (in.range.len > 0) {
                    try argv.append(arena, in.range);
                } else if (in.base.len > 0) {
                    try argv.append(arena, in.base);
                } else if (!in.staged) {
                    try argv.append(arena, "HEAD");
                }
            }
            try argv.append(arena, "--");
            for (in.paths) |p| {
                if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                if (try validate_path(arena, in.verb, p, false)) |why| return .{ .err = why };
                try argv.append(arena, p);
            }
            // A stat-only diff also plans its patch: execute shows a small one with no second
            // call.
            var patch_argv: []const []const u8 = &.{};
            if (!in.hunks and !in.no_hunks and !in.stat and !names_only and !name_status) {
                const with_patch = try arena.alloc([]const u8, argv.items.len + 2);
                @memcpy(with_patch[0..mode_end], argv.items[0..mode_end]);
                with_patch[mode_end] = "-p";
                with_patch[mode_end + 1] = try arena.print("-U{d}", .{ctx});
                @memcpy(with_patch[mode_end + 2 ..], argv.items[mode_end..]);
                patch_argv = with_patch;
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = if (in.staged) "diff.staged" else "diff",
                .argv = argv.items,
                .mutating = false,
                .policy = pol,
                .patch_argv = patch_argv,
            } };
        },

        .log => {
            const limit: usize = @intCast(std.math.clamp(in.limit orelse 20, 1, 200));
            try argv.appendSlice(arena, &.{
                "log",
                "--no-color",
                "--no-show-signature",
                try arena.print("-n{d}", .{limit + 1}),
                "--format=%x01%h%x09%s",
            });
            if (in.name_status)
                try argv.append(arena, "--name-status")
            else if (in.files)
                try argv.append(arena, "--name-only")
            else if (in.stat)
                try argv.append(arena, "--stat");
            if (in.no_merges) try argv.append(arena, "--no-merges");
            if (in.first_parent) try argv.append(arena, "--first-parent");
            if (in.all) try argv.append(arena, "--all");
            if (in.grep.len > 0) {
                if (has_control_byte(in.grep)) {
                    return .{
                        .err = "Error: git.log: invalid grep pattern (control chars).",
                    };
                }
                try argv.append(arena, try arena.print("--grep={s}", .{in.grep}));
            }
            if (in.author.len > 0) {
                if (has_control_byte(in.author)) {
                    return .{
                        .err = "Error: git.log: invalid author (control chars).",
                    };
                }
                try argv.append(arena, try arena.print("--author={s}", .{in.author}));
            }
            if (in.since.len > 0) {
                if (has_control_byte(in.since)) {
                    return .{
                        .err = "Error: git.log: invalid since (control chars).",
                    };
                }
                try argv.append(arena, try arena.print("--since={s}", .{in.since}));
            }
            if (in.until.len > 0) {
                if (has_control_byte(in.until)) {
                    return .{
                        .err = "Error: git.log: invalid until (control chars).",
                    };
                }
                try argv.append(arena, try arena.print("--until={s}", .{in.until}));
            }
            if (in.pickaxe.len > 0) {
                if (has_control_byte(in.pickaxe)) {
                    return .{
                        .err = "Error: git.log: invalid pickaxe pattern (control chars).",
                    };
                }
                try argv.append(arena, try arena.print("-S{s}", .{in.pickaxe}));
            }
            if (in.range.len > 0) {
                if (try validate_ref(arena, in.verb, "range", in.range)) |w| return .{ .err = w };
                try argv.append(arena, in.range);
            } else if (in.rev.len > 0) {
                if (try validate_ref(arena, in.verb, "rev", in.rev)) |w| return .{ .err = w };
                try argv.append(arena, in.rev);
            } else if (in.base.len > 0) {
                if (try validate_ref(arena, in.verb, "base", in.base)) |w| return .{ .err = w };
                try argv.append(arena, try arena.print("{s}..HEAD", .{in.base}));
            }
            try argv.append(arena, "--");
            for (in.paths) |p| {
                if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                if (try validate_path(arena, in.verb, p, false)) |why| return .{ .err = why };
                try argv.append(arena, p);
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "log",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                    .limit = limit,
                },
            };
        },

        .show => {
            if (in.spec.len > 0 and in.paths.len > 0) {
                return .{ .err = "Error: git.show: spec cannot be combined with paths.\n" ++
                    "Next step: git.show{rev=\"HEAD\", paths={\"src/main.zig\"}}" };
            }
            if (in.path.len > 0 and in.paths.len > 0) {
                return .{ .err = "Error: git.show: path cannot be combined with paths.\n" ++
                    "Next step: git.show{rev=\"HEAD\", paths={\"src/main.zig\"}}" };
            }
            const target_spec: []const u8 = blk: {
                const has_path = in.path.len > 0;
                if (has_path) {
                    if (try path_flag_error(arena, in.verb, in.path)) |w| return .{ .err = w };
                    if (try validate_path(arena, in.verb, in.path, false)) |w| return .{ .err = w };
                }
                if (in.spec.len > 0) {
                    if (!has_path) break :blk in.spec;
                    // A spec with its own path and a path field name two files: refuse, never
                    // drop one of them.
                    if (std.mem.findScalar(u8, in.spec, ':') != null) {
                        return .{ .err = "Error: git.show: spec already names a path; path " ++
                            "cannot be combined with it.\nNext step: git.show{rev=\"HEAD\", " ++
                            "path=\"src/main.zig\"}" };
                    }
                    break :blk try arena.print("{s}:{s}", .{ in.spec, in.path });
                }
                // With no commit named, the commit is HEAD.
                const rev = if (in.rev.len > 0) in.rev else "HEAD";
                if (try validate_ref(arena, in.verb, "rev", rev)) |w| return .{ .err = w };
                if (has_path) break :blk try arena.print("{s}:{s}", .{ rev, in.path });
                break :blk rev;
            };
            if (try validate_ref(arena, in.verb, "spec", target_spec)) |w| return .{ .err = w };
            try argv.appendSlice(arena, &.{
                "show",
                "--no-color",
                "--no-ext-diff",
                "--no-textconv",
            });
            if (in.no_patch and !in.hunks) {
                try argv.append(arena, "-s");
            }
            if (in.name_status and !in.hunks and !in.stat) {
                try argv.append(arena, "--name-status");
            } else if (in.names_only and !in.hunks and !in.stat) {
                try argv.append(arena, "--name-only");
            } else if (in.stat and !in.hunks) {
                try argv.append(arena, "--stat");
            }
            try argv.appendSlice(arena, &.{
                target_spec,
                "--",
            });
            for (in.paths) |p| {
                if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                if (try validate_path(arena, in.verb, p, false)) |why| return .{ .err = why };
                try argv.append(arena, p);
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = "show",
                .argv = argv.items,
                .mutating = false,
                .policy = pol,
                .from_line = @max(1, in.from orelse 1),
            } };
        },

        .blame => {
            if (in.path.len > 0 and in.paths.len > 0) {
                return .{ .err = "Error: git.blame: path cannot be combined with paths.\n" ++
                    "Next step: git.blame{path=\"src/main.zig\", from=1, to=40}" };
            }
            if (in.paths.len > 1) {
                return .{ .err = "Error: git.blame: paths takes one file.\nNext step: " ++
                    "git.blame{path=\"src/main.zig\", from=1, to=40}" };
            }
            const blame_file = in.blame_path();
            if (blame_file.len == 0) {
                return .{ .err = "Error: git.blame: path is required.\nNext step: " ++
                    "git.blame{path=\"src/main.zig\", from=1, to=40}" };
            }
            if (try path_flag_error(arena, in.verb, blame_file)) |w| return .{ .err = w };
            if (try validate_path(arena, in.verb, blame_file, false)) |w| return .{ .err = w };
            if (in.rev.len > 0) if (try validate_ref(arena, in.verb, "rev", in.rev)) |w|
                return .{ .err = w };
            try argv.appendSlice(arena, &.{ "blame", "--porcelain" });
            if (in.ignore_space) try argv.append(arena, "-w");
            const from_l = @max(1, in.from orelse 1);
            const max_to = from_l + @as(i64, BLAME_LINES_MAX) - 1;
            const to_l = if (in.to) |t| @min(t, max_to) else max_to;
            if (to_l < from_l) {
                return .{ .err = "Error: git.blame: to must be >= from.\nNext step: " ++
                    "git.blame{path=\"src/main.zig\", from=1, to=40}" };
            }
            try argv.appendSlice(arena, &.{ "-L", try arena.print("{d},{d}", .{ from_l, to_l }) });
            if (in.rev.len > 0) try argv.append(arena, in.rev);
            try argv.appendSlice(arena, &.{ "--", blame_file });
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "blame",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                },
            };
        },

        .rev_parse => {
            try argv.append(arena, "rev-parse");
            if (in.top_level) {
                try argv.append(arena, "--show-toplevel");
                return .{
                    .ok = .{
                        .verb = in.verb,
                        .action = "rev_parse",
                        .argv = argv.items,
                        .mutating = false,
                        .policy = pol,
                    },
                };
            }
            const target_ref = if (in.ref.len > 0) in.ref else "HEAD";
            if (try validate_ref(arena, in.verb, "ref", target_ref)) |w| return .{ .err = w };
            if (in.verify) try argv.append(arena, "--verify");
            if (in.short) try argv.append(arena, "--short");
            if (in.abbrev_ref) try argv.append(arena, "--abbrev-ref");
            try argv.append(arena, target_ref);
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "rev_parse",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                },
            };
        },

        .branches => {
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            try argv.appendSlice(arena, &.{
                "for-each-ref",
                "--format=%(HEAD)%09%(refname:short)%09%(objectname:short)" ++
                    "%09%(upstream:short)%09%(refname)",
            });
            if (in.all) {
                try argv.appendSlice(arena, &.{ "refs/heads", "refs/remotes" });
            } else if (in.remotes) {
                try argv.append(arena, "refs/remotes");
            } else {
                try argv.append(arena, "refs/heads");
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "branches",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                    .limit = limit,
                },
            };
        },

        .tags => {
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            try argv.appendSlice(arena, &.{
                "tag",
                "--list",
                "--sort=-creatordate",
                "--format=%(refname:short)%09%(objectname:short)%09%(contents:subject)",
            });
            if (in.pattern.len > 0) {
                if (try validate_ref(arena, in.verb, "pattern", in.pattern)) |w|
                    return .{ .err = w };
                try argv.appendSlice(arena, &.{ "--", in.pattern });
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "tags",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                    .limit = limit,
                },
            };
        },

        .stashes => {
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            try argv.appendSlice(arena, &.{ "stash", "list", "--format=%gd%x09%gs" });
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "stashes",
                    .argv = argv.items,
                    .mutating = false,
                    .policy = pol,
                    .limit = limit,
                },
            };
        },

        .add => {
            if (in.paths.len == 0 and !in.all and !in.update) {
                return .{ .err = "Error: git.add: give paths={...}, all=true, or " ++
                    "update=true.\nNext step: git.add{paths={\"src/main.zig\"}}" };
            }
            try argv.append(arena, "add");
            if (in.all) try argv.append(arena, "--all");
            if (in.update) try argv.append(arena, "--update");
            if (in.intent_to_add) try argv.append(arena, "--intent-to-add");
            if (in.paths.len > 0) {
                try argv.append(arena, "--");
                for (in.paths) |p| {
                    if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                    if (try validate_path(arena, in.verb, p, true)) |why| return .{ .err = why };
                    try argv.append(arena, p);
                }
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "add",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .hint_paths = in.paths,
                },
            };
        },

        .commit => {
            if (in.message.len == 0 and !in.amend and !in.no_edit) {
                return .{ .err = "Error: git.commit: message is required (unless " ++
                    "amend=true or no_edit=true).\nNext step: git.commit{message=\"Add " ++
                    "feature\"}" };
            }
            if (std.mem.findScalar(u8, in.message, 0) != null) {
                return .{ .err = "Error: git.commit: message cannot contain NUL " ++
                    "bytes.\nNext step: pass a valid commit message." };
            }
            try argv.append(arena, "commit");
            if (in.all) try argv.append(arena, "--all");
            if (in.amend) try argv.append(arena, "--amend");
            if (in.allow_empty) try argv.append(arena, "--allow-empty");
            if (in.no_verify) try argv.append(arena, "--no-verify");
            if (in.message.len > 0) {
                try argv.appendSlice(arena, &.{ "-m", in.message });
            } else if (in.amend or in.no_edit) {
                try argv.append(arena, "--no-edit");
            }
            if (in.paths.len > 0) {
                try argv.append(arena, "--");
                for (in.paths) |p| {
                    if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                    if (try validate_path(arena, in.verb, p, true)) |why| return .{ .err = why };
                    try argv.append(arena, p);
                }
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "commit",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .query_head = true,
                    .hint_paths = in.paths,
                },
            };
        },

        .cherry_pick => {
            const mode: CherryPickMode = if (in.mode.len == 0) .pick else switch (try parse_enum(
                CherryPickMode,
                arena,
                in.verb,
                "mode",
                in.mode,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try argv.append(arena, "cherry-pick");
            switch (mode) {
                .pick => {
                    if (in.no_commit) try argv.append(arena, "--no-commit");
                    if (in.rev.len == 0 and in.revs.len == 0) {
                        return .{ .err = "Error: git.cherry_pick: rev or revs is required " ++
                            "when mode=\"pick\".\nNext step: git.cherry_pick{rev=\"abc1234\"}" };
                    }
                    if (in.rev.len > 0) {
                        if (try validate_ref(arena, in.verb, "rev", in.rev)) |w|
                            return .{ .err = w };
                        try argv.append(arena, in.rev);
                    }
                    for (in.revs) |r| {
                        if (try validate_ref(arena, in.verb, "revs", r)) |w| return .{ .err = w };
                        try argv.append(arena, r);
                    }
                },
                .abort => try argv.append(arena, "--abort"),
                .@"continue" => try argv.append(arena, "--continue"),
                .skip => try argv.append(arena, "--skip"),
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = try arena.print("cherry_pick.{s}", .{@tagName(mode)}),
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
                .query_head = true,
                .query_conflicts = mode == .pick or mode == .@"continue",
            } };
        },

        .merge => {
            const mode: MergeMode = if (in.mode.len == 0) .default else switch (try parse_enum(
                MergeMode,
                arena,
                in.verb,
                "mode",
                in.mode,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try argv.append(arena, "merge");
            switch (mode) {
                .abort => try argv.append(arena, "--abort"),
                .@"continue" => try argv.append(arena, "--continue"),
                .default, .ff_only, .no_ff, .squash => {
                    if (in.ref.len == 0) {
                        return .{ .err = "Error: git.merge: ref is required.\nNext step: " ++
                            "git.merge{ref=\"main\"}" };
                    }
                    if (try validate_ref(arena, in.verb, "ref", in.ref)) |w| return .{ .err = w };
                    switch (mode) {
                        .ff_only => try argv.append(arena, "--ff-only"),
                        .no_ff => try argv.append(arena, "--no-ff"),
                        .squash => try argv.append(arena, "--squash"),
                        else => {},
                    }
                    if (in.message.len > 0) {
                        if (std.mem.findScalar(u8, in.message, 0) != null) {
                            return .{
                                .err = "Error: git.merge: message cannot contain NUL bytes.\n" ++
                                    "Next step: pass a valid merge message.",
                            };
                        }
                        try argv.appendSlice(arena, &.{ "-m", in.message });
                    }
                    try argv.append(arena, in.ref);
                },
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = try arena.print("merge.{s}", .{@tagName(mode)}),
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
                .query_head = true,
                .query_conflicts = mode != .abort,
            } };
        },

        .rebase => {
            const mode: RebaseMode = if (in.mode.len == 0) .start else switch (try parse_enum(
                RebaseMode,
                arena,
                in.verb,
                "mode",
                in.mode,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try argv.append(arena, "rebase");
            switch (mode) {
                .start => {
                    if (in.onto.len == 0) {
                        return .{
                            .err = "Error: git.rebase: onto is required when mode=\"start\".\n" ++
                                "Next step: git.rebase{onto=\"main\"}",
                        };
                    }
                    if (try validate_ref(arena, in.verb, "onto", in.onto)) |w| return .{ .err = w };
                    if (in.autostash) try argv.append(arena, "--autostash");
                    try argv.append(arena, in.onto);
                },
                .abort => try argv.append(arena, "--abort"),
                .@"continue" => try argv.append(arena, "--continue"),
                .skip => try argv.append(arena, "--skip"),
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = try arena.print("rebase.{s}", .{@tagName(mode)}),
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
                .query_head = true,
                .query_conflicts = mode == .start or mode == .@"continue",
            } };
        },

        .@"switch" => {
            if (in.branch.len == 0) {
                return .{ .err = "Error: git.switch: branch is required.\nNext step: " ++
                    "git.switch{branch=\"main\"}" };
            }
            if (try validate_ref(arena, in.verb, "branch", in.branch)) |w| return .{ .err = w };
            try argv.append(arena, "switch");
            if (in.force) try argv.append(arena, "--force");
            if (in.detach) {
                try argv.appendSlice(arena, &.{ "--detach", in.branch });
            } else if (in.create) {
                try argv.appendSlice(arena, &.{ "-c", in.branch });
                if (in.start_point.len > 0) {
                    if (try validate_ref(arena, in.verb, "start_point", in.start_point)) |w|
                        return .{ .err = w };
                    try argv.append(arena, in.start_point);
                }
            } else {
                try argv.append(arena, in.branch);
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "switch",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .query_head = true,
                },
            };
        },

        .branch => {
            const act: BranchAction = if (in.action.len == 0)
                (if (in.name.len > 0) .create else .list)
            else switch (try parse_enum(BranchAction, arena, in.verb, "action", in.action)) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            switch (act) {
                .list => {
                    try argv.appendSlice(arena, &.{
                        "for-each-ref",
                        "--format=%(HEAD)%09%(refname:short)%09%(objectname:short)" ++
                            "%09%(upstream:short)%09%(refname)",
                    });
                    if (in.all) {
                        try argv.appendSlice(arena, &.{ "refs/heads", "refs/remotes" });
                    } else if (in.remotes) {
                        try argv.append(arena, "refs/remotes");
                    } else {
                        try argv.append(arena, "refs/heads");
                    }
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "branch.list",
                            .argv = argv.items,
                            .mutating = false,
                            .policy = pol,
                            .limit = limit,
                            .parse_mode = .branches,
                        },
                    };
                },
                .create => {
                    if (in.name.len == 0)
                        return .{
                            .err = "Error: git.branch: name is required for action=\"create\".\n" ++
                                "Next step: git.branch{action=\"create\", name=\"feature\"}",
                        };
                    if (try validate_name(arena, in.verb, "name", in.name)) |w|
                        return .{ .err = w };
                    try argv.append(arena, "branch");
                    if (in.force) try argv.append(arena, "-f");
                    try argv.append(arena, in.name);
                    if (in.start_point.len > 0) {
                        if (try validate_ref(arena, in.verb, "start_point", in.start_point)) |w|
                            return .{ .err = w };
                        try argv.append(arena, in.start_point);
                    }
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "branch.create",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
                .delete => {
                    if (in.name.len == 0)
                        return .{
                            .err = "Error: git.branch: name is required for action=\"delete\".\n" ++
                                "Next step: git.branch{action=\"delete\", name=\"old-branch\"}",
                        };
                    if (try validate_name(arena, in.verb, "name", in.name)) |w|
                        return .{ .err = w };
                    try argv.appendSlice(arena, &.{
                        "branch",
                        if (in.force) "-D" else "-d",
                        "--",
                        in.name,
                    });
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "branch.delete",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
                .rename => {
                    if (in.new_name.len == 0)
                        return .{
                            .err = "Error: git.branch: new_name is required " ++
                                "for action=\"rename\".\n" ++
                                "Next step: git.branch{action=\"rename\", name=\"old\", " ++
                                "new_name=\"new\"}",
                        };
                    if (try validate_name(arena, in.verb, "new_name", in.new_name)) |w|
                        return .{ .err = w };
                    try argv.appendSlice(arena, &.{ "branch", if (in.force) "-M" else "-m" });
                    if (in.name.len > 0) {
                        if (try validate_name(arena, in.verb, "name", in.name)) |w|
                            return .{ .err = w };
                        try argv.append(arena, in.name);
                    }
                    try argv.append(arena, in.new_name);
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "branch.rename",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
            }
        },

        .tag => {
            const act: TagAction = if (in.action.len == 0)
                (if (in.name.len > 0) .create else .list)
            else switch (try parse_enum(TagAction, arena, in.verb, "action", in.action)) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            switch (act) {
                .list => {
                    try argv.appendSlice(arena, &.{
                        "tag",
                        "--list",
                        "--sort=-creatordate",
                        "--format=%(refname:short)%09%(objectname:short)%09%(contents:subject)",
                    });
                    if (in.pattern.len > 0) {
                        if (try validate_ref(arena, in.verb, "pattern", in.pattern)) |w|
                            return .{ .err = w };
                        try argv.appendSlice(arena, &.{ "--", in.pattern });
                    }
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "tag.list",
                            .argv = argv.items,
                            .mutating = false,
                            .policy = pol,
                            .limit = limit,
                            .parse_mode = .tags,
                        },
                    };
                },
                .create => {
                    if (in.name.len == 0)
                        return .{
                            .err = "Error: git.tag: name is required for action=\"create\".\n" ++
                                "Next step: git.tag{action=\"create\", name=\"v1.0.0\"}",
                        };
                    if (try validate_name(arena, in.verb, "name", in.name)) |w|
                        return .{ .err = w };
                    try argv.append(arena, "tag");
                    if (in.force) try argv.append(arena, "-f");
                    if (in.message.len > 0) {
                        if (std.mem.findScalar(u8, in.message, 0) != null) {
                            return .{
                                .err = "Error: git.tag: message cannot contain NUL bytes.\n" ++
                                    "Next step: pass a valid tag message.",
                            };
                        }
                        try argv.appendSlice(arena, &.{ "-a", in.name, "-m", in.message });
                    } else {
                        try argv.append(arena, in.name);
                    }
                    if (in.target.len > 0) {
                        if (try validate_ref(arena, in.verb, "target", in.target)) |w|
                            return .{ .err = w };
                        try argv.append(arena, in.target);
                    }
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "tag.create",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
                .delete => {
                    if (in.name.len == 0)
                        return .{
                            .err = "Error: git.tag: name is required for action=\"delete\".\n" ++
                                "Next step: git.tag{action=\"delete\", name=\"v1.0.0\"}",
                        };
                    if (try validate_name(arena, in.verb, "name", in.name)) |w|
                        return .{ .err = w };
                    try argv.appendSlice(arena, &.{ "tag", "-d", "--", in.name });
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "tag.delete",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
            }
        },

        .stash => {
            // Without an action the verb lists: push-only fields there would be dropped silently.
            if (in.action.len == 0) {
                const push_field: ?[]const u8 = if (in.message.len > 0)
                    "message"
                else if (in.include_untracked)
                    "include_untracked"
                else if (in.keep_index)
                    "keep_index"
                else if (in.staged)
                    "staged"
                else if (in.paths.len > 0)
                    "paths"
                else
                    null;
                if (push_field) |field| return .{
                    .err = try arena.print(
                        "Error: git.stash: {s} needs action=\"push\"; with no action the " ++
                            "verb lists the stashes.\n" ++
                            "Next step: git.stash{{action=\"push\", {s}=...}}",
                        .{ field, field },
                    ),
                };
            }
            const act: StashAction = if (in.action.len == 0) .list else switch (try parse_enum(
                StashAction,
                arena,
                in.verb,
                "action",
                in.action,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            const limit: usize = @intCast(
                std.math.clamp(in.limit orelse LIST_LIMIT_DEFAULT, 1, LIST_LIMIT_MAX),
            );
            if (in.index) |idx| {
                if (idx < 0)
                    return .{ .err = "Error: git.stash: index must be >= 0.\nNext step: " ++
                        "git.stash{action=\"pop\", index=0}" };
            }
            const stash_ref: ?[]const u8 = if (in.index) |idx|
                try arena.print("stash@{{{d}}}", .{idx})
            else
                null;
            switch (act) {
                .list => {
                    try argv.appendSlice(arena, &.{ "stash", "list", "--format=%gd%x09%gs" });
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.list",
                            .argv = argv.items,
                            .mutating = false,
                            .policy = pol,
                            .limit = limit,
                            .parse_mode = .stashes,
                        },
                    };
                },
                .show => {
                    try argv.appendSlice(arena, &.{ "stash", "show", "-p", "--no-color" });
                    if (stash_ref) |r| try argv.append(arena, r);
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.show",
                            .argv = argv.items,
                            .mutating = false,
                            .policy = pol,
                            .parse_mode = .stash_show,
                        },
                    };
                },
                .push => {
                    try argv.appendSlice(arena, &.{ "stash", "push" });
                    if (in.include_untracked) try argv.append(arena, "--include-untracked");
                    if (in.keep_index) try argv.append(arena, "--keep-index");
                    if (in.staged) try argv.append(arena, "--staged");
                    if (in.message.len > 0) {
                        if (std.mem.findScalar(u8, in.message, 0) != null) {
                            return .{
                                .err = "Error: git.stash: message cannot contain NUL bytes.\n" ++
                                    "Next step: pass a valid stash message.",
                            };
                        }
                        try argv.appendSlice(arena, &.{ "-m", in.message });
                    }
                    if (in.paths.len > 0) {
                        try argv.append(arena, "--");
                        for (in.paths) |p| {
                            if (try path_flag_error(arena, in.verb, p)) |why|
                                return .{ .err = why };
                            if (try validate_path(arena, in.verb, p, true)) |why|
                                return .{ .err = why };
                            try argv.append(arena, p);
                        }
                    }
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.push",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
                .pop => {
                    try argv.appendSlice(arena, &.{ "stash", "pop" });
                    if (stash_ref) |r| try argv.append(arena, r);
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.pop",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                            .query_conflicts = true,
                        },
                    };
                },
                .apply => {
                    try argv.appendSlice(arena, &.{ "stash", "apply" });
                    if (stash_ref) |r| try argv.append(arena, r);
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.apply",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                            .query_conflicts = true,
                        },
                    };
                },
                .drop => {
                    try argv.appendSlice(arena, &.{ "stash", "drop" });
                    if (stash_ref) |r| try argv.append(arena, r);
                    return .{
                        .ok = .{
                            .verb = in.verb,
                            .action = "stash.drop",
                            .argv = argv.items,
                            .mutating = true,
                            .policy = pol,
                        },
                    };
                },
            }
        },

        .restore => {
            if (in.paths.len == 0) {
                return .{ .err = "Error: git.restore: paths is required.\nNext step: " ++
                    "git.restore{paths={\"src/main.zig\"}}" };
            }
            try argv.append(arena, "restore");
            if (in.staged) try argv.append(arena, "--staged");
            if (in.worktree) try argv.append(arena, "--worktree");
            if (in.source.len > 0) {
                if (try validate_ref(arena, in.verb, "source", in.source)) |w| return .{ .err = w };
                try argv.appendSlice(arena, &.{ "--source", in.source });
            }
            try argv.append(arena, "--");
            for (in.paths) |p| {
                if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                if (try validate_path(arena, in.verb, p, true)) |why| return .{ .err = why };
                try argv.append(arena, p);
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "restore",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .hint_paths = in.paths,
                },
            };
        },

        .reset => {
            const mode: ResetMode = if (in.mode.len == 0) .mixed else switch (try parse_enum(
                ResetMode,
                arena,
                in.verb,
                "mode",
                in.mode,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            if (in.paths.len > 0 and in.mode.len > 0 and mode != .mixed) {
                return .{ .err = "Error: git.reset: paths cannot be combined with " ++
                    "mode (only mixed path reset is valid).\nNext step: " ++
                    "git.reset{paths={\"src/main.zig\"}} or git.restore{staged=true," ++
                    " paths={\"src/main.zig\"}}" };
            }
            try argv.append(arena, "reset");
            if (in.paths.len == 0) {
                try argv.append(arena, switch (mode) {
                    .soft => "--soft",
                    .mixed => "--mixed",
                    .hard => "--hard",
                    .merge => "--merge",
                    .keep => "--keep",
                });
            }
            if (in.ref.len > 0) {
                if (try validate_ref(arena, in.verb, "ref", in.ref)) |w| return .{ .err = w };
                try argv.append(arena, in.ref);
            }
            if (in.paths.len > 0) {
                try argv.append(arena, "--");
                for (in.paths) |p| {
                    if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                    if (try validate_path(arena, in.verb, p, true)) |why| return .{ .err = why };
                    try argv.append(arena, p);
                }
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = try arena.print("reset.{s}", .{@tagName(mode)}),
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
                .query_head = in.paths.len == 0,
                .hint_paths = in.paths,
            } };
        },

        .fetch => {
            try argv.append(arena, "fetch");
            if (in.prune) try argv.append(arena, "--prune");
            if (in.tags_flag) try argv.append(arena, "--tags");
            if (in.all) {
                try argv.append(arena, "--all");
            } else if (in.remote.len > 0) {
                if (try validate_name(arena, in.verb, "remote", in.remote)) |w|
                    return .{ .err = w };
                try argv.append(arena, in.remote);
                if (in.refspec.len > 0) {
                    if (try validate_refspec(arena, in.verb, in.refspec)) |w| return .{ .err = w };
                    try argv.append(arena, in.refspec);
                }
            } else if (in.refspec.len > 0) {
                return .{ .err = "Error: git.fetch: refspec requires remote.\nNext " ++
                    "step: git.fetch{remote=\"origin\", refspec=\"main\"}" };
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "fetch",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                },
            };
        },

        .pull => {
            try argv.append(arena, "pull");
            if (in.rebase_flag) try argv.append(arena, "--rebase");
            if (in.ff_only) try argv.append(arena, "--ff-only");
            if (in.remote.len > 0) {
                if (try validate_name(arena, in.verb, "remote", in.remote)) |w|
                    return .{ .err = w };
                try argv.append(arena, in.remote);
                if (in.branch.len > 0) {
                    if (try validate_name(arena, in.verb, "branch", in.branch)) |w|
                        return .{ .err = w };
                    try argv.append(arena, in.branch);
                }
            } else if (in.branch.len > 0) {
                return .{ .err = "Error: git.pull: branch requires remote.\nNext " ++
                    "step: git.pull{remote=\"origin\", branch=\"main\"}" };
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = "pull",
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
                .query_head = true,
                .query_conflicts = true,
            } };
        },

        .push => {
            const mode: PushMode = if (in.mode.len == 0) .normal else switch (try parse_enum(
                PushMode,
                arena,
                in.verb,
                "mode",
                in.mode,
            )) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try argv.append(arena, "push");
            switch (mode) {
                .normal => {},
                .force_with_lease => try argv.append(arena, "--force-with-lease"),
                .tags => try argv.append(arena, "--tags"),
                .delete => try argv.append(arena, "--delete"),
            }
            if (in.set_upstream) try argv.append(arena, "--set-upstream");
            if (in.remote.len > 0) {
                if (try validate_name(arena, in.verb, "remote", in.remote)) |w|
                    return .{ .err = w };
                try argv.append(arena, in.remote);
                if (in.refspec.len > 0) {
                    if (try validate_refspec(arena, in.verb, in.refspec)) |w| return .{ .err = w };
                    try argv.append(arena, in.refspec);
                } else if (mode == .delete) {
                    return .{ .err = "Error: git.push: mode=\"delete\" requires refspec.\n" ++
                        "Next step: git.push{remote=\"origin\", mode=\"delete\"," ++
                        " refspec=\"old-branch\"}" };
                }
            } else if (in.refspec.len > 0 or mode == .delete) {
                return .{ .err = "Error: git.push: remote is required when refspec " ++
                    "or mode=\"delete\" is set.\nNext step: git.push{remote=\"origin\"," ++
                    " refspec=\"main\"}" };
            }
            return .{ .ok = .{
                .verb = in.verb,
                .action = try arena.print("push.{s}", .{@tagName(mode)}),
                .argv = argv.items,
                .mutating = true,
                .policy = pol,
            } };
        },

        .rm => {
            if (in.paths.len == 0) {
                return .{ .err = "Error: git.rm: paths is required.\nNext step: " ++
                    "git.rm{paths={\"old.txt\"}}" };
            }
            try argv.append(arena, "rm");
            if (in.cached) try argv.append(arena, "--cached");
            if (in.recursive) try argv.append(arena, "-r");
            if (in.force) try argv.append(arena, "-f");
            try argv.append(arena, "--");
            for (in.paths) |p| {
                if (try path_flag_error(arena, in.verb, p)) |why| return .{ .err = why };
                if (try validate_path(arena, in.verb, p, true)) |why| return .{ .err = why };
                try argv.append(arena, p);
            }
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "rm",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .hint_paths = in.paths,
                },
            };
        },

        .mv => {
            if (in.source.len == 0 or in.destination.len == 0) {
                return .{ .err = "Error: git.mv: source and destination are required.\n" ++
                    "Next step: git.mv{source=\"old.txt\", destination=\"new.txt\"}" };
            }
            if (try validate_path(arena, in.verb, in.source, true)) |why| return .{ .err = why };
            if (try validate_path(arena, in.verb, in.destination, true)) |why|
                return .{ .err = why };
            try argv.append(arena, "mv");
            if (in.force) try argv.append(arena, "-f");
            try argv.appendSlice(arena, &.{ "--", in.source, in.destination });
            const pair = try arena.dupe([]const u8, &.{ in.source, in.destination });
            return .{
                .ok = .{
                    .verb = in.verb,
                    .action = "mv",
                    .argv = argv.items,
                    .mutating = true,
                    .policy = pol,
                    .hint_paths = pair,
                },
            };
        },
    }
}

const WORKTREE_STASH_REFUSAL =
    "Error: git.stash: mutating stash operations are refused in a linked git worktree " ++
    "because refs/stash is shared across all worktrees and can cause cross-worktree " ++
    "stash pops.\n" ++
    "Next step: commit to a temporary branch, use git{\"stash\", \"list\"} / " ++
    "git{\"stash\", \"show\"}, or run stash from the main worktree.";

/// Returns true when `dir` resides inside a linked git worktree (its nearest `.git` entry is a
/// regular file pointing to `gitdir: .../worktrees/...`). Returns false for the main worktree
/// (`.git` is a directory), submodules (`.../modules/...`), or paths outside a git checkout.
fn is_linked_worktree(io: Io, dir: []const u8) bool {
    if (dir.len == 0) return false;
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = Io.Dir.cwd().realPathFile(io, dir, &real_buf) catch return false;
    var cur: []const u8 = real_buf[0..real_len];
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var content_buf: [4096]u8 = undefined;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        const dot_git = std.fmt.bufPrint(&path_buf, "{s}/.git", .{
            std.mem.trimEnd(u8, cur, "/\\"),
        }) catch return false;
        const st = Io.Dir.cwd().statFile(io, dot_git, .{}) catch {
            const parent = std.fs.path.dirname(cur) orelse return false;
            if (std.mem.eql(u8, parent, cur)) return false;
            cur = parent;
            continue;
        };
        if (st.kind == .directory) return false;
        if (st.kind != .file) return false;
        const f = Io.Dir.cwd().openFile(io, dot_git, .{}) catch return false;
        defer f.close(io);
        var reader = f.reader(io, &.{});
        const n = reader.interface.readSliceShort(&content_buf) catch return false;
        const text = std.mem.trim(u8, content_buf[0..n], " \t\r\n");
        if (!std.mem.startsWith(u8, text, "gitdir:")) return false;
        const target = std.mem.trim(u8, text["gitdir:".len..], " \t");
        return std.mem.find(u8, target, "/worktrees/") != null or
            std.mem.find(u8, target, "\\worktrees\\") != null;
    }
    return false;
}

/// Executes a validated `Plan` directly via `git/run.zig` (no shell) and parses its structured
/// result.
pub fn execute(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    plan: Plan,
    in: Input,
) Allocator.Error!OpResult {
    if (plan.verb == .stash and plan.mutating and is_linked_worktree(io, dir)) {
        return .{
            .ok = false,
            .exit = -1,
            .action = plan.action,
            .stderr = WORKTREE_STASH_REFUSAL,
            .text = WORKTREE_STASH_REFUSAL,
        };
    }
    const timeout_ms: i64 = if (plan.verb.is_network())
        git_run.NETWORK_TIMEOUT_MS
    else
        git_run.TIMEOUT_MS;
    const cap = try git_run.run_captured(
        arena,
        io,
        env,
        dir,
        plan.argv,
        OUTPUT_BYTES_MAX,
        timeout_ms,
    );
    var res: OpResult = .{
        .ok = cap.success,
        .exit = cap.code,
        .action = plan.action,
        .stdout = cap.stdout,
        .stderr = cap.stderr,
        .changed = plan.hint_paths,
    };

    if (cap.truncated) {
        res.ok = false;
        res.text = try arena.print(
            "git.{s}: output exceeded {d} KiB limit",
            .{ plan.verb.name(), OUTPUT_BYTES_MAX >> 10 },
        );
        return res;
    }

    if (cap.success and plan.raw) {
        res.stdout = try clean_output(arena, cap.stdout);
        res.text = (try capped_lines(
            arena,
            std.mem.trimEnd(u8, res.stdout, "\n"),
            RAW_TEXT_LINES_MAX,
        )).text;
        return res;
    }

    if (cap.success) {
        try populate_success(arena, io, env, dir, plan, in, &res);
    } else {
        if (plan.query_conflicts) {
            res.conflicts = try query_conflicts(arena, io, env, dir);
        }
        res.text = try format_failure_text(arena, plan, &res);
    }
    return res;
}

/// A stat-only diff of at most this many changed lines, in at most this many files, carries
/// its patch: the next call would ask for it, and a round trip costs more than these lines.
pub const AUTO_PATCH_LINES_MAX: i64 = 60;
pub const AUTO_PATCH_FILES_MAX: i64 = 8;

/// Adds the patch of a small stat-only diff to `res.text`. The stat stays the answer when
/// the diff is not small or the second read fails.
fn attach_small_patch(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    plan: Plan,
    res: *OpResult,
) Allocator.Error!void {
    if (plan.patch_argv.len == 0) return;
    const files = res.files_count orelse return;
    if (files == 0 or files > AUTO_PATCH_FILES_MAX) return;
    if ((res.add_lines orelse 0) + (res.del_lines orelse 0) > AUTO_PATCH_LINES_MAX) return;
    const cap = try git_run.run_captured(
        arena,
        io,
        env,
        dir,
        plan.patch_argv,
        OUTPUT_BYTES_MAX,
        git_run.TIMEOUT_MS,
    );
    if (!cap.success or cap.truncated) return;
    var with_patch = res.*;
    with_patch.stdout = cap.stdout;
    try parse_diff(arena, true, false, false, &with_patch);
    res.text = with_patch.text;
}
fn populate_success(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    plan: Plan,
    in: Input,
    res: *OpResult,
) Allocator.Error!void {
    switch (plan.verb) {
        .status => try parse_status(arena, res),
        .diff => {
            const listing = (in.names_only or in.name_status) and !in.hunks;
            try parse_diff(arena, in.hunks, listing, in.stat, res);
            if (plan.patch_argv.len > 0) try attach_small_patch(arena, io, env, dir, plan, res);
        },
        .log => try parse_log(arena, plan.limit, res),
        .show => try parse_show(arena, plan.from_line, in, res),
        .blame => try parse_blame(arena, in.blame_path(), res),
        .rev_parse => {
            const val = trimmed(res.stdout);
            res.sha = val;
            res.ref = if (in.ref.len > 0) in.ref else if (in.top_level) "top_level" else "HEAD";
            res.text = val;
        },
        .branches => try parse_branches(arena, plan.limit, res),
        .tags => try parse_tags(arena, plan.limit, res),
        .stashes => try parse_stashes(arena, plan.limit, res),
        .branch => switch (plan.parse_mode) {
            .branches => try parse_branches(arena, plan.limit, res),
            else => {
                res.branch = if (in.new_name.len > 0) in.new_name else in.name;
                res.text = try format_mutation_text(arena, plan, res);
            },
        },
        .tag => switch (plan.parse_mode) {
            .tags => try parse_tags(arena, plan.limit, res),
            else => {
                res.ref = in.name;
                res.text = try format_mutation_text(arena, plan, res);
            },
        },
        .stash => switch (plan.parse_mode) {
            .stashes => try parse_stashes(arena, plan.limit, res),
            .stash_show => res.text = trimmed(res.stdout),
            else => res.text = try format_mutation_text(arena, plan, res),
        },
        else => {
            if (plan.query_head) {
                const head = try query_head_info(arena, io, env, dir);
                res.sha = head.sha;
                res.branch = head.branch;
            }
            if (plan.verb == .commit and res.changed.len == 0) {
                res.changed = try query_commit_files(arena, io, env, dir);
            }
            res.text = try format_mutation_text(arena, plan, res);
        },
    }
}

fn query_head_info(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
) Allocator.Error!struct { sha: ?[]const u8 = null, branch: ?[]const u8 = null } {
    const sha_r = try git_run.run(arena, io, env, dir, &.{ "rev-parse", "--short", "HEAD" }, 128);
    const br_r = try git_run.run(arena, io, env, dir, &.{
        "rev-parse",
        "--abbrev-ref",
        "HEAD",
    }, 256);
    return .{
        .sha = if (sha_r.success) trimmed(sha_r.output) else null,
        .branch = if (br_r.success) trimmed(br_r.output) else null,
    };
}

fn query_commit_files(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
) Allocator.Error![]const []const u8 {
    const r = try git_run.run(arena, io, env, dir, &.{
        "diff-tree", "--no-commit-id", "--name-only", "-r", "--root", "HEAD",
    }, 64 * 1024);
    if (!r.success) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, r.output, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimEnd(u8, line, "\r");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

fn query_conflicts(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
) Allocator.Error![]const []const u8 {
    const r = try git_run.run(arena, io, env, dir, &.{
        "diff",
        "--name-only",
        "--diff-filter=U",
    }, 64 * 1024);
    if (!r.success) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, r.output, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimEnd(u8, line, "\r");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

fn parse_status(arena: Allocator, res: *OpResult) Allocator.Error!void {
    var branch: []const u8 = "";
    var head: []const u8 = "";
    var upstream: []const u8 = "";
    var ahead: ?i64 = null;
    var behind: ?i64 = null;
    var items: std.ArrayList(StatusItem) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 2) continue;
        switch (line[0]) {
            '#' => {
                const key, const val = std.mem.cutScalar(u8, line[2..], ' ') orelse
                    .{ line[2..], "" };
                const Key = enum {
                    @"branch.oid",
                    @"branch.head",
                    @"branch.upstream",
                    @"branch.ab",
                };
                const k = std.meta.stringToEnum(Key, key) orelse continue;
                switch (k) {
                    .@"branch.oid" => if (!std.mem.eql(u8, val, "(initial)")) {
                        head = val[0..@min(val.len, 7)];
                    },
                    .@"branch.head" => branch = val,
                    .@"branch.upstream" => upstream = val,
                    .@"branch.ab" => {
                        const a, const b = std.mem.cutScalar(u8, val, ' ') orelse .{ val, "" };
                        ahead = parse_int(if (std.mem.startsWith(u8, a, "+")) a[1..] else a);
                        behind = parse_int(if (std.mem.startsWith(u8, b, "-")) b[1..] else b);
                    },
                }
            },
            '?' => try items.append(arena, .{ .code = "??", .path = line[2..] }),
            '1', '2', 'u' => {
                const n: usize = if (line[0] == '1') 9 else if (line[0] == '2') 10 else 11;
                var fields: [11][]const u8 = undefined;
                var count: usize = 0;
                var rest = line;
                while (count < n - 1) : (count += 1) {
                    const f, rest = std.mem.cutScalar(u8, rest, ' ') orelse break;
                    fields[count] = f;
                }
                if (count < n - 1) continue;
                fields[n - 1] = rest;
                const xy = try arena.dupe(u8, fields[1]);
                for (xy) |*c| if (c.* == '.') {
                    c.* = ' ';
                };
                const path = if (line[0] == '2') blk: {
                    const a, const b = std.mem.cutScalar(u8, fields[9], '\t') orelse
                        break :blk fields[9];
                    break :blk try arena.print("{s} -> {s}", .{ b, a });
                } else fields[n - 1];
                try items.append(arena, .{ .code = xy, .path = path });
            },
            else => {},
        }
    }
    res.branch = if (branch.len > 0) branch else null;
    res.sha = if (head.len > 0) head else null;
    res.upstream = if (upstream.len > 0) upstream else null;
    res.ahead = ahead;
    res.behind = behind;
    res.clean = items.items.len == 0;
    res.items = .{ .status = items.items };

    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "{s} @ {s}", .{
        if (branch.len > 0) branch else "(detached)",
        if (head.len > 0) head else "(no commits)",
    });
    if (upstream.len > 0 and ahead != null and behind != null) {
        try buf.print(
            arena,
            ", upstream {s}: {d} ahead, {d} behind",
            .{ upstream, ahead.?, behind.? },
        );
    }
    try buf.print(arena, "\nstatus: {d}", .{items.items.len});
    for (items.items, 0..) |it, i| {
        if (i >= 40) {
            try buf.print(arena, " ... {d} more", .{items.items.len - i});
            break;
        }
        try buf.print(arena, "{s}{s} {s}", .{ if (i == 0) ": " else ", ", it.code, it.path });
    }
    res.text = buf.items;
}

fn parse_diff(
    arena: Allocator,
    with_hunks: bool,
    names_only: bool,
    stat_only: bool,
    res: *OpResult,
) Allocator.Error!void {
    if (names_only) {
        var items: std.ArrayList(DiffItem) = .empty;
        var buf: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            // A --name-status row is STATUS<tab>PATH (a rename: STATUS<tab>OLD<tab>NEW): the
            // text keeps the row, the item's path is its last field.
            const path = if (std.mem.findScalarLast(u8, line, '\t')) |tab|
                line[tab + 1 ..]
            else
                line;
            if (items.items.len > 0) try buf.append(arena, '\n');
            try buf.appendSlice(arena, line);
            try items.append(arena, .{ .path = path });
        }
        res.files_count = @intCast(items.items.len);
        res.items = .{ .diff = items.items };
        res.text = buf.items;
        return;
    }
    var ns = res.stdout;
    var patch: []const u8 = "";
    if (with_hunks) {
        if (std.mem.find(u8, ns, "\ndiff --git ")) |idx| {
            patch = ns[idx + 1 ..];
            ns = ns[0..idx];
        } else if (std.mem.startsWith(u8, ns, "diff --git ")) {
            patch = ns;
            ns = "";
        }
    }
    var items: std.ArrayList(DiffItem) = .empty;
    var adds: i64 = 0;
    var dels: i64 = 0;
    var lines = std.mem.splitScalar(u8, ns, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const a, const rest = std.mem.cutScalar(u8, line, '\t') orelse continue;
        const d, const path = std.mem.cutScalar(u8, rest, '\t') orelse continue;
        const binary = std.mem.eql(u8, a, "-");
        const add = parse_int(a);
        const del = parse_int(d);
        adds += add;
        dels += del;
        try items.append(arena, .{ .path = path, .add = add, .del = del, .binary = binary });
    }
    res.files_count = @intCast(items.items.len);
    res.add_lines = adds;
    res.del_lines = dels;
    res.items = .{ .diff = items.items };

    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "{s}: {d} file{s}, +{d} -{d}", .{
        res.action,
        items.items.len,
        if (items.items.len == 1) "" else "s",
        adds,
        dels,
    });
    for (items.items, 0..) |it, i| {
        if (i >= 40) {
            try buf.print(arena, " ... {d} more", .{items.items.len - i});
            break;
        }
        const sep = if (i == 0) ": " else ", ";
        if (it.binary) {
            try buf.print(arena, "{s}{s} (binary)", .{ sep, it.path });
        } else {
            try buf.print(arena, "{s}{s} +{d} -{d}", .{ sep, it.path, it.add, it.del });
        }
    }
    if (with_hunks and patch.len > 0) {
        try buf.append(arena, '\n');
        const cap = @min(patch.len, 64 * 1024);
        try buf.appendSlice(arena, std.mem.trimEnd(u8, patch[0..cap], "\n"));
    } else if (!with_hunks and !stat_only and items.items.len > 0) {
        try buf.appendSlice(arena, "\n(stat only; pass hunks=true for patch)");
    }
    res.text = buf.items;
}

/// The most file lines of one commit that the text of git.log shows.
const LOG_FILE_LINES_MAX = 40;

fn parse_log(arena: Allocator, limit: usize, res: *OpResult) Allocator.Error!void {
    var commits: std.ArrayList(CommitItem) = .empty;
    var more = false;
    var records = std.mem.splitScalar(u8, res.stdout, 1);
    while (records.next()) |rec| {
        if (rec.len == 0) continue;
        var lines = std.mem.splitScalar(u8, trimmed(rec), '\n');
        const first = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
        if (first.len == 0) continue;
        const hash, const subject = std.mem.cutScalar(u8, first, '\t') orelse .{ first, "" };
        var files: std.ArrayList([]const u8) = .empty;
        while (lines.next()) |l| {
            const t = std.mem.trimEnd(u8, l, "\r");
            if (t.len > 0) try files.append(arena, t);
        }
        if (commits.items.len == limit) {
            more = true;
            break;
        }
        try commits.append(arena, .{ .hash = hash, .subject = subject, .files = files.items });
    }
    res.more = more;
    res.items = .{ .commits = commits.items };

    var buf: std.ArrayList(u8) = .empty;
    for (commits.items, 0..) |c, i| {
        if (i > 0) try buf.append(arena, '\n');
        try buf.print(arena, "{s} {s}", .{ c.hash, c.subject });
        // files=true and stat=true: the file lines of the commit, under its line.
        for (c.files, 0..) |file, shown| {
            if (shown == LOG_FILE_LINES_MAX) {
                try buf.print(arena, "\n  ... {d} more", .{c.files.len - shown});
                break;
            }
            try buf.print(arena, "\n  {s}", .{std.mem.trimStart(u8, file, " \t")});
        }
    }
    if (more) try buf.print(arena, "\n(showing {d}, more available)", .{commits.items.len});
    res.text = buf.items;
}

fn parse_show(arena: Allocator, from_line: i64, in: Input, res: *OpResult) Allocator.Error!void {
    if (in.rev.len > 0) res.rev = in.rev;
    if (in.path.len > 0) res.path = in.path;
    const start: usize = @intCast(@max(1, from_line) - 1);
    var buf: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    var idx: usize = 0;
    var shown: usize = 0;
    var more = false;
    while (lines.next()) |raw| : (idx += 1) {
        if (idx < start) continue;
        if (shown >= SHOW_LINES_MAX) {
            more = true;
            break;
        }
        if (shown > 0) try buf.append(arena, '\n');
        try buf.appendSlice(arena, std.mem.trimEnd(u8, raw, "\r"));
        shown += 1;
    }
    // The text after a last newline is no line.
    const total = std.mem.count(u8, res.stdout, "\n") +
        @intFromBool(!std.mem.endsWith(u8, res.stdout, "\n"));
    if (more and idx < total) try buf.print(
        arena,
        "\n(lines {d}-{d} of {d}; pass from={d} for the next lines)",
        .{ start + 1, start + shown, total, start + shown + 1 },
    );
    res.text = buf.items;
}

fn parse_blame(arena: Allocator, path: []const u8, res: *OpResult) Allocator.Error!void {
    res.path = path;
    var items: std.ArrayList(BlameItem) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    var cur_sha: []const u8 = "";
    var cur_line: i64 = 0;
    var cur_author: []const u8 = "";
    var cur_date: []const u8 = "";
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == '\t') {
            try items.append(arena, .{
                .line = cur_line,
                .last = cur_line,
                .commit = cur_sha,
                .author = cur_author,
                .date = cur_date,
                .text = line[1..],
            });
            continue;
        }
        if (std.mem.startsWith(u8, line, "author ")) {
            cur_author = line["author ".len..];
        } else if (std.mem.startsWith(u8, line, "author-time ")) {
            cur_date = line["author-time ".len..];
        } else if (line.len >= 40 and is_hex_prefix(line[0..40])) {
            cur_sha = line[0..7];
            var parts = std.mem.tokenizeScalar(u8, line, ' ');
            _ = parts.next(); // sha
            _ = parts.next(); // orig line
            if (parts.next()) |final_line| cur_line = parse_int(final_line);
        }
    }
    res.items = .{ .blame = items.items };
    var buf: std.ArrayList(u8) = .empty;
    for (items.items, 0..) |it, i| {
        if (i > 0) try buf.append(arena, '\n');
        try buf.print(arena, "{d} {s} {s}: {s}", .{ it.line, it.commit, it.author, it.text });
    }
    res.text = buf.items;
}

fn parse_branches(arena: Allocator, limit: usize, res: *OpResult) Allocator.Error!void {
    var items: std.ArrayList(BranchItem) = .empty;
    var current: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        if (items.items.len >= limit) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var parts = std.mem.splitScalar(u8, line, '\t');
        const head_mark = parts.next() orelse continue;
        const name = parts.next() orelse continue;
        const sha = parts.next() orelse "";
        const upstream = parts.next() orelse "";
        const full_ref = parts.next() orelse "";
        const is_cur = std.mem.eql(u8, head_mark, "*");
        if (is_cur) current = name;
        try items.append(arena, .{
            .name = name,
            .sha = sha,
            .current = is_cur,
            .upstream = upstream,
            .remote = std.mem.startsWith(u8, full_ref, "refs/remotes/"),
        });
    }
    res.current = current;
    res.branch = current;
    res.items = .{ .branches = items.items };

    var buf: std.ArrayList(u8) = .empty;
    for (items.items, 0..) |b, i| {
        if (i > 0) try buf.append(arena, '\n');
        try buf.print(arena, "{s} {s} {s}", .{ if (b.current) "*" else " ", b.name, b.sha });
        if (b.upstream.len > 0) try buf.print(arena, " [{s}]", .{b.upstream});
    }
    res.text = buf.items;
}

fn parse_tags(arena: Allocator, limit: usize, res: *OpResult) Allocator.Error!void {
    var items: std.ArrayList(TagItem) = .empty;
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        if (items.items.len >= limit) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var parts = std.mem.splitScalar(u8, line, '\t');
        const name = parts.next() orelse continue;
        const sha = parts.next() orelse "";
        const subject = parts.next() orelse "";
        try items.append(arena, .{ .name = name, .sha = sha, .subject = subject });
    }
    res.items = .{ .tags = items.items };

    var buf: std.ArrayList(u8) = .empty;
    for (items.items, 0..) |t, i| {
        if (i > 0) try buf.append(arena, '\n');
        if (t.subject.len > 0) {
            try buf.print(arena, "{s} {s} {s}", .{ t.name, t.sha, t.subject });
        } else {
            try buf.print(arena, "{s} {s}", .{ t.name, t.sha });
        }
    }
    res.text = buf.items;
}

fn parse_stashes(arena: Allocator, limit: usize, res: *OpResult) Allocator.Error!void {
    var items: std.ArrayList(StashItem) = .empty;
    var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
    var idx: i64 = 0;
    while (lines.next()) |raw| : (idx += 1) {
        if (items.items.len >= limit) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const ref, const subject = std.mem.cutScalar(u8, line, '\t') orelse .{ line, "" };
        try items.append(arena, .{ .ref = ref, .index = idx, .subject = subject });
    }
    res.items = .{ .stashes = items.items };

    var buf: std.ArrayList(u8) = .empty;
    for (items.items, 0..) |s, i| {
        if (i > 0) try buf.append(arena, '\n');
        try buf.print(arena, "{s}: {s}", .{ s.ref, s.subject });
    }
    res.text = buf.items;
}

fn format_mutation_text(
    arena: Allocator,
    plan: Plan,
    res: *const OpResult,
) Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "git.{s}: ok", .{plan.action});
    if (res.branch) |b| try buf.print(arena, " ({s}", .{b});
    if (res.sha) |s| {
        if (res.branch != null) {
            try buf.print(arena, " @ {s})", .{s});
        } else {
            try buf.print(arena, " @ {s}", .{s});
        }
    } else if (res.branch != null) {
        try buf.append(arena, ')');
    }
    if (res.changed.len > 0) {
        try buf.print(
            arena,
            " [{d} file{s}]",
            .{ res.changed.len, if (res.changed.len == 1) "" else "s" },
        );
    }
    const detail = if (trimmed(res.stdout).len > 0) trimmed(res.stdout) else trimmed(res.stderr);
    if (detail.len > 0) {
        const cap = @min(detail.len, 2048);
        try buf.print(arena, "\n{s}", .{detail[0..cap]});
    }
    return buf.items;
}

fn format_failure_text(
    arena: Allocator,
    plan: Plan,
    res: *const OpResult,
) Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(arena, "git.{s} failed (exit {d})", .{ plan.action, res.exit });
    if (res.conflicts.len > 0) {
        try buf.print(
            arena,
            ": {d} conflict{s} (",
            .{ res.conflicts.len, if (res.conflicts.len == 1) "" else "s" },
        );
        for (res.conflicts, 0..) |c, i| {
            if (i > 0) try buf.appendSlice(arena, ", ");
            try buf.appendSlice(arena, c);
        }
        try buf.append(arena, ')');
    }
    const detail = if (trimmed(res.stderr).len > 0) trimmed(res.stderr) else trimmed(res.stdout);
    if (detail.len > 0) {
        const cap = @min(detail.len, 2048);
        try buf.print(arena, "\n{s}", .{detail[0..cap]});
    }
    return buf.items;
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn parse_int(s: []const u8) i64 {
    return std.fmt.parseInt(i64, s, 10) catch 0;
}

fn is_hex_prefix(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

// The unified call `git{args={...}, dir?}`: the argv goes to git as given, after a check of the
// flags and a risk class for the policy gate.

/// The most items one `args` list carries.
pub const ARGS_MAX: usize = 256;
/// The most lines of output the `text` of a raw result carries; `stdout` keeps every line.
pub const RAW_TEXT_LINES_MAX: usize = 400;

/// What a git call can do, from the least to the most harm.
pub const RiskClass = enum { read_only, mutating, network, destructive };

/// The git subcommands with a known risk. A name outside this set is `other`, gated as a write.
pub const Subcommand = enum {
    status,
    diff,
    log,
    show,
    blame,
    @"rev-parse",
    @"rev-list",
    @"ls-files",
    @"ls-tree",
    @"merge-base",
    describe,
    shortlog,
    grep,
    @"cat-file",
    @"for-each-ref",
    @"show-ref",
    @"name-rev",
    @"diff-tree",
    whatchanged,
    @"count-objects",
    @"check-ignore",
    @"check-attr",
    @"range-diff",
    cherry,
    @"show-branch",
    @"verify-commit",
    @"verify-tag",
    version,
    // Read or write by their flags and first word.
    branch,
    tag,
    stash,
    remote,
    reflog,
    worktree,
    config,
    clean,
    // Write.
    add,
    commit,
    merge,
    rebase,
    @"cherry-pick",
    revert,
    @"switch",
    checkout,
    restore,
    reset,
    rm,
    mv,
    init,
    apply,
    am,
    notes,
    // Network.
    fetch,
    pull,
    push,
    clone,
    @"ls-remote",
    /// Not a name of this set (also a git alias, which can run a program).
    other,
};

/// The risk of one `args` list and its actions for the policy gate.
pub const ArgsPolicy = struct {
    subcommand: Subcommand,
    /// `args[0]` as given.
    name: []const u8,
    risk: RiskClass,
    mutates: bool,
    network: bool,
    /// The same actions and hard lock as `classify_policy` gives the typed verb.
    policy: PolicySpec,

    /// True when the call can change the repository, the work tree or a remote.
    pub fn might_mutate(policy: ArgsPolicy) bool {
        return policy.mutates;
    }

    /// True when the call contacts a remote.
    pub fn is_network(policy: ArgsPolicy) bool {
        return policy.network;
    }

    /// True when the call can lose work or history.
    pub fn is_destructive(policy: ArgsPolicy) bool {
        return policy.risk == .destructive;
    }
};

/// The class of an `args` list, or the text of the refusal.
pub const ArgsClass = union(enum) {
    ok: ArgsPolicy,
    err: []const u8,
};

/// Why a flag never goes to git.
pub const BlockedFlag = enum {
    /// `-C`: the folder is the `dir` field.
    chdir,
    /// Sets git config for one run (a config key can name a program).
    config,
    /// Points git at another repository or work tree.
    repository,
    /// Names or allows a program that git runs.
    program,
    /// Reads or writes a file outside the repository.
    outside_file,

    fn reason(blocked: BlockedFlag) []const u8 {
        return switch (blocked) {
            .chdir => "the folder is the dir field",
            .config => "it sets git config for one run",
            .repository => "it points git at another repository or work tree",
            .program => "it makes git run a program",
            .outside_file => "it reads or writes a file outside the repository",
        };
    }
};

const BLOCKED_FLAGS = std.StaticStringMap(BlockedFlag).initComptime(.{
    .{ "-C", .chdir },
    .{ "-c", .config },
    .{ "--config-env", .config },
    .{ "--git-dir", .repository },
    .{ "--work-tree", .repository },
    .{ "--separate-git-dir", .repository },
    .{ "--exec-path", .program },
    .{ "--upload-pack", .program },
    .{ "--receive-pack", .program },
    .{ "--exec", .program },
    .{ "--ext-diff", .program },
    .{ "--textconv", .program },
    .{ "--open-files-in-pager", .program },
    .{ "--output", .outside_file },
    .{ "--no-index", .outside_file },
});

/// The long options whose whole name starts the name of a blocked flag and is not that flag
/// (`--text` is not `--textconv`): git takes the exact name first.
const BLOCKED_PREFIX_EXEMPT = std.StaticStringMap(void).initComptime(.{
    .{ "--text", {} },
});

/// The name of a long option (`--name` or `--name=value`), or null for any other item.
fn long_name(arg: []const u8) ?[]const u8 {
    if (arg.len < 3 or arg[0] != '-' or arg[1] != '-') return null;
    return if (std.mem.cutScalar(u8, arg, '=')) |parts| parts[0] else arg;
}

/// True when git can read the long option `name` as `canonical`: git takes a unique prefix of
/// a long option name (`--har` is `--hard`). A prefix that is not unique counts too.
fn long_matches(name: []const u8, canonical: []const u8) bool {
    if (canonical.len < 3 or canonical[1] != '-') return false;
    return name.len >= 3 and std.mem.startsWith(u8, canonical, name);
}

/// True when `arg` is a short flag or a group of short flags that holds `letter`. A letter of
/// an attached value counts: the caller refuses on it.
fn short_has(arg: []const u8, letter: u8) bool {
    if (arg.len < 2 or arg[0] != '-' or arg[1] == '-') return false;
    return std.mem.findScalar(u8, arg[1..], letter) != null;
}

/// The block on `arg` (`--name`, `--name=value` or a prefix of the name), or null. For the
/// items before `--` only.
pub fn blocked_flag(arg: []const u8) ?BlockedFlag {
    if (arg.len < 2 or arg[0] != '-') return null;
    const name = long_name(arg) orelse return BLOCKED_FLAGS.get(arg);
    if (BLOCKED_FLAGS.get(name)) |blocked| return blocked;
    if (BLOCKED_PREFIX_EXEMPT.has(name)) return null;
    for (BLOCKED_FLAGS.keys(), BLOCKED_FLAGS.values()) |canonical, blocked| {
        if (long_matches(name, canonical)) return blocked;
    }
    return null;
}

/// True when `arg` names a file by an absolute path or through a `..` folder: such a path can
/// be outside the repository. A revision range (`main..topic`) is not a `..` folder.
fn is_outside_path(arg: []const u8) bool {
    if (arg.len == 0) return false;
    if (arg[0] == '/' or arg[0] == '\\') return true;
    if (arg.len >= 3 and std.ascii.isAlphabetic(arg[0]) and arg[1] == ':') {
        if (arg[2] == '/' or arg[2] == '\\') return true;
    }
    var parts = std.mem.tokenizeAny(u8, arg, "/\\");
    while (parts.next()) |part| {
        if (part.len == 2 and part[0] == '.' and part[1] == '.') return true;
    }
    return false;
}

/// The refusal of the flags and paths that only one subcommand has, or null. `flags` are the
/// items between the subcommand and `--`.
fn subcommand_block(
    arena: Allocator,
    sub: Subcommand,
    args: []const []const u8,
    flags: []const []const u8,
) Allocator.Error!?[]const u8 {
    // cat-file and blame have `--textconv` and no `--text`: git reads `--text` as its prefix.
    switch (sub) {
        .@"cat-file", .blame => for (flags) |arg| {
            if (std.mem.eql(u8, long_name(arg) orelse "", "--text")) {
                return try blocked_flag_text(arena, "git", arg, .program);
            }
        },
        else => {},
    }
    switch (sub) {
        // `-O` is `--open-files-in-pager`; `-f` and `--file` read patterns from any file.
        .grep => for (flags) |arg| {
            if (short_has(arg, 'O')) return try blocked_flag_text(arena, "git", arg, .program);
            if (short_has(arg, 'f') or long_matches(long_name(arg) orelse "", "--file")) {
                return try blocked_flag_text(arena, "git", arg, .outside_file);
            }
        },
        .config => for (flags) |arg| {
            if (short_has(arg, 'f') or long_matches(long_name(arg) orelse "", "--file")) {
                return try blocked_flag_text(arena, "git", arg, .outside_file);
            }
        },
        // `-S` and `--ignore-revs-file` read a file by any path, as `--contents` does.
        .blame => for (flags) |arg| {
            const name = long_name(arg) orelse "";
            if (short_has(arg, 'S') or long_matches(name, "--contents") or
                long_matches(name, "--ignore-revs-file"))
            {
                return try blocked_flag_text(arena, "git", arg, .outside_file);
            }
        },
        // `-u` is `--upload-pack`; `-c` sets a config value (`core.sshCommand`).
        .clone => for (flags) |arg| {
            if (short_has(arg, 'u')) return try blocked_flag_text(arena, "git", arg, .program);
            if (short_has(arg, 'c')) return try blocked_flag_text(arena, "git", arg, .config);
        },
        // With a path outside the repository, diff compares two files (as `--no-index`).
        .diff => for (args[1..]) |arg| {
            if (is_outside_path(arg)) {
                return try arena.print(
                    "Error: git: path \"{s}\" is blocked ({s}).\n" ++
                        "Next step: pass a path inside the repository, without \"..\".",
                    .{ arg, BlockedFlag.outside_file.reason() },
                );
            }
        },
        else => {},
    }
    return null;
}

/// The refusal of a blocked flag; `call` is `git` or `git.<verb>`.
fn blocked_flag_text(
    arena: Allocator,
    call: []const u8,
    flag: []const u8,
    blocked: BlockedFlag,
) Allocator.Error![]const u8 {
    return switch (blocked) {
        .chdir => arena.print(
            "Error: {s}: use dir=\"...\" instead of -C.\n" ++
                "Next step: git{{args={{\"status\"}}, dir=\"path/to/repo\"}}",
            .{call},
        ),
        .config => arena.print(
            "Error: {s}: flag \"{s}\" is blocked ({s}).\nNext step: remove the flag; for a " ++
                "new branch use --create (switch) or -b (checkout).",
            .{ call, flag, blocked.reason() },
        ),
        .repository, .program, .outside_file => arena.print(
            "Error: {s}: flag \"{s}\" is blocked ({s}).\nNext step: remove the flag.",
            .{ call, flag, blocked.reason() },
        ),
    };
}

/// The flags that raise the risk of a call. One letter can mean two things (`-n` is
/// `--no-verify` for commit and `--dry-run` for clean): the subcommand decides. A flag that
/// lowers the risk (`--dry-run`, `--list`, `--staged`) is not in this set: it counts only as
/// a whole item (`has_standalone`), never as a letter of a group or a prefix.
const RiskFlag = enum {
    force,
    hard,
    delete,
    delete_force,
    move_force,
    mirror,
    prune,
    no_verify,
    worktree,
    /// A flag that makes branch or tag write.
    write,
    a,
    d,
    n,
    p,
    x,
};

const RiskFlags = std.EnumSet(RiskFlag);

const RISK_FLAGS = std.StaticStringMap(RiskFlag).initComptime(.{
    .{ "--force", .force },
    .{ "-f", .force },
    .{ "--force-with-lease", .force },
    .{ "--force-if-includes", .force },
    .{ "--discard-changes", .force },
    .{ "--hard", .hard },
    .{ "--delete", .delete },
    .{ "-D", .delete_force },
    .{ "-M", .move_force },
    .{ "--mirror", .mirror },
    .{ "--prune", .prune },
    .{ "--prune-tags", .prune },
    .{ "--no-verify", .no_verify },
    .{ "--worktree", .worktree },
    .{ "-W", .worktree },
    .{ "-a", .a },
    .{ "-d", .d },
    .{ "-n", .n },
    .{ "-p", .p },
    .{ "-x", .x },
    .{ "-m", .write },
    .{ "--move", .write },
    .{ "--copy", .write },
    .{ "-u", .write },
    .{ "--set-upstream-to", .write },
    .{ "--unset-upstream", .write },
    .{ "--edit-description", .write },
    .{ "-t", .write },
    .{ "--track", .write },
    .{ "--create-reflog", .write },
    .{ "--annotate", .write },
    .{ "-s", .write },
    .{ "--sign", .write },
    .{ "--message", .write },
    .{ "-F", .write },
    .{ "--file", .write },
    .{ "--local-user", .write },
    .{ "-e", .write },
    .{ "--edit", .write },
});

/// The risk flags among `flags` (the items between the subcommand and `--`). A long option
/// counts by each name that it is a prefix of. A group of short flags (`-fd`) counts each
/// letter; the letters after one of `value_letters` are its value (`-mnice` is the message
/// "nice").
fn risk_flags(flags: []const []const u8, value_letters: []const u8) RiskFlags {
    var seen: RiskFlags = .empty;
    for (flags) |arg| {
        if (arg.len < 2 or arg[0] != '-') continue;
        if (RISK_FLAGS.get(arg)) |flag| {
            seen.insert(flag);
            continue;
        }
        if (arg[1] == '-') {
            const name = long_name(arg) orelse continue;
            for (RISK_FLAGS.keys(), RISK_FLAGS.values()) |canonical, flag| {
                if (long_matches(name, canonical)) seen.insert(flag);
            }
            continue;
        }
        for (arg[1..]) |letter| {
            // A letter after a digit is a flag too (`-4f` is `-4 -f`).
            if (!std.ascii.isAlphabetic(letter)) continue;
            if (RISK_FLAGS.get(&.{ '-', letter })) |flag| seen.insert(flag);
            if (std.mem.findScalar(u8, value_letters, letter) != null) break;
        }
    }
    return seen;
}

/// The flags that take no value in a next item: an item after one of them is not its value.
const VALUELESS_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-a", {} },
    .{ "--all", {} },
    .{ "-r", {} },
    .{ "--remotes", {} },
    .{ "-v", {} },
    .{ "-vv", {} },
    .{ "--verbose", {} },
    .{ "-i", {} },
    .{ "--ignore-case", {} },
    .{ "-q", {} },
    .{ "--quiet", {} },
    .{ "-l", {} },
    .{ "--list", {} },
    .{ "--show-current", {} },
    .{ "-z", {} },
    .{ "--null", {} },
    .{ "--global", {} },
    .{ "--local", {} },
    .{ "--system", {} },
    .{ "--worktree", {} },
    .{ "--name-only", {} },
    .{ "--show-origin", {} },
    .{ "--show-scope", {} },
    .{ "--includes", {} },
    .{ "-S", {} },
    .{ "--staged", {} },
});

const BRANCH_LIST_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "--list", {} },
    .{ "--contains", {} },
    .{ "--no-contains", {} },
    .{ "--merged", {} },
    .{ "--no-merged", {} },
    .{ "--points-at", {} },
    .{ "--show-current", {} },
});

const TAG_LIST_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-l", {} },
    .{ "--list", {} },
});

const STAGED_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-S", {} },
    .{ "--staged", {} },
});

const CLEAN_DRY_RUN_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-n", {} },
    .{ "--dry-run", {} },
});

/// The flags of clean that take no value. With any other flag, clean is not a dry run: the
/// `-n` can be the value of that flag (`-e -n`, `-en`).
const CLEAN_PLAIN_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "-n", {} },
    .{ "--dry-run", {} },
    .{ "-d", {} },
    .{ "-f", {} },
    .{ "--force", {} },
    .{ "-x", {} },
    .{ "-X", {} },
    .{ "-q", {} },
    .{ "--quiet", {} },
    .{ "-fd", {} },
    .{ "-df", {} },
    .{ "-fx", {} },
    .{ "-fX", {} },
    .{ "-dx", {} },
    .{ "-dX", {} },
    .{ "-fdx", {} },
    .{ "-fdX", {} },
});

/// True when an item of `flags` is one of `names` as a whole item (`--name` or
/// `--name=value`, with the full name) and the item before it cannot take it as a value.
fn has_standalone(flags: []const []const u8, names: std.StaticStringMap(void)) bool {
    for (flags, 0..) |arg, index| {
        if (!names.has(long_name(arg) orelse arg)) continue;
        if (index == 0) return true;
        const before = flags[index - 1];
        if (before.len < 2 or before[0] != '-') return true;
        if (std.mem.findScalar(u8, before, '=') != null) return true;
        if (VALUELESS_FLAGS.has(before)) return true;
    }
    return false;
}

/// True when clean only lists: a whole `-n` or `--dry-run`, and no flag that takes a value.
fn clean_is_dry_run(flags: []const []const u8) bool {
    var dry_run = false;
    for (flags) |arg| {
        if (arg.len < 2 or arg[0] != '-') continue;
        // No flag here takes a value, so a whole `-n` is the flag.
        if (!CLEAN_PLAIN_FLAGS.has(arg)) return false;
        if (CLEAN_DRY_RUN_FLAGS.has(arg)) dry_run = true;
    }
    return dry_run;
}

/// The first words of config (git 2.46 and later).
const ConfigAction = enum { get, list, set, unset, @"rename-section", @"remove-section", edit };

const CONFIG_READ_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{ "--list", {} },
    .{ "-l", {} },
    .{ "--get", {} },
    .{ "--get-all", {} },
    .{ "--get-regexp", {} },
    .{ "--get-urlmatch", {} },
    .{ "--show-origin", {} },
    .{ "--show-scope", {} },
});

const CONFIG_WRITE_FLAGS = [_][]const u8{
    "--add",
    "--replace-all",
    "--unset",
    "--unset-all",
    "--rename-section",
    "--remove-section",
    "--edit",
};

/// True when config only reads: a read word or a whole read flag, no write word, no write
/// flag, and fewer than two other words (`config KEY VALUE` writes). `positionals` is the
/// count of the items that are not flags.
fn config_reads(flags: []const []const u8, positionals: usize) bool {
    var reads = has_standalone(flags, CONFIG_READ_FLAGS);
    var values = positionals;
    if (first_word(flags)) |text| {
        if (std.meta.stringToEnum(ConfigAction, text)) |known| switch (known) {
            .get, .list => {
                assert(values >= 1);
                reads = true;
                values -= 1;
            },
            .set, .unset, .@"rename-section", .@"remove-section", .edit => return false,
        };
    }
    if (!reads or values >= 2) return false;
    for (flags) |arg| {
        if (short_has(arg, 'e')) return false;
        const name = long_name(arg) orelse continue;
        for (CONFIG_WRITE_FLAGS) |canonical| {
            if (long_matches(name, canonical)) return false;
        }
    }
    return true;
}

/// The first words that select what stash, remote, reflog and worktree do.
const Action = enum {
    list,
    show,
    get,
    @"get-url",
    exists,
    drop,
    clear,
    expire,
    delete,
    remove,
    rm,
    prune,
    update,
};

/// The first item of `flags` that is not a flag, or null.
fn first_word(flags: []const []const u8) ?[]const u8 {
    for (flags) |arg| {
        if (arg.len > 0 and arg[0] != '-') return arg;
    }
    return null;
}

fn is_whole_tree(arg: []const u8) bool {
    return restores_whole_worktree(&.{arg});
}

/// Classifies `args` (the subcommand first, as on the git command line) for the policy gate.
/// Refuses an empty list, a flag in place of the subcommand, and each flag before `--` that
/// leaves the folder or runs a program. Runs nothing.
pub fn classify_args(arena: Allocator, args: []const []const u8) Allocator.Error!ArgsClass {
    if (args.len == 0 or args[0].len == 0) {
        return .{ .err = "Error: git: args is empty; the first item is the git subcommand.\n" ++
            "Next step: git{args={\"status\", \"--short\"}}" };
    }
    if (args.len > ARGS_MAX) {
        return .{ .err = try arena.print(
            "Error: git: args has {d} items; the limit is {d}.\n" ++
                "Next step: pass fewer paths, or a pathspec that names their folder.",
            .{ args.len, ARGS_MAX },
        ) };
    }
    var flags_end: usize = args.len;
    for (args, 0..) |arg, index| {
        if (std.mem.findScalar(u8, arg, 0) != null) {
            return .{ .err = "Error: git: an item of args holds a NUL byte.\n" ++
                "Next step: remove the NUL byte." };
        }
        if (flags_end == args.len and std.mem.eql(u8, arg, "--")) flags_end = index;
    }
    for (args[0..flags_end], 0..) |arg, index| {
        // After `grep`, `-c` is `--count`; before a subcommand it sets git config.
        if (index > 0 and std.mem.eql(u8, args[0], "grep") and std.mem.eql(u8, arg, "-c")) continue;
        if (blocked_flag(arg)) |blocked| {
            return .{ .err = try blocked_flag_text(arena, "git", arg, blocked) };
        }
    }
    if (args[0][0] == '-') {
        return .{ .err = try arena.print(
            "Error: git: the first item of args is the git subcommand, not the flag \"{s}\".\n" ++
                "Next step: git{{args={{\"status\", \"--short\"}}}}",
            .{args[0]},
        ) };
    }
    assert(flags_end >= 1);

    const name = args[0];
    const sub = std.meta.stringToEnum(Subcommand, name) orelse .other;
    const flags = args[1..flags_end];
    if (try subcommand_block(arena, sub, args, flags)) |why| return .{ .err = why };
    // `-m` and `-F` take a value for these subcommands only.
    const value_letters: []const u8 = switch (sub) {
        .commit, .tag, .merge, .stash, .notes => "mF",
        else => "",
    };
    const seen = risk_flags(flags, value_letters);
    const word = first_word(flags);
    const action: ?Action = if (word) |text| std.meta.stringToEnum(Action, text) else null;
    // The items that are not flags: those before `--` without a dash, and each one after it.
    var positionals: usize = args.len - flags_end - @intFromBool(flags_end < args.len);
    for (flags) |arg| {
        if (arg.len < 2 or arg[0] != '-') positionals += 1;
    }
    const forced = seen.contains(.force);
    if (sub == .rebase and seen.contains(.x)) {
        return .{ .err = try blocked_flag_text(arena, "git", "-x", .program) };
    }

    var risk: RiskClass = .mutating;
    var mutates = true;
    var network = false;
    var exec_target: ?[]const u8 = null;
    var git_target: []const u8 = name;
    var lock: ?[]const u8 = null;
    switch (sub) {
        .status,
        .diff,
        .log,
        .show,
        .blame,
        .@"rev-parse",
        .@"rev-list",
        .@"ls-files",
        .@"ls-tree",
        .@"merge-base",
        .describe,
        .shortlog,
        .grep,
        .@"cat-file",
        .@"for-each-ref",
        .@"show-ref",
        .@"name-rev",
        .@"diff-tree",
        .whatchanged,
        .@"count-objects",
        .@"check-ignore",
        .@"check-attr",
        .@"range-diff",
        .cherry,
        .@"show-branch",
        .@"verify-commit",
        .@"verify-tag",
        .version,
        => risk = .read_only,
        .branch => {
            const delete = seen.contains(.delete) or seen.contains(.delete_force) or
                seen.contains(.d);
            const overwrite = forced or seen.contains(.move_force);
            const writes = delete or overwrite or seen.contains(.write);
            // A display flag (`-v`, `--sort=`) with a name makes the branch.
            const lists = positionals == 0 or has_standalone(flags, BRANCH_LIST_FLAGS);
            if (!writes and lists) {
                risk = .read_only;
                exec_target = "git for-each-ref";
            } else if (delete) {
                risk = .destructive;
                exec_target = "git branch -d";
                git_target = "branch.delete";
            } else if (overwrite) {
                risk = .destructive;
            }
        },
        .tag => {
            const delete = seen.contains(.delete) or seen.contains(.d);
            const writes = delete or forced or seen.contains(.write) or seen.contains(.a);
            const lists = positionals == 0 or has_standalone(flags, TAG_LIST_FLAGS);
            if (!writes and lists) {
                risk = .read_only;
                exec_target = "git tag.list";
            } else if (delete or forced) {
                risk = .destructive;
            }
        },
        .stash => {
            // Only the item after `stash` is the action: a later word can be the value of a
            // flag (`stash -m list` is a push with the message "list").
            const stash_word: ?[]const u8 =
                if (flags.len > 0 and flags[0].len > 0 and flags[0][0] != '-') flags[0] else null;
            const stash_action: ?Action =
                if (stash_word) |text| std.meta.stringToEnum(Action, text) else null;
            git_target = try arena.print("stash.{s}", .{stash_word orelse "push"});
            exec_target = try arena.print("git stash {s}", .{stash_word orelse "push"});
            if (stash_action) |known| switch (known) {
                .list => {
                    risk = .read_only;
                    exec_target = "git stash.list";
                },
                .show => {
                    risk = .read_only;
                    exec_target = "git stash.show";
                },
                .drop, .clear => risk = .destructive,
                else => {},
            };
        },
        .remote => {
            if (word) |text| {
                git_target = try arena.print("remote.{s}", .{text});
                exec_target = try arena.print("git remote {s}", .{text});
            } else {
                risk = .read_only;
            }
            if (action) |known| switch (known) {
                .@"get-url" => risk = .read_only,
                // `remote show NAME` asks the remote.
                .show => {
                    risk = .network;
                    mutates = false;
                    network = true;
                },
                .update => {
                    risk = .network;
                    network = true;
                },
                .prune => {
                    risk = .destructive;
                    network = true;
                },
                .remove, .rm => risk = .destructive,
                else => {},
            };
        },
        .reflog => {
            // Only no action and the actions that are known to read are read-only.
            risk = if (word == null) .read_only else if (action) |known| switch (known) {
                .show, .list, .exists => .read_only,
                else => .mutating,
            } else .mutating;
            // Any word can be the action: a flag before it does not hide it.
            for (flags) |arg| {
                const known = std.meta.stringToEnum(Action, arg) orelse continue;
                switch (known) {
                    .expire, .delete, .drop => {
                        risk = .destructive;
                        git_target = try arena.print("reflog.{s}", .{@tagName(known)});
                    },
                    else => {},
                }
            }
        },
        .worktree => {
            if (word) |text| {
                git_target = try arena.print("worktree.{s}", .{text});
                exec_target = try arena.print("git worktree {s}", .{text});
            }
            if (action) |known| switch (known) {
                .list => risk = .read_only,
                .remove, .prune => risk = .destructive,
                else => {},
            };
        },
        .config => {
            if (config_reads(flags, positionals)) risk = .read_only;
        },
        .clean => {
            if (clean_is_dry_run(flags)) {
                risk = .read_only;
            } else {
                risk = .destructive;
                if (forced) {
                    exec_target = "git clean -f";
                    git_target = "clean.force";
                    lock = "git clean -f";
                }
            }
        },
        .reset => if (seen.contains(.hard)) {
            risk = .destructive;
            exec_target = "git reset --hard";
            git_target = "reset.hard";
            lock = "git reset --hard";
        },
        .restore => {
            const staged_only = has_standalone(flags, STAGED_FLAGS) and
                !seen.contains(.worktree);
            if (!staged_only) {
                risk = .destructive;
                if (restores_whole_worktree(args[1..])) {
                    lock = "git restore . (discards every change)";
                }
            }
        },
        .checkout => {
            const first_all = args.len > 1 and is_whole_tree(args[1]);
            const path_all = flags_end + 1 < args.len and is_whole_tree(args[flags_end + 1]);
            if (first_all or path_all) lock = "git checkout . (discards every change)";
            // Paths after `--` are written over the work tree.
            if (lock != null or forced or flags_end < args.len) risk = .destructive;
        },
        .commit => if (seen.contains(.no_verify) or seen.contains(.n)) {
            exec_target = "git commit --no-verify";
            git_target = "commit.no_verify";
            lock = "git commit --no-verify (skips git hooks)";
        },
        .push => {
            network = true;
            risk = .network;
            var force = forced or seen.contains(.mirror) or seen.contains(.prune);
            var delete = seen.contains(.delete) or seen.contains(.d);
            // A refspec after `--` is a refspec too.
            for (args[1..], 1..) |arg, index| {
                if (index == flags_end or arg.len < 2) continue;
                if (arg[0] == '+') force = true;
                if (arg[0] == ':') delete = true;
            }
            if (force or delete) {
                risk = .destructive;
                lock = "git push --force / --delete / +refspec";
                exec_target = if (force) "git push --force" else "git push --delete";
                git_target = if (force) "push.force" else "push.delete";
            }
        },
        .fetch => {
            network = true;
            const prunes = seen.contains(.prune) or seen.contains(.p);
            risk = if (forced or prunes) .destructive else .network;
        },
        .pull, .clone => {
            network = true;
            risk = if (forced) .destructive else .network;
        },
        .@"ls-remote" => {
            network = true;
            risk = .network;
            mutates = false;
        },
        .add,
        .merge,
        .rebase,
        .@"cherry-pick",
        .revert,
        .@"switch",
        .rm,
        .mv,
        .init,
        .apply,
        .am,
        .notes,
        .other,
        => {
            const loses = forced or seen.contains(.hard) or seen.contains(.delete) or
                seen.contains(.delete_force) or seen.contains(.mirror) or seen.contains(.prune);
            if (loses) risk = .destructive;
        },
    }
    if (risk == .read_only) mutates = false;
    if (mutates and lock == null) {
        for (args[1..]) |arg| {
            if (is_dot_git_path(arg)) lock = "writes to .git/";
        }
    }
    return .{ .ok = .{
        .subcommand = sub,
        .name = name,
        .risk = risk,
        .mutates = mutates,
        .network = network,
        .policy = .{
            .exec_target = exec_target orelse try arena.print("git {s}", .{name}),
            .git_target = if (mutates) git_target else null,
            .hard_lock = lock,
            .mutating = mutates,
        },
    } };
}

/// The result of one `git{args={...}}` call.
pub const ArgsResult = struct {
    ok: bool = false,
    /// git's exit code; -1 when git did not run or did not exit by itself.
    exit: i32 = -1,
    /// `args[0]` as given.
    subcommand: []const u8 = "",
    /// The output passed a limit: `text` is cut, or git was stopped at the byte limit.
    truncated: bool = false,
    /// git's stdout, with escape sequences and control bytes removed.
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// What a model reads: the output without the last line end, cut at the line limit; on a
    /// failure the exit code and git's message.
    text: []const u8 = "",
};

const Capped = struct { text: []const u8, cut: bool };

/// `text` when it has at most `lines_max` lines, else its first `lines_max` lines and a note.
fn capped_lines(arena: Allocator, text: []const u8, lines_max: usize) Allocator.Error!Capped {
    assert(lines_max > 0);
    var ends: usize = 0;
    var keep: usize = text.len;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, text, at, '\n')) |line_end| {
        ends += 1;
        if (ends == lines_max) keep = line_end;
        at = line_end + 1;
    }
    const total = ends + @intFromBool(at < text.len);
    if (total <= lines_max) return .{ .text = text, .cut = false };
    return .{ .cut = true, .text = try arena.print(
        "{s}\n… (cut: {d} of {d} lines shown)\nNext step: narrow the command (-n N, --stat, " ++
            "--name-only, a path), or read r.stdout for every line.",
        .{ text[0..keep], lines_max, total },
    ) };
}

/// A program's output as text for a model: no escape sequences, control bytes or `\r`.
fn clean_output(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    return (try model_text.clean(arena, bytes)).text;
}

/// Runs `git ARGS...` with no shell in `dir` (when it is null or empty: in `cwd`; a relative
/// `dir` is under `cwd`). The caller passes a folder that the policy allows, as for `execute`.
/// `args` is classified again here: a blocked flag gives a failed result and git does not run.
/// The policy gate is the caller's step, before this call, with `classify_args`.
pub fn execute_args(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    cwd: []const u8,
    dir: ?[]const u8,
    args: []const []const u8,
) Allocator.Error!ArgsResult {
    const policy = switch (try classify_args(arena, args)) {
        .ok => |policy| policy,
        .err => |why| return .{ .text = why, .stderr = why },
    };
    const given = dir orelse "";
    if (std.mem.findScalar(u8, given, 0) != null or (given.len == 0 and cwd.len == 0)) {
        const why = "Error: git: dir is not a folder path.\nNext step: pass dir=\"path/to/repo\".";
        return .{ .subcommand = policy.name, .text = why, .stderr = why };
    }
    const run_dir = if (given.len == 0)
        cwd
    else if (std.fs.path.isAbsolute(given) or cwd.len == 0)
        given
    else
        try std.fs.path.join(arena, &.{ cwd, given });
    if (policy.subcommand == .stash and policy.risk != .read_only and
        is_linked_worktree(io, run_dir))
    {
        return .{
            .subcommand = policy.name,
            .text = WORKTREE_STASH_REFUSAL,
            .stderr = WORKTREE_STASH_REFUSAL,
        };
    }
    const timeout_ms: i64 = if (policy.network) git_run.NETWORK_TIMEOUT_MS else git_run.TIMEOUT_MS;
    const cap = try git_run.run_captured(
        arena,
        io,
        env,
        run_dir,
        args,
        OUTPUT_BYTES_MAX,
        timeout_ms,
    );
    var res: ArgsResult = .{
        .ok = cap.success,
        .exit = cap.code,
        .subcommand = policy.name,
        .stdout = try clean_output(arena, cap.stdout),
        .stderr = try clean_output(arena, cap.stderr),
    };
    const out = std.mem.trimEnd(u8, res.stdout, "\n");
    if (cap.truncated) {
        res.ok = false;
        res.truncated = true;
        res.text = try arena.print(
            "git {s}: the output passed {d} KiB and git was stopped.\n" ++
                "Next step: narrow the command (-n N, --stat, --name-only, a path).",
            .{ policy.name, OUTPUT_BYTES_MAX >> 10 },
        );
        return res;
    }
    if (!cap.success) {
        const detail = if (trimmed(res.stderr).len > 0) trimmed(res.stderr) else trimmed(out);
        res.text = try arena.print(
            "git {s} failed (exit {d})\n{s}",
            .{ policy.name, res.exit, detail[0..@min(detail.len, 2048)] },
        );
        return res;
    }
    if (out.len == 0) {
        // A write and a network call report on stderr.
        const note = trimmed(res.stderr);
        res.text = if (note.len > 0)
            note[0..@min(note.len, 2048)]
        else
            try arena.print("git {s}: ok (no output)", .{policy.name});
        return res;
    }
    const capped = try capped_lines(arena, out, RAW_TEXT_LINES_MAX);
    res.text = capped.text;
    res.truncated = capped.cut;
    return res;
}

/// The read-only verbs: their `flags` also take the display flags, passed to git as given.
fn takes_display_flags(verb: Verb) bool {
    return switch (verb) {
        .status, .diff, .log, .show, .blame, .rev_parse, .branches => true,
        .tags,
        .stashes,
        .add,
        .commit,
        .cherry_pick,
        .merge,
        .rebase,
        .@"switch",
        .branch,
        .tag,
        .stash,
        .restore,
        .reset,
        .fetch,
        .pull,
        .push,
        .rm,
        .mv,
        => false,
    };
}

const DISPLAY_FLAGS_HINT = "; also display flags such as --format=..., --oneline, --date=..., " ++
    "--numstat, --porcelain";

/// Flags that only change how a read-only verb prints.
const DISPLAY_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{"--oneline"},
    .{"--porcelain"},
    .{"--short"},
    .{"--branch"},
    .{"--abbrev-ref"},
    .{"--symbolic-full-name"},
    .{"--graph"},
    .{"--decorate"},
    .{"--no-decorate"},
    .{"--numstat"},
    .{"--shortstat"},
    .{"--summary"},
    .{"--raw"},
    .{"--no-abbrev"},
    .{"--abbrev-commit"},
    .{"--no-abbrev-commit"},
    .{"--reverse"},
    .{"--merges"},
    .{"--follow"},
    .{"--topo-order"},
    .{"--date-order"},
    .{"--left-right"},
    .{"--cherry-pick"},
    .{"--cherry-mark"},
    .{"--full-history"},
    .{"--word-diff"},
    .{"--find-renames"},
    .{"--no-renames"},
    .{"--ignore-space-change"},
    .{"--ignore-blank-lines"},
    .{"--minimal"},
    .{"--patience"},
    .{"--histogram"},
    .{"--show-prefix"},
    .{"--is-inside-work-tree"},
    .{"--line-porcelain"},
    .{"--show-name"},
    .{"--show-email"},
});

/// The display flags that carry a value after `=`.
const DISPLAY_VALUE_FLAGS = [_][]const u8{
    "--format=",       "--pretty=",    "--date=",           "--abbrev=",     "--decorate=",
    "--diff-filter=",  "--porcelain=", "--stat=",           "--stat-width=", "--word-diff=",
    "--find-renames=", "--sort=",      "--diff-algorithm=", "--skip=",       "--short=",
    "--unified=",
};

fn is_display_flag(flag: []const u8) bool {
    if (DISPLAY_FLAGS.has(flag)) return true;
    if (has_control_byte(flag)) return false;
    for (DISPLAY_VALUE_FLAGS) |prefix| {
        if (flag.len > prefix.len and std.mem.startsWith(u8, flag, prefix)) return true;
    }
    return false;
}

/// Puts the display flags in the plan's argv, after the verb's own flags (the later flag
/// wins in git) and before `--`; rev-parse reads flags in order, so there they come first.
/// The output of such a plan is not parsed: `execute` returns it as git wrote it.
fn add_passthrough(
    arena: Allocator,
    plan: *Plan,
    flags: []const []const u8,
) Allocator.Error!void {
    assert(flags.len > 0);
    assert(!plan.mutating);
    assert(plan.argv.len > 0);
    const at: usize = if (plan.verb == .rev_parse) 1 else for (plan.argv, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--")) break index;
    } else plan.argv.len;
    const argv = try arena.alloc([]const u8, plan.argv.len + flags.len);
    @memcpy(argv[0..at], plan.argv[0..at]);
    @memcpy(argv[at..][0..flags.len], flags);
    @memcpy(argv[at + flags.len ..], plan.argv[at..]);
    // The parsed log asks for one commit more than the limit, to know that more exist.
    if (plan.verb == .log) {
        for (argv[0..at]) |*arg| {
            if (!std.mem.startsWith(u8, arg.*, "-n")) continue;
            arg.* = try arena.print("-n{d}", .{plan.limit});
        }
    }
    plan.argv = argv;
    plan.patch_argv = &.{};
    plan.raw = true;
}

const testing = std.testing;

test "git ops: closed enum validation and flag-injection rejection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unknown enum values give actionable Error + Next step naming valid options.
    const bad_reset = try validate(arena, .{ .verb = .reset, .mode = "nuke" });
    try testing.expect(bad_reset == .err);
    try testing.expect(
        std.mem.find(u8, bad_reset.err, "Error: git.reset: unknown mode \"nuke\"") != null,
    );
    try testing.expect(std.mem.find(u8, bad_reset.err, "soft, mixed, hard, merge, keep") != null);
    try testing.expect(std.mem.find(u8, bad_reset.err, "Next step:") != null);

    const bad_merge = try validate(arena, .{ .verb = .merge, .ref = "main", .mode = "octopus" });
    try testing.expect(bad_merge == .err);
    try testing.expect(
        std.mem.find(u8, bad_merge.err, "default, ff_only, no_ff, squash, abort, continue") != null,
    );

    const bad_push = try validate(arena, .{ .verb = .push, .remote = "origin", .mode = "force" });
    try testing.expect(bad_push == .err);
    try testing.expect(
        std.mem.find(u8, bad_push.err, "normal, force_with_lease, tags, delete") != null,
    );

    // Flag injection rejected on refs, branches, tags, remotes, refspecs.
    for ([_]Input{
        .{ .verb = .@"switch", .branch = "--orphan" },
        .{ .verb = .branch, .action = "delete", .name = "-D" },
        .{ .verb = .tag, .action = "create", .name = "--delete" },
        .{ .verb = .merge, .ref = "--allow-unrelated-histories" },
        .{ .verb = .cherry_pick, .rev = "--exec=sh" },
        .{ .verb = .rebase, .onto = "--exec=sh" },
        .{ .verb = .fetch, .remote = "--upload-pack=sh" },
        .{ .verb = .push, .remote = "origin", .refspec = "+main" },
        .{ .verb = .push, .remote = "origin", .refspec = ":main" },
        .{ .verb = .rev_parse, .ref = "--git-dir" },
    }) |bad| {
        const v = try validate(arena, bad);
        try testing.expect(v == .err);
    }

    // Direct .git/ path writes are rejected.
    const bad_add = try validate(arena, .{ .verb = .add, .paths = &.{".git/config"} });
    try testing.expect(bad_add == .err);
    try testing.expect(std.mem.find(u8, bad_add.err, ".git/") != null);
}

test "git ops: show reads HEAD by default and keeps path; blame takes paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bare = try validate(arena, .{ .verb = .show });
    try testing.expect(bare == .ok);
    try testing.expectEqualStrings("HEAD", bare.ok.argv[bare.ok.argv.len - 2]);

    const head_file = try validate(arena, .{ .verb = .show, .path = "src/main.zig" });
    try testing.expect(head_file == .ok);
    try testing.expectEqualStrings(
        "HEAD:src/main.zig",
        head_file.ok.argv[head_file.ok.argv.len - 2],
    );

    const spec_file = try validate(arena, .{ .verb = .show, .spec = "abc123", .path = "a.zig" });
    try testing.expect(spec_file == .ok);
    try testing.expectEqualStrings("abc123:a.zig", spec_file.ok.argv[spec_file.ok.argv.len - 2]);

    const two_files = try validate(
        arena,
        .{ .verb = .show, .spec = "HEAD:a.zig", .path = "b.zig" },
    );
    try testing.expect(two_files == .err);
    try testing.expect(std.mem.find(u8, two_files.err, "spec already names a path") != null);

    const blame = try validate(arena, .{ .verb = .blame, .paths = &.{"src/main.zig"} });
    try testing.expect(blame == .ok);
    try testing.expectEqualStrings("src/main.zig", blame.ok.argv[blame.ok.argv.len - 1]);
    const blame_two = try validate(arena, .{ .verb = .blame, .paths = &.{ "a.zig", "b.zig" } });
    try testing.expect(blame_two == .err);
    try testing.expect(std.mem.find(u8, blame_two.err, "paths takes one file") != null);

    try testing.expect(std.mem.find(u8, Verb.log.signature_line(), "until?") == null);
    try testing.expect(std.mem.find(u8, Verb.log.signature_line(), "before?") != null);
}

fn has_name(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

test "git ops: each signature has one format and shows only keys that the verb takes" {
    var shown_count: u32 = 0;
    var field_count: u32 = 0;
    for (std.enums.values(Verb)) |verb| {
        const line = verb.signature_line();
        errdefer std.debug.print("{s}\n", .{line});
        const open = "git.".len + verb.name().len;
        try testing.expect(line.len > open);
        try testing.expect(std.mem.startsWith(u8, line, "git."));
        try testing.expectEqualStrings(verb.name(), line["git.".len..open]);
        try testing.expectEqual('{', line[open]);
        const close = std.mem.find(u8, line, "} -> {ok, exit, action, ") orelse
            return error.TestExpectedEqual;
        try testing.expect(std.mem.endsWith(u8, line, ", stdout, stderr, text}"));

        const allowed = verb.allowed_fields();
        field_count += @intCast(allowed.len);
        var entries = std.mem.splitSequence(u8, line[open + 1 .. close], ", ");
        while (entries.next()) |entry| {
            var parts = std.mem.splitScalar(u8, entry, '|');
            while (parts.next()) |part| {
                try testing.expect(part.len != 0);
                // One more value of a closed set: `mode?="start"|"abort"`.
                if (part[0] == '"') continue;
                const name = part[0 .. std.mem.findAny(u8, part, "?=") orelse part.len];
                errdefer std.debug.print("field: {s}\n", .{part});
                try testing.expect(name.len != 0);
                for (name) |byte| try testing.expect(std.ascii.isLower(byte) or byte == '_');
                const mark = part[name.len..];
                try testing.expect(mark.len == 0 or mark[0] == '=' or
                    mark.len == 1 or mark[1] == '=');
                try testing.expectEqual(null, std.meta.stringToEnum(LuaReserved, name));
                // The field check of a call takes a key of the verb, or an alias of one.
                if (!has_name(allowed, name)) {
                    const alias = std.meta.stringToEnum(Alias, name) orelse
                        return error.TestExpectedEqual;
                    const read_as = alias.target(verb) orelse return error.TestExpectedEqual;
                    try testing.expect(read_as == .value);
                    try testing.expect(has_name(allowed, @tagName(read_as.field())));
                }
                shown_count += 1;
            }
        }
    }
    try testing.expectEqual(field_count, shown_count);
    // One line for each form that the table renders: a required key, `|`, a list of one, a set.
    try testing.expect(std.mem.startsWith(
        u8,
        Verb.blame.signature_line(),
        "git.blame{dir?, path|paths={one}, from?, to?, rev?, ignore_space?, flags?} -> ",
    ));
    try testing.expect(std.mem.startsWith(
        u8,
        Verb.reset.signature_line(),
        "git.reset{dir?, mode?=\"mixed\"|\"soft\"|\"hard\"|\"merge\"|\"keep\", ref?, paths?, " ++
            "flags?} -> ",
    ));
}

test {
    _ = @import("ops_test.zig");
}

test "git ops: policy classification matches bash git actions and hard locks" {
    const push_force = classify_policy(.{ .verb = .push, .mode = "force_with_lease" });
    try testing.expectEqualStrings("push.force", push_force.git_target.?);
    try testing.expectEqualStrings(
        "git push --force / --delete / +refspec",
        push_force.hard_lock.?,
    );

    const push_del = classify_policy(.{ .verb = .push, .mode = "delete" });
    try testing.expectEqualStrings("push.delete", push_del.git_target.?);
    try testing.expectEqualStrings("git push --force / --delete / +refspec", push_del.hard_lock.?);

    const push_norm = classify_policy(.{ .verb = .push, .mode = "normal" });
    try testing.expectEqualStrings("push", push_norm.git_target.?);
    try testing.expect(push_norm.hard_lock == null);

    const reset_hard = classify_policy(.{ .verb = .reset, .mode = "hard" });
    try testing.expectEqualStrings("reset.hard", reset_hard.git_target.?);
    try testing.expectEqualStrings("git reset --hard", reset_hard.hard_lock.?);

    const branch_del = classify_policy(.{ .verb = .branch, .action = "delete", .name = "x" });
    try testing.expectEqualStrings("branch.delete", branch_del.git_target.?);
    try testing.expect(branch_del.mutating);

    const branch_list = classify_policy(.{ .verb = .branch, .action = "list" });
    try testing.expect(branch_list.git_target == null);
    try testing.expect(!branch_list.mutating);

    const stash_drop = classify_policy(.{ .verb = .stash, .action = "drop" });
    try testing.expectEqualStrings("stash.drop", stash_drop.git_target.?);
    try testing.expect(stash_drop.mutating);

    const restore_dot = classify_policy(.{ .verb = .restore, .paths = &.{"."} });
    try testing.expectEqualStrings(
        "git restore . (discards every change)",
        restore_dot.hard_lock.?,
    );

    const restore_staged_dot = classify_policy(.{
        .verb = .restore,
        .staged = true,
        .paths = &.{"."},
    });
    try testing.expect(restore_staged_dot.hard_lock == null);
}

test "git ops: classify_args tags read-only, mutating, network and destructive calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct {
        args: []const []const u8,
        risk: RiskClass,
        mutates: bool,
        network: bool = false,
    };
    for ([_]Case{
        .{ .args = &.{"status"}, .risk = .read_only, .mutates = false },
        .{ .args = &.{ "diff", "--cached", "--stat" }, .risk = .read_only, .mutates = false },
        .{ .args = &.{ "log", "-n", "5", "--oneline" }, .risk = .read_only, .mutates = false },
        .{
            .args = &.{ "show", "-s", "--format=%ct %h", "HEAD" },
            .risk = .read_only,
            .mutates = false,
        },
        .{ .args = &.{ "branch", "-a" }, .risk = .read_only, .mutates = false },
        .{ .args = &.{ "stash", "list" }, .risk = .read_only, .mutates = false },
        .{ .args = &.{ "clean", "-n" }, .risk = .read_only, .mutates = false },
        .{ .args = &.{ "commit", "-m", "x" }, .risk = .mutating, .mutates = true },
        .{ .args = &.{ "add", "a.txt" }, .risk = .mutating, .mutates = true },
        .{ .args = &.{ "merge", "main" }, .risk = .mutating, .mutates = true },
        .{ .args = &.{ "branch", "topic" }, .risk = .mutating, .mutates = true },
        // A subcommand outside the closed set is gated as a write.
        .{ .args = &.{ "frobnicate", "x" }, .risk = .mutating, .mutates = true },
        .{ .args = &.{"fetch"}, .risk = .network, .mutates = true, .network = true },
        .{ .args = &.{"pull"}, .risk = .network, .mutates = true, .network = true },
        .{
            .args = &.{ "push", "origin", "main" },
            .risk = .network,
            .mutates = true,
            .network = true,
        },
        .{
            .args = &.{ "ls-remote", "origin" },
            .risk = .network,
            .mutates = false,
            .network = true,
        },
        .{ .args = &.{ "reset", "--hard" }, .risk = .destructive, .mutates = true },
        .{
            .args = &.{ "push", "--force" },
            .risk = .destructive,
            .mutates = true,
            .network = true,
        },
        .{
            .args = &.{ "push", "origin", "+main" },
            .risk = .destructive,
            .mutates = true,
            .network = true,
        },
        .{ .args = &.{ "branch", "-D", "topic" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "tag", "-d", "v1" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "clean", "-fd" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "clean", "-f" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "stash", "drop" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "stash", "clear" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "checkout", "--", "a.txt" }, .risk = .destructive, .mutates = true },
        .{ .args = &.{ "restore", "--staged", "a.txt" }, .risk = .mutating, .mutates = true },
    }) |case| {
        const last = case.args[case.args.len - 1];
        errdefer std.debug.print("args: {s} {s}\n", .{ case.args[0], last });
        const class = try classify_args(arena, case.args);
        try testing.expect(class == .ok);
        try testing.expectEqual(case.risk, class.ok.risk);
        try testing.expectEqual(case.mutates, class.ok.might_mutate());
        try testing.expectEqual(case.network, class.ok.is_network());
        try testing.expectEqual(case.risk == .destructive, class.ok.is_destructive());
        try testing.expectEqual(case.mutates, class.ok.policy.mutating);
        try testing.expectEqual(case.mutates, class.ok.policy.git_target != null);
    }

    // The policy names and the hard locks are those of the same command in bash.
    const reset_hard = (try classify_args(arena, &.{ "reset", "--hard" })).ok.policy;
    try testing.expectEqualStrings("reset.hard", reset_hard.git_target.?);
    try testing.expectEqualStrings("git reset --hard", reset_hard.hard_lock.?);
    const push_force = (try classify_args(arena, &.{ "push", "-f" })).ok.policy;
    try testing.expectEqualStrings("push.force", push_force.git_target.?);
    try testing.expectEqualStrings(
        "git push --force / --delete / +refspec",
        push_force.hard_lock.?,
    );
    const branch_delete = (try classify_args(arena, &.{ "branch", "-D", "x" })).ok.policy;
    try testing.expectEqualStrings("branch.delete", branch_delete.git_target.?);
    const clean_force = (try classify_args(arena, &.{ "clean", "-f" })).ok.policy;
    try testing.expectEqualStrings("git clean -f", clean_force.hard_lock.?);
    const no_verify = (try classify_args(arena, &.{ "commit", "--no-verify", "-m", "x" })).ok;
    try testing.expectEqualStrings("commit.no_verify", no_verify.policy.git_target.?);
    // The letters of a message attached to -m are not flags.
    const attached = (try classify_args(arena, &.{ "commit", "-mnice" })).ok.policy;
    try testing.expectEqualStrings("commit", attached.git_target.?);
    const dot_git = (try classify_args(arena, &.{ "add", ".git/config" })).ok.policy;
    try testing.expectEqualStrings("writes to .git/", dot_git.hard_lock.?);
    const restore_all = (try classify_args(arena, &.{ "restore", "." })).ok;
    try testing.expectEqual(RiskClass.destructive, restore_all.risk);
    try testing.expectEqualStrings(
        "git restore . (discards every change)",
        restore_all.policy.hard_lock.?,
    );
}

test "git ops: classify_args refuses flags that leave the folder or run a program" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const []const u8{
        &.{ "-c", "core.pager=sh", "log" },
        &.{ "log", "-c", "core.pager=sh" },
        &.{ "--git-dir=/tmp/x", "status" },
        &.{ "status", "--git-dir", "/tmp/x" },
        &.{ "status", "--work-tree=/tmp/x" },
        &.{ "--exec-path=/tmp/x", "status" },
        &.{ "status", "--config-env=a=B" },
        &.{ "fetch", "--upload-pack=sh" },
        &.{ "push", "--receive-pack=sh" },
        &.{ "diff", "--ext-diff" },
        &.{ "diff", "--output=/tmp/x" },
        &.{ "diff", "--no-index", "/etc/passwd", "a" },
        &.{ "rebase", "--exec=sh", "main" },
        &.{ "rebase", "-x", "sh", "main" },
    }) |args| {
        errdefer std.debug.print("args: {s} {s}\n", .{ args[0], args[1] });
        const class = try classify_args(arena, args);
        try testing.expect(class == .err);
        try testing.expect(std.mem.find(u8, class.err, "is blocked") != null);
        try testing.expect(std.mem.find(u8, class.err, "Next step:") != null);
    }

    const chdir = try classify_args(arena, &.{ "-C", "/tmp", "status" });
    try testing.expect(chdir == .err);
    try testing.expectEqualStrings(
        "Error: git: use dir=\"...\" instead of -C.\n" ++
            "Next step: git{args={\"status\"}, dir=\"path/to/repo\"}",
        chdir.err,
    );

    // After `--` an item is a path, not a flag.
    const path = try classify_args(arena, &.{ "log", "--", "-c" });
    try testing.expect(path == .ok);

    const empty = try classify_args(arena, &.{});
    try testing.expect(empty == .err);
    const flag_first = try classify_args(arena, &.{"--version"});
    try testing.expect(flag_first == .err);
    try testing.expect(std.mem.find(u8, flag_first.err, "subcommand") != null);
    const nul = try classify_args(arena, &.{ "log", "a\x00b" });
    try testing.expect(nul == .err);
}

test "git ops: classify_args takes no lower risk from a flag value, a group or a prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { args: []const []const u8, risk: RiskClass, lock: bool = false };
    for ([_]Case{
        // `-e` takes "n" as its value: there is no dry run.
        .{ .args = &.{ "clean", "-fd", "-en" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "clean", "-f", "-e", "-n" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "clean", "-fd", "-n" }, .risk = .read_only },
        .{ .args = &.{ "clean", "--dry-run" }, .risk = .read_only },
        // git takes a unique prefix of a long option.
        .{ .args = &.{ "commit", "--no-veri", "-m", "x" }, .risk = .mutating, .lock = true },
        .{ .args = &.{ "commit", "-on" }, .risk = .mutating, .lock = true },
        .{ .args = &.{ "reset", "--har" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "push", "--force-with-leas" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "push", "--delet", "origin", "x" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "push", "--mirro" }, .risk = .destructive, .lock = true },
        // A refspec after `--` is a refspec.
        .{ .args = &.{ "push", "--", "origin", "+main" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "push", "--", "origin", ":main" }, .risk = .destructive, .lock = true },
        // `--all` does not make config read.
        .{ .args = &.{ "config", "set", "--all", "diff.external", "sh" }, .risk = .mutating },
        .{ .args = &.{ "config", "unset", "--all", "user.name" }, .risk = .mutating },
        .{ .args = &.{ "config", "user.name", "x" }, .risk = .mutating },
        .{ .args = &.{ "config", "--get", "user.name", "x" }, .risk = .mutating },
        .{ .args = &.{ "config", "--list", "--add", "user.name", "x" }, .risk = .mutating },
        .{ .args = &.{ "config", "--list", "--unset-al", "user.name" }, .risk = .mutating },
        .{ .args = &.{ "config", "--list", "-e" }, .risk = .mutating },
        .{ .args = &.{ "config", "--get", "user.name" }, .risk = .read_only },
        .{ .args = &.{ "config", "get", "--all", "user.name" }, .risk = .read_only },
        .{ .args = &.{ "config", "--global", "--list" }, .risk = .read_only },
        .{ .args = &.{ "config", "list" }, .risk = .read_only },
        // A display flag with a ref name makes the ref.
        .{ .args = &.{ "branch", "-v", "topic" }, .risk = .mutating },
        .{ .args = &.{ "branch", "--sort=refname", "topic" }, .risk = .mutating },
        .{ .args = &.{ "branch", "--format", "--list", "topic" }, .risk = .mutating },
        .{ .args = &.{ "branch", "--", "topic" }, .risk = .mutating },
        .{ .args = &.{ "branch", "-v" }, .risk = .read_only },
        .{ .args = &.{ "branch", "-a", "--list", "x*" }, .risk = .read_only },
        .{ .args = &.{ "branch", "--contains=HEAD" }, .risk = .read_only },
        .{ .args = &.{ "tag", "--sort=refname", "v9" }, .risk = .mutating },
        .{ .args = &.{ "tag", "--format=%(refname)", "v9" }, .risk = .mutating },
        .{ .args = &.{ "tag", "-a", "v9" }, .risk = .mutating },
        .{ .args = &.{ "tag", "-l", "v*" }, .risk = .read_only },
        .{ .args = &.{ "tag", "--sort=refname" }, .risk = .read_only },
        // The stash action is the item after `stash` only.
        .{ .args = &.{ "stash", "-m", "list" }, .risk = .mutating },
        .{ .args = &.{ "stash", "-m", "show" }, .risk = .mutating },
        .{ .args = &.{"stash"}, .risk = .mutating },
        .{ .args = &.{ "stash", "-q", "drop" }, .risk = .mutating },
        .{ .args = &.{ "stash", "show", "-p" }, .risk = .read_only },
        // `-s` takes "S" as its value: the work tree is written.
        .{ .args = &.{ "restore", "-sS", "a.txt" }, .risk = .destructive },
        .{ .args = &.{ "restore", "--pathspec-from-file", "--staged" }, .risk = .destructive },
        .{ .args = &.{ "restore", "-q", "--staged", "a.txt" }, .risk = .mutating },
        // The paths and flags that stay in the repository are not refused.
        .{ .args = &.{ "diff", "main..topic" }, .risk = .read_only },
        .{ .args = &.{ "diff", "--text", "HEAD~2..HEAD", "--", "src/a.zig" }, .risk = .read_only },
        .{ .args = &.{ "grep", "-n", "-e", "open", "--", "src" }, .risk = .read_only },
        .{ .args = &.{ "grep", "-c", "open", "--", "src" }, .risk = .read_only },
        .{ .args = &.{ "blame", "-L", "1,5", "a.zig" }, .risk = .read_only },
        .{ .args = &.{ "log", "--text", "-p" }, .risk = .read_only },
        // A digit in a group of short flags does not hide the letters after it.
        .{ .args = &.{ "push", "-4f", "origin", "main" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "push", "-6d", "origin", "x" }, .risk = .destructive, .lock = true },
        .{ .args = &.{ "fetch", "-4p" }, .risk = .destructive },
        .{ .args = &.{ "pull", "-4f" }, .risk = .destructive },
        // reflog reads only with no action, or with an action that is known to read.
        .{ .args = &.{"reflog"}, .risk = .read_only },
        .{ .args = &.{ "reflog", "show", "HEAD" }, .risk = .read_only },
        .{ .args = &.{ "reflog", "list" }, .risk = .read_only },
        .{ .args = &.{ "reflog", "exists", "HEAD" }, .risk = .read_only },
        .{ .args = &.{ "reflog", "write", "HEAD", "a", "b", "x" }, .risk = .mutating },
        .{ .args = &.{ "reflog", "-q", "unknown" }, .risk = .mutating },
        .{ .args = &.{ "reflog", "expire", "--all" }, .risk = .destructive },
        .{ .args = &.{ "reflog", "show", "delete" }, .risk = .destructive },
    }) |case| {
        const last = case.args[case.args.len - 1];
        errdefer std.debug.print("args: {s} ... {s}\n", .{ case.args[0], last });
        const class = try classify_args(arena, case.args);
        try testing.expect(class == .ok);
        try testing.expectEqual(case.risk, class.ok.risk);
        try testing.expectEqual(case.risk != .read_only, class.ok.might_mutate());
        try testing.expectEqual(case.lock, class.ok.policy.hard_lock != null);
    }
}

test "git ops: classify_args refuses a prefix of a blocked flag and a path outside the folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const []const u8{
        &.{ "ls-remote", "--upload-pac=sh", "origin" },
        &.{ "fetch", "--upload-pac=sh" },
        &.{ "rebase", "--exe", "sh", "main" },
        &.{ "grep", "--open-files-in-pag=sh", "x" },
        &.{ "diff", "--no-ind", "a", "b" },
        // `-O` is the short form of `--open-files-in-pager`.
        &.{ "grep", "-Otouch x", "x" },
        &.{ "grep", "-O", "x" },
        &.{ "grep", "-nO", "x" },
        // Flags that read a file by any path.
        &.{ "grep", "-f", "/etc/passwd" },
        &.{ "grep", "--file=/etc/passwd" },
        &.{ "grep", "--fil", "/etc/passwd" },
        &.{ "config", "--file", "/etc/passwd", "--list" },
        &.{ "config", "-f", "/etc/passwd", "--list" },
        &.{ "blame", "--contents", "/etc/passwd", "a.zig" },
        &.{ "blame", "--conten=/etc/passwd", "a.zig" },
        &.{ "blame", "-S", "/etc/passwd", "a.zig" },
        &.{ "blame", "-wS/etc/passwd", "a.zig" },
        &.{ "blame", "--ignore-revs-file", "/etc/passwd", "a.zig" },
        &.{ "blame", "--ignore-revs-fil=/etc/passwd", "a.zig" },
        // `-u` is the short form of `--upload-pack`; `-c` sets a config value.
        &.{ "clone", "-u", "sh", "url" },
        &.{ "clone", "-ccore.sshCommand=sh", "url" },
        &.{ "clone", "-qc", "core.sshCommand=sh", "url" },
        // Where `--textconv` is a flag, `--text` is a prefix of it.
        &.{ "cat-file", "--text", "HEAD:a.zig" },
        &.{ "blame", "--text", "a.zig" },
        // Two paths outside the repository make diff compare files, not revisions.
        &.{ "diff", "/etc/passwd", "/dev/null" },
        &.{ "diff", "--", "../secret", "a.txt" },
        &.{ "diff", "src/../../secret", "a.txt" },
        &.{ "diff", "C:\\secret", "a.txt" },
    }) |args| {
        errdefer std.debug.print("args: {s} {s}\n", .{ args[0], args[1] });
        const class = try classify_args(arena, args);
        try testing.expect(class == .err);
        try testing.expect(std.mem.find(u8, class.err, "is blocked") != null);
        try testing.expect(std.mem.find(u8, class.err, "Next step:") != null);
    }
}

test "git ops: execute_args runs argv as given and returns git's exact output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const commit = [_][]const u8{
        "-c",     "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
        "commit", "-q",          "-m", "first subject",
    };
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "a.txt" }, &commit }) |argv| {
        const made = try git_run.run(arena, io, null, dir, argv, 4096);
        if (!made.success) return error.FixtureGitFailed;
    }

    const head = try git_run.run(arena, io, null, dir, &.{ "log", "-1", "--format=%ct %h" }, 4096);
    try testing.expect(head.success);
    const shown = try execute_args(
        arena,
        io,
        null,
        "/",
        dir,
        &.{ "show", "-s", "--format=%ct %h", "HEAD" },
    );
    try testing.expect(shown.ok);
    try testing.expectEqual(0, shown.exit);
    try testing.expectEqualStrings("show", shown.subcommand);
    try testing.expect(!shown.truncated);
    try testing.expectEqualStrings(head.output, shown.stdout);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, head.output, "\n"), shown.text);

    const exact = try execute_args(arena, io, null, dir, null, &.{
        "log", "-n", "5", "--format=%s|%an",
    });
    try testing.expect(exact.ok);
    try testing.expectEqualStrings("first subject|t\n", exact.stdout);
    try testing.expectEqualStrings("first subject|t", exact.text);

    const quiet = try execute_args(arena, io, null, dir, null, &.{ "diff", "--cached", "--stat" });
    try testing.expect(quiet.ok);
    try testing.expectEqualStrings("", quiet.stdout);
    try testing.expectEqualStrings("git diff: ok (no output)", quiet.text);

    const failed = try execute_args(arena, io, null, dir, null, &.{ "show", "no-such-rev" });
    try testing.expect(!failed.ok);
    try testing.expectEqual(128, failed.exit);
    try testing.expect(std.mem.startsWith(u8, failed.text, "git show failed (exit 128)\n"));

    // A blocked flag does not run git.
    const blocked = try execute_args(arena, io, null, dir, null, &.{ "-C", "/", "status" });
    try testing.expect(!blocked.ok);
    try testing.expectEqual(-1, blocked.exit);
    try testing.expect(
        std.mem.find(u8, blocked.text, "git: use dir=\"...\" instead of -C") != null,
    );

    // git.<verb> passes a display flag to git and returns the output as git wrote it.
    const input: Input = .{ .verb = .show, .flags = &.{ "-s", "--format=%ct %h" } };
    const plan = try validate(arena, input);
    try testing.expect(plan == .ok);
    try testing.expect(plan.ok.raw);
    const verb_shown = try execute(arena, io, null, dir, plan.ok, input);
    try testing.expect(verb_shown.ok);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, head.output, "\n"), verb_shown.text);
}

test "git ops: git.<verb> flags pass display flags and refuse blocked flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const log = try validate(arena, .{
        .verb = .log,
        .limit = 5,
        .rev = "main",
        .flags = &.{ "--oneline", "--date=short" },
    });
    try testing.expect(log == .ok);
    try testing.expect(log.ok.raw);
    try testing.expect(!log.ok.mutating);
    const want = [_][]const u8{
        "log",  "--no-color", "--no-show-signature", "-n5", "--format=%x01%h%x09%s",
        "main", "--oneline",  "--date=short",        "--",
    };
    try testing.expectEqual(want.len, log.ok.argv.len);
    for (want, log.ok.argv) |expected, actual| try testing.expectEqualStrings(expected, actual);

    const rev = try validate(arena, .{ .verb = .rev_parse, .flags = &.{"--symbolic-full-name"} });
    try testing.expect(rev == .ok);
    try testing.expectEqualStrings("--symbolic-full-name", rev.ok.argv[1]);

    const typed = try validate(arena, .{ .verb = .log, .flags = &.{"--no-merges"} });
    try testing.expect(typed == .ok);
    try testing.expect(!typed.ok.raw);

    for ([_]Input{
        .{ .verb = .status, .flags = &.{"-c"} },
        .{ .verb = .log, .flags = &.{"--git-dir=/tmp/x"} },
        .{ .verb = .diff, .flags = &.{"--exec-path=/tmp/x"} },
        .{ .verb = .diff, .flags = &.{"--output=/tmp/x"} },
        .{ .verb = .fetch, .flags = &.{"--upload-pack=sh"} },
    }) |bad| {
        const refused = try validate(arena, bad);
        try testing.expect(refused == .err);
        try testing.expect(std.mem.find(u8, refused.err, "is blocked") != null);
    }
    // A write verb takes no display flag.
    const write = try validate(arena, .{
        .verb = .add,
        .paths = &.{"a"},
        .flags = &.{"--oneline"},
    });
    try testing.expect(write == .err);
    try testing.expect(std.mem.find(u8, write.err, "unknown flag") != null);
}

test "git ops: a long output is cut at the line limit with a note" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short = try capped_lines(arena, "a\nb\nc", 3);
    try testing.expect(!short.cut);
    try testing.expectEqualStrings("a\nb\nc", short.text);
    const long = try capped_lines(arena, "a\nb\nc\nd", 2);
    try testing.expect(long.cut);
    try testing.expectEqualStrings(
        "a\nb\n… (cut: 2 of 4 lines shown)\n" ++
            "Next step: narrow the command (-n N, --stat, --name-only, a path), or read " ++
            "r.stdout for every line.",
        long.text,
    );
}

test "git ops: mutating stash is refused in linked worktrees, allowed in main" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main_dir = try std.fs.path.join(arena, &.{ base, "main" });
    const wt_dir = try std.fs.path.join(arena, &.{ base, "wt" });
    try tmp.dir.createDirPath(io, "main");

    // Initialize main repo with one commit and create a linked worktree.
    const setup_cmds = [_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "config", "user.name", "Test" },
        &.{ "config", "user.email", "t@example.com" },
    };
    for (setup_cmds) |argv| {
        const cap = try git_run.run_captured(arena, io, null, main_dir, argv, 4096, 10_000);
        try testing.expect(cap.success);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "main/a.txt", .data = "one\n" });
    const commit_cmds = [_][]const []const u8{
        &.{ "add", "a.txt" },
        &.{ "commit", "-qm", "init" },
        &.{ "worktree", "add", "-q", "-b", "wt-branch", wt_dir },
    };
    for (commit_cmds) |argv| {
        const cap = try git_run.run_captured(arena, io, null, main_dir, argv, 4096, 10_000);
        try testing.expect(cap.success);
    }
    try tmp.dir.createDirPath(io, "wt/sub");
    const wt_sub = try std.fs.path.join(arena, &.{ wt_dir, "sub" });
    try tmp.dir.symLink(io, wt_sub, "wt_link", .{ .is_directory = true });
    const wt_link = try std.fs.path.join(arena, &.{ base, "wt_link" });

    try testing.expect(!is_linked_worktree(io, main_dir));
    try testing.expect(is_linked_worktree(io, wt_dir));
    try testing.expect(is_linked_worktree(io, wt_sub));
    try testing.expect(is_linked_worktree(io, wt_link));
    // Main repo: mutating stash push and pop succeed.
    try tmp.dir.writeFile(io, .{ .sub_path = "main/a.txt", .data = "two\n" });
    const push_in: Input = .{ .verb = .stash, .action = "push", .message = "wip" };
    const push_plan = (try validate(arena, push_in)).ok;
    const main_push = try execute(arena, io, null, main_dir, push_plan, push_in);
    try testing.expect(main_push.ok);

    // Linked worktree: mutating typed stash actions are refused in both root and subdir.
    for ([_][]const u8{ "push", "pop", "apply", "drop" }) |act| {
        const in: Input = .{ .verb = .stash, .action = act };
        const plan = (try validate(arena, in)).ok;
        for ([_][]const u8{ wt_dir, wt_sub }) |d| {
            const res = try execute(arena, io, null, d, plan, in);
            try testing.expect(!res.ok);
            try testing.expectEqual(-1, res.exit);
            try testing.expect(std.mem.find(u8, res.text, "linked git worktree") != null);
        }
    }

    // Linked worktree: mutating execute_args stash forms (push/pop/apply/drop/clear) are refused.
    for ([_][]const []const u8{
        &.{"stash"},
        &.{ "stash", "push" },
        &.{ "stash", "pop" },
        &.{ "stash", "apply" },
        &.{ "stash", "drop" },
        &.{ "stash", "clear" },
    }) |argv| {
        const res = try execute_args(arena, io, null, wt_dir, null, argv);
        try testing.expect(!res.ok);
        try testing.expect(std.mem.find(u8, res.text, "linked git worktree") != null);
    }
    // Relative subdir and symlink into linked worktree are also refused.
    for ([_][2]?[]const u8{
        .{ wt_dir, "sub" },
        .{ wt_link, null },
    }) |pair| {
        const res = try execute_args(arena, io, null, pair[0].?, pair[1], &.{ "stash", "push" });
        try testing.expect(!res.ok);
        try testing.expect(std.mem.find(u8, res.text, "linked git worktree") != null);
    }

    // Linked worktree: read-only stash list and show are still allowed.
    const list_in: Input = .{ .verb = .stash, .action = "list" };
    const list_plan = (try validate(arena, list_in)).ok;
    const wt_list = try execute(arena, io, null, wt_dir, list_plan, list_in);
    try testing.expect(wt_list.ok);
    const show_in: Input = .{ .verb = .stash, .action = "show" };
    const show_plan = (try validate(arena, show_in)).ok;
    const wt_show = try execute(arena, io, null, wt_dir, show_plan, show_in);
    try testing.expect(wt_show.ok);
    const args_list = try execute_args(arena, io, null, wt_dir, null, &.{ "stash", "list" });
    try testing.expect(args_list.ok);

    // Main repo: pop cleans up the stash.
    const pop_in: Input = .{ .verb = .stash, .action = "pop" };
    const pop_plan = (try validate(arena, pop_in)).ok;
    const main_pop = try execute(arena, io, null, main_dir, pop_plan, pop_in);
    try testing.expect(main_pop.ok);
}
