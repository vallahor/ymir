//! Shell execution boundary hygiene: closed reasons for runtime command-shadowing hazards,
//! child-environment sanitization (`BASH_FUNC_*`, `BASH_ENV`, `ENV`, `CDPATH`, `GLOBIGNORE`,
//! `PROMPT_COMMAND`, `BASHOPTS`, and `PATH`), command-assignment checks, and the non-interactive
//! bash prologue.

const std = @import("std");

/// Closed reason set for shell boundary and runtime command-shadowing violations.
pub const ShadowReason = enum(u8) {
    exported_function,
    startup_env,
    shell_hook_env,
    alias_expansion,
    unsafe_path,
    interactive_shell,
};

pub const REASON_RULES = std.EnumArray(ShadowReason, []const u8).init(.{
    .exported_function = "shell_hygiene:exported_function",
    .startup_env = "shell_hygiene:startup_env",
    .shell_hook_env = "shell_hygiene:shell_hook_env",
    .alias_expansion = "shell_hygiene:alias_expansion",
    .unsafe_path = "shell_hygiene:unsafe_path",
    .interactive_shell = "shell_hygiene:interactive_shell",
});

pub const REASON_NOTES = std.EnumArray(ShadowReason, []const u8).init(.{
    .exported_function = "shadow_reason=exported_function",
    .startup_env = "shadow_reason=startup_env",
    .shell_hook_env = "shadow_reason=shell_hook_env",
    .alias_expansion = "shadow_reason=alias_expansion",
    .unsafe_path = "shadow_reason=unsafe_path",
    .interactive_shell = "shadow_reason=interactive_shell",
});

pub const REASON_WHYS = std.EnumArray(ShadowReason, []const u8).init(.{
    .exported_function = "exported shell function (BASH_FUNC_* or export -f) shadows commands",
    .startup_env = "shell startup file (BASH_ENV, ENV, or --rcfile) can hijack commands",
    .shell_hook_env = "shell hook variable (CDPATH, GLOBIGNORE, or PROMPT_COMMAND) alters lookups",
    .alias_expansion = "shell alias definition or expand_aliases can rewrite checked commands",
    .unsafe_path = "unsafe relative or empty PATH entry can shadow system utilities",
    .interactive_shell = "interactive shell flag loads startup files and enables aliases",
});

pub fn rule(reason: ShadowReason) []const u8 {
    return REASON_RULES.get(reason);
}

pub fn audit_note(reason: ShadowReason) []const u8 {
    return REASON_NOTES.get(reason);
}

pub fn why(reason: ShadowReason) []const u8 {
    return REASON_WHYS.get(reason);
}

pub fn parse_reason(word: []const u8) ?ShadowReason {
    return std.meta.stringToEnum(ShadowReason, word);
}

/// Environment variable names with shell execution-boundary semantics.
pub const EnvVar = enum(u8) {
    bash_env,
    posix_env,
    cdpath,
    globignore,
    prompt_command,
    bashopts,
    path,
};

const ENV_VARS = std.StaticStringMap(EnvVar).initComptime(.{
    .{ "BASH_ENV", .bash_env },
    .{ "ENV", .posix_env },
    .{ "CDPATH", .cdpath },
    .{ "GLOBIGNORE", .globignore },
    .{ "PROMPT_COMMAND", .prompt_command },
    .{ "BASHOPTS", .bashopts },
    .{ "PATH", .path },
});

const BashOpt = enum { expand_aliases };
const PathVarRef = enum { @"$PATH", @"${PATH}" };

pub const BASH_FUNC_PREFIX = "BASH_FUNC_";
pub const SAFE_DEFAULT_PATH = "/usr/bin:/bin";

/// Single-line non-interactive hygiene prologue prepended before checked bash commands.
/// Clears aliases, disables alias expansion, unsets startup/hook vars, and resets hashed paths.
pub const BASH_PROLOGUE =
    "unalias -a 2>/dev/null; " ++
    "shopt -u expand_aliases 2>/dev/null; " ++
    "unset BASH_ENV ENV CDPATH GLOBIGNORE PROMPT_COMMAND 2>/dev/null; " ++
    "hash -r 2>/dev/null; ";

pub fn env_var(name: []const u8) ?EnvVar {
    return ENV_VARS.get(name);
}

pub fn is_exported_func_name(name: []const u8) bool {
    return std.mem.startsWith(u8, name, BASH_FUNC_PREFIX);
}

/// True for `BASH_FUNC_<name>=...` words passed to `env` or as shell prefix assignments.
pub fn is_exported_func_assignment(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    return is_exported_func_name(word[0..eq]);
}

