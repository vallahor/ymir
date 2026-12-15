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
/// Never passes raw strings to git argv; every accepted flag maps to typed `Input` fields.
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
/// refused, or conflicting flags with actionable errors.
pub fn apply_flags(arena: Allocator, in: *Input) Allocator.Error!?[]const u8 {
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
            return try std.fmt.allocPrint(
                arena,
                "Error: git.{s}: unknown flag \"{s}\" (valid flags: {s}).\nNext step: {s}",
                .{ in.verb.name(), raw_flag, supported, in.verb.example_call() },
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
};

pub const ParseMode = enum { default, branches, tags, stashes, stash_show };

/// Validates all inputs for `in.verb` and builds the exact shell-free `argv` and policy spec.
/// Does not spawn any subprocess.
pub fn validate(arena: Allocator, raw_in: Input) Allocator.Error!Validation {
    var in = raw_in;
    if (try apply_flags(arena, &in)) |why| return .{ .err = why };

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