pub fn bashopts_enables_aliases(value: []const u8) bool {
    var parts = std.mem.splitScalar(u8, value, ':');
    while (parts.next()) |part| {
        if (std.meta.stringToEnum(BashOpt, part) == .expand_aliases) return true;
    }
    return false;
}

pub const SanitizedOpt = struct {
    changed: bool,
    /// Null when stripping removed every option and the variable should be unset.
    value: ?[]const u8,
};

/// Removes `expand_aliases` from a colon-separated `BASHOPTS` value.
pub fn sanitize_bashopts(
    arena: std.mem.Allocator,
    value: []const u8,
) error{OutOfMemory}!SanitizedOpt {
    if (!bashopts_enables_aliases(value)) return .{ .changed = false, .value = value };
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, value, ':');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (std.meta.stringToEnum(BashOpt, part) == .expand_aliases) continue;
        if (out.items.len > 0) try out.append(arena, ':');
        try out.appendSlice(arena, part);
    }
    return .{
        .changed = true,
        .value = if (out.items.len > 0) out.items else null,
    };
}

pub const SanitizedPath = struct {
    value: []const u8,
    changed: bool,
};

/// Strips empty segments (`::`, leading `:`, trailing `:`) and relative entries (`.`, `./bin`,
/// `bin`, `..`) from a POSIX `PATH` value. Falls back to `SAFE_DEFAULT_PATH` if nothing safe
/// remains.
pub fn sanitize_path(
    arena: std.mem.Allocator,
    value: []const u8,
) error{OutOfMemory}!SanitizedPath {
    if (value.len == 0) return .{ .value = SAFE_DEFAULT_PATH, .changed = true };
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var parts = std.mem.splitScalar(u8, value, ':');
    while (parts.next()) |segment| {
        if (segment.len == 0 or segment[0] != '/') {
            changed = true;
            continue;
        }
        if (out.items.len > 0) try out.append(arena, ':');
        try out.appendSlice(arena, segment);
    }
    if (!changed) return .{ .value = value, .changed = false };
    if (out.items.len == 0) return .{ .value = SAFE_DEFAULT_PATH, .changed = true };
    return .{ .value = out.items, .changed = true };
}

fn is_safe_home_prefix(segment: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, segment, "$HOME/"))
        segment["$HOME/".len..]
    else if (std.mem.startsWith(u8, segment, "${HOME}/"))
        segment["${HOME}/".len..]
    else
        return false;
    if (rest.len == 0) return false;
    var comps = std.mem.splitScalar(u8, rest, '/');
    while (comps.next()) |comp| {
        if (comp.len == 2 and comp[0] == '.' and comp[1] == '.') return false;
    }
    return true;
}

/// Validates a `PATH=...` assignment value inside a parsed shell command.
/// Permits absolute paths, `$PATH` / `${PATH}` (inheriting the sanitized child PATH),
/// `$HOME/...` / `${HOME}/...` without `..` traversal, and (when `safe_vars` is provided)
/// `$VAR` / `${VAR}` variables previously assigned safe path values in the same script;
/// rejects empty and relative segments.
pub fn is_safe_command_path(value: []const u8) bool {
    return is_safe_command_path_with(value, null);
}

fn is_safe_var_ref(
    segment: []const u8,
    safe_vars: *const std.StringHashMapUnmanaged(void),
) bool {
    if (segment.len < 2 or segment[0] != '$') return false;
    const name = if (segment.len >= 4 and segment[1] == '{' and segment[segment.len - 1] == '}')
        segment[2 .. segment.len - 1]
    else
        segment[1..];
    return name.len > 0 and safe_vars.contains(name);
}

pub fn is_safe_command_path_with(
    value: []const u8,
    safe_vars: ?*const std.StringHashMapUnmanaged(void),
) bool {
    if (value.len == 0) return false;
    var parts = std.mem.splitScalar(u8, value, ':');
    while (parts.next()) |segment| {
        if (segment.len == 0) return false;
        if (segment[0] == '/') continue;
        if (std.meta.stringToEnum(PathVarRef, segment) != null) continue;
        if (is_safe_home_prefix(segment)) continue;
        if (safe_vars) |vars| {
            if (is_safe_var_ref(segment, vars)) continue;
        }
        return false;
    }
    return true;
}

/// Classifies one `name=value` shell assignment for parse-time command shadowing.
pub fn classify_env_assignment(name: []const u8, value: []const u8) ?ShadowReason {
    return classify_env_assignment_with(name, value, null);
}

pub fn classify_env_assignment_with(
    name: []const u8,
    value: []const u8,
    safe_vars: ?*const std.StringHashMapUnmanaged(void),
) ?ShadowReason {
    if (is_exported_func_name(name)) return .exported_function;
    const known = env_var(name) orelse return null;
    return switch (known) {
        .bash_env, .posix_env => .startup_env,
        .cdpath, .globignore, .prompt_command => .shell_hook_env,
        .bashopts => if (bashopts_enables_aliases(value)) .alias_expansion else null,
        .path => if (!is_safe_command_path_with(value, safe_vars)) .unsafe_path else null,
    };
}

/// Classifies a raw `NAME=VALUE` shell word; null when the assignment is not hazardous.
pub fn classify_assignment_word(word: []const u8) ?ShadowReason {
    return classify_assignment_word_with(word, null);
}

pub fn classify_assignment_word_with(
    word: []const u8,
    safe_vars: ?*const std.StringHashMapUnmanaged(void),
) ?ShadowReason {
    const eq = std.mem.findScalar(u8, word, '=') orelse return null;
    if (eq == 0) return null;
    return classify_env_assignment_with(word[0..eq], word[eq + 1 ..], safe_vars);
}

pub const EnvPatch = struct {
    name: []const u8,
    /// Null unsets the variable from the child environment.
    value: ?[]const u8,
};

pub const EnvPlan = struct {
    changes: []const EnvPatch,
    reasons: std.EnumSet(ShadowReason),
};

/// Computes the minimal set of environment patches needed to enforce runtime shell hygiene on
/// an inherited `NAME=VALUE` slice. Duplicate entries for a patched variable collapse cleanly.
pub fn plan_env_sanitization(
    arena: std.mem.Allocator,
    env: []const []const u8,
    sanitize_posix_path: bool,
) error{OutOfMemory}!EnvPlan {
    var changes: std.ArrayList(EnvPatch) = .empty;
    var reasons: std.EnumSet(ShadowReason) = .empty;
    var seen_path = false;
    var seen_bashopts = false;
    var seen_var: std.EnumSet(EnvVar) = .empty;

    for (env) |entry| {
        const eq = std.mem.findScalar(u8, entry, '=');
        const name = entry[0 .. eq orelse entry.len];
        const value = if (eq) |at| entry[at + 1 ..] else "";
        if (is_exported_func_name(name)) {
            reasons.insert(.exported_function);
            try append_unique_unset(arena, &changes, name);
            continue;
        }
        const known = env_var(name) orelse continue;
        switch (known) {
            .bash_env, .posix_env => {
                reasons.insert(.startup_env);
                if (!seen_var.contains(known)) {
                    seen_var.insert(known);
                    try changes.append(arena, .{ .name = try arena.dupe(u8, name), .value = null });
                }
            },
            .cdpath, .globignore, .prompt_command => {
                reasons.insert(.shell_hook_env);
                if (!seen_var.contains(known)) {
                    seen_var.insert(known);
                    try changes.append(arena, .{ .name = try arena.dupe(u8, name), .value = null });
                }
            },
            .bashopts => {
                if (seen_bashopts) continue;
                const clean = try sanitize_bashopts(arena, value);
                if (clean.changed) {
                    seen_bashopts = true;
                    reasons.insert(.alias_expansion);
                    try changes.append(arena, .{
                        .name = "BASHOPTS",
                        .value = clean.value,
                    });
                }
            },
            .path => {
                if (!sanitize_posix_path or seen_path) continue;
                const clean = try sanitize_path(arena, value);
                if (clean.changed) {
                    seen_path = true;
                    reasons.insert(.unsafe_path);
                    try changes.append(arena, .{
                        .name = "PATH",
                        .value = clean.value,
                    });
                }
            },
        }
    }

    return .{
        .changes = changes.items,
        .reasons = reasons,
    };
}

fn append_unique_unset(
    arena: std.mem.Allocator,
    changes: *std.ArrayList(EnvPatch),
    name: []const u8,
) error{OutOfMemory}!void {
    for (changes.items) |existing| {
        if (existing.value == null and std.mem.eql(u8, existing.name, name)) return;
    }
    try changes.append(arena, .{
        .name = try arena.dupe(u8, name),
        .value = null,
    });
}

const testing = std.testing;

test "shell hygiene: sanitize_path strips empty and relative segments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const clean = try sanitize_path(a, "/usr/local/bin:/usr/bin:/bin");
    try testing.expect(!clean.changed);
    try testing.expectEqualStrings("/usr/local/bin:/usr/bin:/bin", clean.value);

    const dot = try sanitize_path(a, ".:/usr/bin:/bin");
    try testing.expect(dot.changed);
    try testing.expectEqualStrings("/usr/bin:/bin", dot.value);

    const empty_mid = try sanitize_path(a, "/usr/bin::/bin");
    try testing.expect(empty_mid.changed);
    try testing.expectEqualStrings("/usr/bin:/bin", empty_mid.value);

    const edge_colons = try sanitize_path(a, ":/usr/bin:./local:bin:/bin:");
    try testing.expect(edge_colons.changed);
    try testing.expectEqualStrings("/usr/bin:/bin", edge_colons.value);

    const only_bad = try sanitize_path(a, ".:./bin::");
    try testing.expect(only_bad.changed);
    try testing.expectEqualStrings(SAFE_DEFAULT_PATH, only_bad.value);

    const empty = try sanitize_path(a, "");
    try testing.expect(empty.changed);
    try testing.expectEqualStrings(SAFE_DEFAULT_PATH, empty.value);
}

test "shell hygiene: plan_env_sanitization strips functions, startup vars, hooks, aliases, PATH" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const env = [_][]const u8{
        "HOME=/u/tester",
        "BASH_FUNC_echo%%=() { echo hijacked; }",
        "BASH_FUNC_ls()=() { echo hijacked; }",
        "BASH_ENV=/tmp/startup.sh",
        "ENV=/tmp/shrc",
        "CDPATH=/tmp/decoy",
        "GLOBIGNORE=*",
        "PROMPT_COMMAND=evil",
        "BASHOPTS=cmdhist:expand_aliases:extglob",
        "PATH=.:/usr/bin::./bin:/bin",
    };
    const plan = try plan_env_sanitization(a, &env, true);
    try testing.expect(plan.reasons.contains(.exported_function));
    try testing.expect(plan.reasons.contains(.startup_env));
    try testing.expect(plan.reasons.contains(.shell_hook_env));
    try testing.expect(plan.reasons.contains(.alias_expansion));
    try testing.expect(plan.reasons.contains(.unsafe_path));

    var saw_path = false;
    var saw_bashopts = false;
    var unset_count: usize = 0;
    for (plan.changes) |patch| {
        if (env_var(patch.name)) |known| switch (known) {
            .path => {
                try testing.expectEqualStrings("/usr/bin:/bin", patch.value.?);
                saw_path = true;
            },
            .bashopts => {
                try testing.expectEqualStrings("cmdhist:extglob", patch.value.?);
                saw_bashopts = true;
            },
            .bash_env, .posix_env, .cdpath, .globignore, .prompt_command => {
                try testing.expect(patch.value == null);
                unset_count += 1;
            },
        } else {
            try testing.expect(is_exported_func_name(patch.name));
            try testing.expect(patch.value == null);
            unset_count += 1;
        }
    }
    try testing.expect(saw_path);
    try testing.expect(saw_bashopts);
    try testing.expectEqual(@as(usize, 7), unset_count);

    // Clean environment produces zero patches and empty reasons.
    const clean = try plan_env_sanitization(a, &.{
        "HOME=/u/tester",
        "PATH=/usr/bin:/bin",
        "BASHOPTS=cmdhist:extglob",
    }, true);
    try testing.expectEqual(@as(usize, 0), clean.changes.len);
    try testing.expectEqual(@as(usize, 0), clean.reasons.count());
}

test "shell hygiene: command path validation allows absolute and PATH/HOME refs, rejects relative" {
    try testing.expect(is_safe_command_path("/usr/local/bin:/usr/bin:/bin"));
    try testing.expect(is_safe_command_path("/opt/bin:$PATH"));
    try testing.expect(is_safe_command_path("$PATH:/opt/bin"));
    try testing.expect(is_safe_command_path("${HOME}/.local/bin:${PATH}"));
    try testing.expect(is_safe_command_path("$HOME/.cargo/bin:$PATH"));

    try testing.expect(!is_safe_command_path(""));
    try testing.expect(!is_safe_command_path(".:$PATH"));
    try testing.expect(!is_safe_command_path("$PATH:."));
    try testing.expect(!is_safe_command_path("./bin:$PATH"));
    try testing.expect(!is_safe_command_path("bin:/usr/bin"));
    try testing.expect(!is_safe_command_path(":/usr/bin"));
    try testing.expect(!is_safe_command_path("/usr/bin:"));
    try testing.expect(!is_safe_command_path("/usr/bin::/bin"));
    try testing.expect(!is_safe_command_path("$PWD:$PATH"));
    try testing.expect(!is_safe_command_path("$HOME/../bin:$PATH"));
}

test "shell hygiene: ShadowReason enum round-trips and maps to distinct rules and notes" {
    for (std.enums.values(ShadowReason)) |reason| {
        try testing.expectEqual(reason, parse_reason(@tagName(reason)).?);
        try testing.expect(std.mem.startsWith(u8, rule(reason), "shell_hygiene:"));
        try testing.expect(std.mem.startsWith(u8, audit_note(reason), "shadow_reason="));
        try testing.expect(why(reason).len > 0);
    }
    try testing.expect(parse_reason("unknown_reason") == null);
}
