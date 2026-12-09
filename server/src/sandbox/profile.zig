//! The kernel matches resolved paths. Keep unverified denials for display, but verify them
//! before passing a profile to the kernel.
//!
//! A profile borrows its slices; `build` fills one from the session's roots and the policy's
//! denials into an arena that the caller owns.

const Profile = @This();

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const paths = @import("../platform/paths.zig");
const process = @import("../process/root.zig");
const bash = @import("../policy/bash.zig");
const level = @import("level.zig");

/// The writable trees: the workspace, the session's temp folder, the shared temp folders
/// and the tool caches.
write_roots: []const []const u8 = &.{},
/// The writable trees the session named (`Inputs.write`, real), for the refusal line; empty:
/// `write_roots`.
write_named: []const []const u8 = &.{},
/// Read-only trees under the write roots (git hooks and config) and writable ones again.
write_rules: []const Rule = &.{},
hide: []const Hide = &.{},
deny: []const Deny = &.{},
/// The sandboxed program's own trees: writable with their `name.*` siblings, never hidden.
own: []const []const u8 = &.{},
/// Accepted input spellings for selection when a hidden target becomes verifiable.
own_names: []const []const u8 = &.{},
/// Paths inside the hidden trees that the process may use again, written after the hides: a
/// model proxy's own session folder inside ymir's state, the bridge binary it starts.
reveal: []const Reveal = &.{},
/// Unix sockets no process may connect to (the ssh agent signs as the user).
sockets_deny: []const []const u8 = &.{},
/// Path prefixes (not trees) of Unix sockets no process may connect to: the MCP sockets of
/// other ymir sessions. Under bwrap without `read_roots`, each prefix's parent folder is hidden
/// with a fresh tmpfs before `reveal` and `sockets_allow`.
socket_prefixes_deny: []const []const u8 = &.{},
/// Unix sockets the process may connect to after every socket denial: a model proxy's own MCP
/// socket.
sockets_allow: []const []const u8 = &.{},
/// The trees the process may read besides the write roots, its own trees and the reveals;
/// null: every path but the hides and denials. A model proxy reads only these.
read_roots: ?[]const []const u8 = null,
/// Keep the names as well as the targets: a link can move before the next launch.
source: ?LaunchSource = null,
/// Folders and links on the way to a hidden, denied or read-only path: a move of one of
/// them would take the path out from under its rule (Seatbelt rules follow the path).
guarded: []const []const u8 = &.{},
/// The directory entries of protected files, including aliases and missing parents.
protected_entries: []const []const u8 = &.{},
/// The existing targets protected by build, paired with Inputs.read_only_files.
read_only_targets: []const []const u8 = &.{},
/// Linux pins these writable ancestors with self bind mounts.
mount_guards: []const Rule = &.{},
net: Net = .{},
limits: Limits = .{},
/// The environment keys the process gets; null: every key the caller passes.
env_allow: ?[]const []const u8 = null,
/// Every path is writable but the rules and denials (sandbox levels `open` and the floor
/// steps); false: only the write roots and own trees.
writes_open: bool = false,

const LaunchSource = struct {
    io: std.Io,
    names: []const []const u8,
    unresolved: bool,
    retry: ?Retry,
};

const Retry = struct {
    names: []const []const u8,
    raw: []const []const u8,
    files: []const []const u8,
    file_retries: []const []const u8,
    home: []const u8,
};

fn copy_names(arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![][]const u8 {
    const owned = try arena.alloc([]const u8, names.len);
    for (names, owned) |name, *copy| copy.* = try arena.dupe(u8, name);
    return owned;
}

pub fn set_own(profile: *Profile, trees: []const []const u8, names: []const []const u8) void {
    assert(trees.len == names.len);
    profile.own = trees;
    profile.own_names = names;
}

pub const ResolveError = error{ OutOfMemory, PathUnresolved };
pub const PathError = ResolveError || error{NotAbsolute};

/// Freeze the socket targets for one launch. The key and backend use the same snapshot.
pub fn for_launch(profile: Profile, arena: std.mem.Allocator) ResolveError!Profile {
    const source = profile.source orelse return profile;
    var snapshot = profile;
    snapshot.source = null;
    var verified: Verified = .empty;
    const sockets = try arena.alloc([]const u8, source.names.len);
    for (source.names, sockets) |name, *target| {
        target.* = try cached_path(arena, source.io, name, &verified);
    }
    snapshot.sockets_deny = sockets;
    if (source.retry) |retry| {
        refresh_denials(arena, source.io, &snapshot, retry, &verified) catch |err| switch (err) {
            error.TooManyEntries, error.PathUnresolved => return error.PathUnresolved,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    return snapshot;
}

pub const Limits = process.Child.Limits;

/// The network of a sandboxed process, from closed to open: `off` (none), `localhost` (only
/// local addresses), `allowlist` (only the proxy, which allows the listed hosts), `on` (open).
pub const NetMode = enum {
    off,
    localhost,
    allowlist,
    on,

    pub fn parse(text: []const u8) ?NetMode {
        return std.meta.stringToEnum(NetMode, text);
    }
};

/// An ordered rule on a tree under the write roots: a later rule wins.
pub const Rule = struct {
    retry_name: ?[]const u8 = null,
    path: []const u8,
    write: bool,
};

/// A tree that a `deny file.write` (`read` false) or `deny file.read` (`read` true: no read and
/// no write) rule denies. `why` names the rule and its layer for the refusal's hint line.
pub const Deny = struct {
    retry_name: ?[]const u8 = null,
    path: []const u8,
    read: bool,
    why: []const u8,
};

/// A path no process may read or write: a tree, or one file.
pub const Hide = struct {
    retry_name: ?[]const u8 = null,
    path: []const u8,
    tree: bool,
};

/// A path that a later rule opens again after the hides: readable, and writable when `write`.
pub const Reveal = struct {
    path: []const u8,
    write: bool,
};

pub const Net = struct {
    mode: NetMode = .allowlist,
    /// The proxy's ports on 127.0.0.1; 0 when the proxy did not start.
    http_port: u16 = 0,
    socks_port: u16 = 0,
    /// The shell's own proxy token: it names the shell to the proxy.
    token: []const u8 = "",
    /// The proxy's Unix socket (Linux: bwrap binds it for the relay); empty: none.
    socket: []const u8 = "",

    /// The mode the process gets: an allowlist without a proxy is the closed `localhost`.
    pub fn effective(net: Net) NetMode {
        if (net.mode == .allowlist and (net.http_port == 0 or net.socks_port == 0))
            return .localhost;
        return net.mode;
    }
};

/// A hash of every field: the shell pool keeps shells of one profile apart.
pub fn key(profile: *const Profile) u64 {
    var hasher: std.hash.Wyhash = .init(0x79_6d_69_72);
    hash_list(&hasher, profile.write_roots);
    for (profile.write_rules) |rule| {
        hash_text(&hasher, rule.path);
        hasher.update(&.{@intFromBool(rule.write)});
    }
    hasher.update("|");
    for (profile.hide) |hide| {
        hash_text(&hasher, hide.path);
        hasher.update(&.{@intFromBool(hide.tree)});
    }
    hasher.update("|");
    for (profile.deny) |deny| {
        hash_text(&hasher, deny.path);
        hasher.update(&.{@intFromBool(deny.read)});
    }
    hasher.update("|");
    for (profile.reveal) |item| {
        hash_text(&hasher, item.path);
        hasher.update(&.{@intFromBool(item.write)});
    }
    hasher.update("|");
    hash_list(&hasher, profile.own);
    hash_list(&hasher, profile.sockets_deny);
    hash_list(&hasher, profile.socket_prefixes_deny);
    hash_list(&hasher, profile.sockets_allow);
    if (profile.read_roots) |roots| hash_list(&hasher, roots) else hasher.update("*");
    hash_list(&hasher, profile.guarded);
    hash_list(&hasher, profile.protected_entries);
    for (profile.mount_guards) |rule| {
        hash_text(&hasher, rule.path);
        hasher.update(&.{@intFromBool(rule.write)});
    }
    hasher.update(&.{@backingInt(profile.net.effective())});
    hasher.update(std.mem.asBytes(&profile.net.http_port));
    hasher.update(std.mem.asBytes(&profile.net.socks_port));
    hash_text(&hasher, profile.net.token);
    hash_text(&hasher, profile.net.socket);
    hasher.update(std.mem.asBytes(&profile.limits.file_size_bytes));
    hasher.update(std.mem.asBytes(&profile.limits.cpu_seconds));
    hasher.update(std.mem.asBytes(&profile.limits.processes));
    hasher.update(std.mem.asBytes(&profile.limits.memory_bytes));
    if (profile.env_allow) |keys| hash_list(&hasher, keys) else hasher.update("*");
    hasher.update(&.{@intFromBool(profile.writes_open)});
    return hasher.final();
}

/// True when `path` is in a write root (or an own tree) and no later read-only rule or
/// denial takes it back.
pub fn writable(profile: *const Profile, path: []const u8) bool {
    var result = profile.writes_open;
    for (profile.write_roots) |root| {
        if (in_tree(path, root)) result = true;
    }
    for (profile.own) |root| {
        if (in_tree(path, root)) result = true;
    }
    for (profile.write_rules) |rule| {
        if (in_tree(path, rule.path)) result = rule.write;
    }
    for (profile.deny) |deny| {
        if (in_tree(path, deny.path)) result = false;
    }
    return result;
}

fn hash_text(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(text);
    hasher.update(&.{0});
}

fn hash_list(hasher: *std.hash.Wyhash, items: []const []const u8) void {
    for (items) |item| hash_text(hasher, item);
    hasher.update("|");
}

const SEPARATOR = std.fs.path.sep;

/// True when `path` is `tree` or inside it (both real, absolute paths).
pub fn in_tree(path: []const u8, tree: []const u8) bool {
    if (!std.mem.startsWith(u8, path, tree)) return false;
    if (path.len == tree.len) return true;
    if (tree.len > 0 and tree[tree.len - 1] == SEPARATOR) return true;
    assert(tree.len < path.len);
    return path[tree.len] == SEPARATOR or path[tree.len] == '/';
}

/// The tree an absolute path glob of a deny rule names exactly, or null. Seatbelt and bwrap
/// deny trees, not globs: a literal path that is not a folder, or `<literal>/**`. Any other
/// glob (`**/.env`, `src/*.key`, `a/*/b/**`) would deny a wider tree than the rule says, so it
/// stays with the code check. A literal folder names the folder only, not what is in it.
pub fn glob_tree(glob: []const u8, folder: bool) ?[]const u8 {
    if (!std.fs.path.isAbsolute(glob)) return null;
    const suffix = "/**";
    const literal = if (std.mem.endsWith(u8, glob, suffix))
        glob[0 .. glob.len - suffix.len]
    else
        glob;
    if (literal.len == 0 or std.mem.eql(u8, literal, "/")) return null;
    if (std.mem.findAny(u8, literal, "*?[{|") != null) return null;
    if (literal.len == glob.len and folder) return null;
    return literal;
}

/// A deny rule of the policy, its pattern already expanded (`~`, named sets) to an absolute
/// glob. The policy module gives these; the profile keeps the ones that name a tree.
pub const DenyPattern = struct {
    pattern: []const u8,
    read: bool,
    why: []const u8,
};

/// What `build` needs: the session's trees and the policy's lists. Paths may be links or
/// missing; `build` resolves them.
pub const Inputs = struct {
    /// The writable trees of the session (the workspace and its private temp folder).
    write: []const []const u8,
    /// The user's home folder (tool caches, the guard stops below it); empty: none.
    home: []const u8 = "",
    /// The system temp folder (writable for compilers and tools); empty: none.
    temp: []const u8 = "",
    /// Read-only trees under the write roots past the git ones (ymir's state in a project).
    rules: []const Rule = &.{},
    /// Files whose contents, names and enclosing directories the shell must not replace.
    read_only_files: []const []const u8 = &.{},
    /// The floor's paths (`@ymir_state`, `@secrets`) and other trees to hide.
    hide: []const Hide = &.{},
    deny: []const DenyPattern = &.{},
    own: []const []const u8 = &.{},
    sockets_deny: []const []const u8 = &.{},
    net: Net = .{},
    limits: Limits = .{},
    env_allow: ?[]const []const u8 = null,
    /// See `Profile.writes_open`.
    writes_open: bool = false,
    /// The home's tool caches (`CACHE_TREES`) are write roots.
    caches: bool = true,
};

/// The network mode of a sandbox level's cap over the `sandbox_net` setting.
pub fn level_net(cap: level.NetCap, setting: NetMode) NetMode {
    return switch (cap) {
        .open => .on,
        .setting => setting,
        .allowlist_most => if (setting == .on) .allowlist else setting,
        .closed => .off,
    };
}

/// Home-relative trees that development tools write their caches to.
pub const CACHE_TREES = [_][]const u8{ ".cache", "Library/Caches", ".npm", ".cargo", "go/pkg" };

/// The most entries of one list in a profile. Seatbelt's compile time grows fast with the
/// rule count (about 6 ms for an empty profile, +2.5 ms at 80 hidden paths), so the lists stay
/// short; the code check covers what does not fit.
pub const LIST_MAX = 128;
/// The most folders above one path that the guard walks.
const DEPTH_MAX = 64;
/// The most folders above a revealed or readable path whose metadata Seatbelt gives back
/// (`write_ancestors`): a deeper path is refused (`check_depth`), not opened in part.
pub const ANCESTORS_MAX = 64;

/// The system trees a process with `read_roots` reads: programs, libraries, the system
/// configuration and devices. User folders are not in the list. macOS: `/etc`, `/var` and
/// `/tmp` are links at the root; the entry opens the link, not the folder it names.
pub const SYSTEM_READS: []const []const u8 = switch (builtin.os.tag) {
    .macos => &.{
        "/System",         "/usr",                "/bin", "/sbin", "/Library", "/private/etc",
        "/private/var/db", "/private/var/select", "/dev", "/etc",  "/var",     "/tmp",
    },
    else => &.{
        "/usr", "/bin", "/sbin", "/lib", "/lib64", "/lib32", "/etc", "/run/systemd/resolve",
    },
};

/// The number of folders above `path` (an absolute path): its components.
fn ancestor_count(path: []const u8) u32 {
    var current = path;
    var count: u32 = 0;
    while (std.fs.path.dirname(current)) |parent| {
        if (count > ANCESTORS_MAX) break;
        current = parent;
        count += 1;
    }
    return count;
}

/// Refuses a profile with a revealed, readable or own path more than `ANCESTORS_MAX` folders
/// deep: Seatbelt would not give the metadata of the folders above it back.
pub fn check_depth(profile: *const Profile) error{PathTooDeep}!void {
    for (profile.reveal) |item| {
        if (ancestor_count(item.path) > ANCESTORS_MAX) return error.PathTooDeep;
    }
    const lists = [_][]const []const u8{
        profile.read_roots orelse &.{}, profile.write_roots, profile.own,
    };
    for (lists) |list| {
        for (list) |path| {
            if (ancestor_count(path) > ANCESTORS_MAX) return error.PathTooDeep;
        }
    }
}
/// The most linked worktrees whose `config.worktree` stays read-only.
const WORKTREES_MAX = 64;

pub const BuildError = error{ OutOfMemory, TooManyEntries, PathUnresolved };

/// A profile from the session's trees and policy: the paths checked, the shared temp
/// folders and caches added, git's hooks and config kept read-only inside a writable `.git`,
/// the deny rules that name a tree lowered to denials, and the guarded folders computed.
pub fn build(arena: std.mem.Allocator, io: std.Io, inputs: Inputs) BuildError!Profile {
    // Guard reconstruction retains each input hide, even one exempted by an own tree.
    if (inputs.hide.len > LIST_MAX) return error.TooManyEntries;
    var raw_count = inputs.hide.len;
    for (inputs.rules) |rule| {
        if (rule.write) continue;
        if (raw_count == LIST_MAX) return error.TooManyEntries;
        raw_count += 1;
    }
    var unresolved: std.ArrayList([]const u8) = .empty;
    var write: std.ArrayList([]const u8) = .empty;
    var named: std.ArrayList([]const u8) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    for (inputs.write) |root| {
        const real = try grant_path(arena, io, root) orelse continue;
        try append_unique(arena, &write, real);
        try append_unique(arena, &named, real);
        try git_rules(arena, io, real, &rules);
    }
    if (inputs.temp.len > 0) {
        if (try grant_path(arena, io, inputs.temp)) |temp| {
            try append_unique(arena, &write, temp);
            // macOS: the per-user folder above T/ holds C/ (clang and swift caches).
            if (builtin.os.tag == .macos) {
                if (std.fs.path.dirname(temp)) |parent| try append_unique(arena, &write, parent);
            }
        }
    }
    if (builtin.os.tag != .windows) {
        if (exists(io, "/tmp")) {
            if (try grant_path(arena, io, "/tmp")) |temp| try append_unique(arena, &write, temp);
        }
    }
    var home: []const u8 = "";
    if (inputs.home.len > 0) {
        home = try grant_path(arena, io, inputs.home) orelse "";
        if (home.len > 0 and inputs.caches) {
            for (CACHE_TREES) |tree| {
                const path = try std.fs.path.join(arena, &.{ home, tree });
                if (!exists(io, path)) continue;
                const cache = try grant_path(arena, io, path) orelse continue;
                try append_unique(arena, &write, cache);
            }
        }
    }
    for (inputs.rules) |rule| {
        const entry: DenialPath = if (rule.write)
            .{ .path = try grant_path(arena, io, rule.path) orelse continue }
        else
            try marked_path(arena, io, rule.path, &unresolved);
        if (rules.items.len == LIST_MAX) return error.TooManyEntries;
        try rules.append(arena, .{
            .path = entry.path,
            .retry_name = entry.retry_name,
            .write = rule.write,
        });
    }

    if (inputs.read_only_files.len > LIST_MAX) return error.TooManyEntries;
    const targets = try arena.alloc([]const u8, inputs.read_only_files.len);
    @memset(targets, "");
    var file_retries: std.ArrayList([]const u8) = .empty;
    var protected: std.ArrayList([]const u8) = .empty;
    const protected_start = rules.items.len;
    files: for (inputs.read_only_files, targets) |path, *target| {
        if (!std.fs.path.isAbsolute(path)) continue;
        target.* = paths.real_path(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        const entry: DenialPath = if (target.len != 0)
            .{ .path = target.* }
        else
            try marked_path(arena, io, path, &unresolved);
        for (rules.items[protected_start..]) |rule| {
            if ((rule.retry_name == null) != (entry.retry_name == null)) continue;
            if (std.mem.eql(u8, rule.path, entry.path)) continue :files;
        }
        if (rules.items.len == LIST_MAX) return error.TooManyEntries;
        if (entry.retry_name) |name| try file_retries.append(arena, name);
        try append_unique(arena, &protected, entry.path);
        try rules.append(arena, .{
            .path = entry.path,
            .retry_name = entry.retry_name,
            .write = false,
        });
    }

    var own: std.ArrayList([]const u8) = .empty;
    var own_names: std.ArrayList([]const u8) = .empty;
    for (inputs.own) |tree| {
        const real = try grant_path(arena, io, tree) orelse continue;
        if (own.items.len == LIST_MAX) return error.TooManyEntries;
        try own.append(arena, real);
        try own_names.append(arena, tree);
    }
    var hide: std.ArrayList(Hide) = .empty;
    for (inputs.hide) |item| {
        const entry = try marked_path(arena, io, item.path, &unresolved);
        // A grant through an alias must not exempt the real tree from a separate hide.
        if (entry.retry_name == null and is_own(own_names.items, entry.path)) continue;
        try hide.append(arena, .{
            .path = entry.path,
            .retry_name = entry.retry_name,
            .tree = item.tree,
        });
    }
    var deny: std.ArrayList(Deny) = .empty;
    for (inputs.deny) |item| {
        const folder = is_folder(io, item.pattern);
        const tree = glob_tree(item.pattern, folder) orelse continue;
        if (deny.items.len == LIST_MAX) return error.TooManyEntries;
        const entry = try marked_path(arena, io, tree, &unresolved);
        try deny.append(arena, .{
            .path = entry.path,
            .retry_name = entry.retry_name,
            .read = item.read,
            .why = item.why,
        });
    }
    if (inputs.sockets_deny.len > LIST_MAX) return error.TooManyEntries;
    const names = try copy_names(arena, inputs.sockets_deny);
    const sockets = try arena.alloc([]const u8, names.len);
    var socket_errors: std.ArrayList([]const u8) = .empty;
    for (names, sockets) |name, *socket| {
        socket.* = try denial_path(arena, io, name, &socket_errors);
    }

    var profile: Profile = .{
        .write_roots = write.items,
        .write_named = named.items,
        .write_rules = rules.items,
        .hide = hide.items,
        .deny = deny.items,
        .sockets_deny = sockets,
        .read_only_targets = targets,
        .net = inputs.net,
        .limits = inputs.limits,
        .env_allow = inputs.env_allow,
        .writes_open = inputs.writes_open,
    };
    profile.set_own(own.items, try copy_names(arena, own_names.items));
    assert(profile.write_roots.len <= LIST_MAX);
    assert(profile.deny.len <= LIST_MAX);
    var raw: std.ArrayList([]const u8) = .empty;
    for (inputs.hide) |item| try raw.append(arena, item.path);
    for (inputs.rules) |rule| {
        if (!rule.write) try raw.append(arena, rule.path);
    }
    profile.guarded = try guarded_folders(arena, io, &profile, raw.items, home, &unresolved, null);
    if (protected.items.len != 0) try protect_file_entries(
        arena,
        io,
        &profile,
        inputs.read_only_files,
        protected.items,
        null,
    );
    if (names.len != 0 or unresolved.items.len != 0) profile.source = .{
        .io = io,
        .names = names,
        .unresolved = socket_errors.items.len != 0 or unresolved.items.len != 0,
        .retry = if (unresolved.items.len == 0) null else .{
            .names = unresolved.items,
            .raw = try copy_names(arena, raw.items),
            .file_retries = file_retries.items,
            .files = try copy_names(arena, inputs.read_only_files),
            .home = home,
        },
    };
    return profile;
}

/// The most bytes of a `.git` file (`gitdir: <path>`) that `session_trees` reads.
const GIT_FILE_MAX = 4096;

/// The writable trees and the ordered rules of a session's shells (`Inputs.write` and
/// `Inputs.rules`).
pub const Trees = struct {
    write: []const []const u8,
    rules: []const Rule,
    /// The folder of the subagents' worktrees, writable for the project session; empty: none
    /// (a subagent session).
    others: []const u8 = "",
};

/// The write side of a session profile at `lvl`: the writable trees and rules
/// (`level_trees`), open writes, the tool caches and the environment allowlist. The caller
/// adds the rest of the inputs.
pub fn level_inputs(
    arena: std.mem.Allocator,
    lvl: level.Level,
    trees: Trees,
    scratch: []const u8,
) error{OutOfMemory}!Inputs {
    const shape = lvl.shape();
    const kept = try level_trees(arena, trees, shape.writes, scratch);
    return .{
        .write = kept.write,
        .rules = kept.rules,
        .writes_open = shape.writes == .anywhere,
        .caches = shape.caches,
        .env_allow = switch (shape.env) {
            .whole => null,
            .allowlist => &level.ENV_ALLOW,
        },
    };
}

/// The session trees a level's writes keep.
fn level_trees(
    arena: std.mem.Allocator,
    trees: Trees,
    writes: level.Writes,
    scratch: []const u8,
) error{OutOfMemory}!Trees {
    const scratch_list = try arena.dupe([]const u8, &.{scratch});
    switch (writes) {
        .anywhere, .standard => return trees,
        .project => {
            // The project only: the subagents' worktrees stay read-only.
            if (trees.others.len == 0) return trees;
            var write: std.ArrayList([]const u8) = .empty;
            for (trees.write) |tree| {
                if (!std.mem.eql(u8, tree, trees.others)) try write.append(arena, tree);
            }
            var rules: std.ArrayList(Rule) = .empty;
            for (trees.rules) |rule| {
                const opens_others = rule.write and std.mem.eql(u8, rule.path, trees.others);
                if (!opens_others) try rules.append(arena, rule);
            }
            return .{ .write = write.items, .rules = rules.items };
        },
        .scratch => {
            // The scratch folder only: every other write rule (the project, the subagents'
            // worktrees) goes; the read-only rules stay.
            var rules: std.ArrayList(Rule) = .empty;
            for (trees.rules) |rule| {
                const kept = !rule.write or std.mem.eql(u8, rule.path, scratch);
                if (kept) try rules.append(arena, rule);
            }
            return .{
                .write = scratch_list[0..if (scratch.len == 0) 0 else 1],
                .rules = rules.items,
            };
        },
    }
}

/// Project-ignored build output folders under a reviewer's read root that declared test
/// and check runs may write to. Source trees and `.git` stay read-only.
pub const ReviewerBuildDir = enum {
    zig_cache,
    zig_out,
    target,
    build,
    _build,
    pytest_cache,
    mypy_cache,
    ruff_cache,
    cache,
    gradle,
    next,
    dist,
    out,

    pub fn name(dir: ReviewerBuildDir) []const u8 {
        return switch (dir) {
            .zig_cache => ".zig-cache",
            .zig_out => "zig-out",
            .target => "target",
            .build => "build",
            ._build => "_build",
            .pytest_cache => ".pytest_cache",
            .mypy_cache => ".mypy_cache",
            .ruff_cache => ".ruff_cache",
            .cache => ".cache",
            .gradle => ".gradle",
            .next => ".next",
            .dist => "dist",
            .out => "out",
        };
    }
};

/// The writable trees of a reviewer whose read root is `cwd`: its temp/scratch folder and
/// the project's standard build output folders (`ReviewerBuildDir`) under the read root.
/// The read root itself and `.git` stay read-only.
pub fn reviewer_trees(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    scratch: []const u8,
) BuildError!Trees {
    const top = try git_top(arena, io, cwd);
    const main = if (top.common.len > 0 and
        std.mem.eql(u8, std.fs.path.basename(top.common), ".git"))
        std.fs.path.dirname(top.common) orelse top.root
    else
        top.root;
    const state = try std.fs.path.join(arena, &.{ main, paths.STATE_FOLDER, "local" });
    var write: std.ArrayList([]const u8) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    try rules.append(arena, .{ .path = state, .write = false });
    if (!std.mem.eql(u8, top.root, main)) try rules.append(arena, .{
        .path = try std.fs.path.join(arena, &.{ top.root, paths.STATE_FOLDER, "local" }),
        .write = false,
    });
    if (scratch.len > 0) {
        try write.append(arena, scratch);
        try rules.append(arena, .{ .path = scratch, .write = true });
    }
    for (std.enums.values(ReviewerBuildDir)) |dir| {
        const path = try std.fs.path.join(arena, &.{ top.root, dir.name() });
        try write.append(arena, path);
        try rules.append(arena, .{ .path = path, .write = true });
    }
    if (top.common.len > 0) {
        try rules.append(arena, .{ .path = top.common, .write = false });
    }
    return .{
        .write = write.items,
        .rules = rules.items,
        .others = "",
    };
}

/// The trees of a session whose root is `cwd` (a project or one of its worktrees), with its
/// scratch folder (empty: none). The git top of `cwd` and git's common dir are writable
/// (commits from a worktree). ymir's state (`<main>/.ymir/local`) stays read-only, except the
/// worktrees folder (the project's session: merges) or the session's own worktree (a subagent),
/// and the scratch folder. A worktree's own `.ymir/local` stays read-only. In the common dir,
/// git's hooks and config stay read-only. A missing hooks folder is made first: bwrap binds
/// only existing paths. If it cannot be made, the whole common dir stays read-only.
pub fn session_trees(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    scratch: []const u8,
    run_dir: []const u8,
) BuildError!Trees {
    const top = try git_top(arena, io, cwd);
    const main = if (top.common.len > 0 and
        std.mem.eql(u8, std.fs.path.basename(top.common), ".git"))
        std.fs.path.dirname(top.common) orelse top.root
    else
        top.root;
    const project = std.mem.eql(u8, top.root, main);
    const git_open = top.common.len > 0 and try make_hooks(arena, io, top.common);
    const state = try std.fs.path.join(arena, &.{ main, paths.STATE_FOLDER, "local" });
    const worktrees = try std.fs.path.join(arena, &.{ state, "worktrees" });
    var write: std.ArrayList([]const u8) = .empty;
    var rules: std.ArrayList(Rule) = .empty;
    try write.append(arena, top.root);
    if (git_open) try write.append(arena, top.common);
    if (project) try write.append(arena, worktrees);
    // The order matters: a later rule wins.
    try rules.append(arena, .{ .path = state, .write = false });
    try rules.append(arena, .{ .path = if (project) worktrees else top.root, .write = true });
    if (!project) try rules.append(arena, .{
        .path = try std.fs.path.join(arena, &.{ top.root, paths.STATE_FOLDER, "local" }),
        .write = false,
    });
    if (scratch.len > 0) {
        try write.append(arena, scratch);
        try rules.append(arena, .{ .path = scratch, .write = true });
    }
    if (run_dir.len > 0) {
        try write.append(arena, run_dir);
        try rules.append(arena, .{ .path = run_dir, .write = true });
    }
    // `build` adds the rules of `<write root>/.git`; a worktree's common dir is elsewhere.
    if (git_open) {
        const own_git = try std.fs.path.join(arena, &.{ top.root, ".git" });
        if (!std.mem.eql(u8, top.common, own_git)) {
            try git_folder_rules(arena, io, top.common, &rules);
        }
    } else if (top.common.len > 0) {
        try rules.append(arena, .{ .path = top.common, .write = false });
    }
    return .{
        .write = write.items,
        .rules = rules.items,
        .others = if (project) worktrees else "",
    };
}

/// Makes `<git>/hooks` when it is missing. False: the folder is not there.
fn make_hooks(arena: std.mem.Allocator, io: std.Io, git: []const u8) error{OutOfMemory}!bool {
    const hooks = try std.fs.path.join(arena, &.{ git, "hooks" });
    if (exists(io, hooks)) return true;
    std.Io.Dir.cwd().createDir(io, hooks, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return true,
        else => {
            std.log.warn("sandbox: {s} was not made ({t}): git stays read-only", .{ hooks, err });
            return false;
        },
    };
    return true;
}

pub const GitTop = struct {
    /// The git top of the folder, else the folder itself.
    root: []const u8,
    /// Git's common dir; empty: none.
    common: []const u8,
};

/// The first folder at or above `cwd` with a `.git` folder or a `.git` file
/// (`gitdir: <common>/worktrees/<name>` for a linked worktree).
pub fn git_top(arena: std.mem.Allocator, io: std.Io, cwd: []const u8) error{OutOfMemory}!GitTop {
    var folder = cwd;
    for (0..DEPTH_MAX) |_| {
        const git = try std.fs.path.join(arena, &.{ folder, ".git" });
        if (is_folder(io, git)) return .{ .root = folder, .common = git };
        const cwd_dir = std.Io.Dir.cwd();
        const limit: std.Io.Limit = .limited(GIT_FILE_MAX);
        const text = cwd_dir.readFileAlloc(io, git, arena, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (text) |content| {
            const prefix = "gitdir:";
            const line = std.mem.trim(u8, content, " \t\r\n");
            if (!std.mem.startsWith(u8, line, prefix)) return .{ .root = folder, .common = "" };
            const named = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
            const dir = if (std.fs.path.isAbsolute(named))
                named
            else
                try std.fs.path.join(arena, &.{ folder, named });
            const parent = std.fs.path.dirname(dir) orelse dir;
            // `<common>/worktrees/<name>`: a linked worktree.
            if (std.mem.eql(u8, std.fs.path.basename(parent), "worktrees")) {
                return .{ .root = folder, .common = std.fs.path.dirname(parent) orelse parent };
            }
            return .{ .root = folder, .common = dir };
        }
        const up = std.fs.path.dirname(folder) orelse break;
        if (up.len == folder.len) break;
        folder = up;
    }
    return .{ .root = cwd, .common = "" };
}

/// Inside a writable `.git` folder: the hooks folder, `config`, `config.worktree` and each
/// linked worktree's `config.worktree` stay read-only. Git runs hooks and config commands
/// later, outside the sandbox, and neither shows in a diff. Tracked hook folders (`.husky`)
/// stay writable: they show in the diff.
fn git_rules(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    rules: *std.ArrayList(Rule),
) BuildError!void {
    const git = try std.fs.path.join(arena, &.{ root, ".git" });
    if (!is_folder(io, git)) return;
    try git_folder_rules(arena, io, git, rules);
}

/// The read-only rules of `git_rules` for the git folder `git` itself.
fn git_folder_rules(
    arena: std.mem.Allocator,
    io: std.Io,
    git: []const u8,
    rules: *std.ArrayList(Rule),
) BuildError!void {
    for ([_][]const u8{ "hooks", "config", "config.worktree" }) |name| {
        if (rules.items.len == LIST_MAX) return error.TooManyEntries;
        try rules.append(
            arena,
            .{ .path = try std.fs.path.join(arena, &.{ git, name }), .write = false },
        );
    }
    const worktrees = try std.fs.path.join(arena, &.{ git, "worktrees" });
    var dir = std.Io.Dir.cwd().openDir(io, worktrees, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: u32 = 0;
    while (count < WORKTREES_MAX) : (count += 1) {
        const entry = (iterator.next(io) catch return) orelse return;
        if (entry.kind != .directory) continue;
        if (rules.items.len == LIST_MAX) return error.TooManyEntries;
        try rules.append(arena, .{
            .path = try std.fs.path.join(arena, &.{ worktrees, entry.name, "config.worktree" }),
            .write = false,
        });
    }
}

fn is_own(own: []const []const u8, path: []const u8) bool {
    for (own) |tree| {
        if (in_tree(path, tree)) return true;
    }
    return false;
}

fn append_unique(
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    item: []const u8,
) BuildError!void {
    return append_unique_limit(arena, list, item, LIST_MAX);
}

fn append_unique_limit(
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    item: []const u8,
    limit: usize,
) BuildError!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    if (list.items.len == limit) return error.TooManyEntries;
    try list.append(arena, item);
}

/// The folders above each guarded path (hidden, denied, read-only), below the home folder or
/// the root, and the links on the way to each path as given (a link's real parent joined with
/// its own name). A move of any of them would move the path away from its rule.
fn guarded_folders(
    arena: std.mem.Allocator,
    io: std.Io,
    profile: *const Profile,
    given: []const []const u8,
    home: []const u8,
    unresolved: *std.ArrayList([]const u8),
    verified: ?*Verified,
) BuildError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    for (profile.hide) |item| try targets.append(arena, item.path);
    for (profile.write_rules) |rule| {
        if (!rule.write) try targets.append(arena, rule.path);
    }
    for (profile.deny) |item| try targets.append(arena, item.path);
    for (targets.items) |target| {
        var folder = std.fs.path.dirname(target);
        var depth: u32 = 0;
        while (folder) |current| : (depth += 1) {
            if (depth >= DEPTH_MAX) break;
            if (current.len <= 1) break;
            if (home.len > 0 and (std.mem.eql(u8, current, home) or in_tree(home, current))) break;
            if (contains(out.items, current)) break;
            if (out.items.len == LIST_MAX * 4) return error.TooManyEntries;
            try out.append(arena, current);
            folder = std.fs.path.dirname(current);
        }
    }
    for (given) |path| {
        if (!std.fs.path.isAbsolute(path)) continue;
        var current: ?[]const u8 = path;
        var depth: u32 = 0;
        while (current) |at| : (depth += 1) {
            if (depth >= DEPTH_MAX or at.len <= 1) break;
            if (is_link(io, at)) {
                const parent = std.fs.path.dirname(at) orelse break;
                const real_parent = if (verified) |cache|
                    try cached_path(arena, io, parent, cache)
                else
                    try denial_path(arena, io, parent, unresolved);
                const link = try std.fs.path.join(
                    arena,
                    &.{ real_parent, std.fs.path.basename(at) },
                );
                try append_unique_limit(arena, &out, link, LIST_MAX * 4);
            }
            current = std.fs.path.dirname(at);
        }
    }
    if (out.items.len > LIST_MAX * 4) return error.TooManyEntries;
    return out.items;
}

fn protect_file_entries(
    arena: std.mem.Allocator,
    io: std.Io,
    profile: *Profile,
    given: []const []const u8,
    canonical: []const []const u8,
    verified: ?*Verified,
) BuildError!void {
    var parents: std.StringHashMapUnmanaged([]const u8) = .empty;
    var guarded: std.ArrayList([]const u8) = .empty;
    try guarded.appendSlice(arena, profile.protected_entries);
    var mounts: std.ArrayList(Rule) = .empty;
    try mounts.appendSlice(arena, profile.mount_guards);
    var pending: std.ArrayList([]const u8) = .empty;
    for (given) |path| {
        if (std.fs.path.isAbsolute(path)) try append_unique(arena, &pending, path);
    }
    for (canonical) |path| try append_unique(arena, &pending, path);
    var index: usize = 0;
    while (index < pending.items.len) : (index += 1) {
        if (pending.items.len > LIST_MAX) return error.TooManyEntries;
        const path = pending.items[index];
        const missing = !exists(io, path);
        var pin_parents = !missing;
        var entry = path;
        var depth: u32 = 0;
        while (depth < DEPTH_MAX) : (depth += 1) {
            const parent = std.fs.path.dirname(entry) orelse break;
            const known = if (verified) |cache| cache.get(parent) else null;
            const real_parent = known orelse parents.get(parent) orelse blk: {
                const real = try bash.real_path(arena, io, parent);
                try parents.put(arena, parent, real);
                break :blk real;
            };
            const link = is_link(io, entry);
            if (profile.writable(real_parent)) {
                try append_unique_limit(arena, &guarded, real_parent, LIST_MAX * 4);
                // bwrap cannot mount a symlink: seal the folder that holds it. A missing
                // entry seals nothing (its folder stays writable): the roots loader and the
                // roots_file setting skip an entry that did not exist at the start.
                const seal = link;
                if (pin_parents or seal) {
                    try append_mount(arena, &mounts, .{
                        .path = real_parent,
                        .write = !seal,
                    });
                }
                pin_parents = pin_parents or seal;
            }
            if (link) {
                const name = try std.fs.path.join(
                    arena,
                    &.{ real_parent, std.fs.path.basename(entry) },
                );
                if (profile.writable(name)) {
                    try append_unique_limit(arena, &guarded, name, LIST_MAX * 4);
                }
                try queue_link_target(arena, io, &pending, name, path[entry.len..]);
            }
            if (parent.len <= 1) break;
            entry = parent;
        }
        if (depth == DEPTH_MAX) return error.TooManyEntries;
    }
    if (guarded.items.len > LIST_MAX * 4 or mounts.items.len > LIST_MAX)
        return error.TooManyEntries;
    std.mem.sort(Rule, mounts.items, {}, parent_first);
    profile.mount_guards = mounts.items;
    profile.protected_entries = guarded.items;
}

fn queue_link_target(
    arena: std.mem.Allocator,
    io: std.Io,
    pending: *std.ArrayList([]const u8),
    link: []const u8,
    suffix: []const u8,
) BuildError!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = std.Io.Dir.readLinkAbsolute(io, link, &buffer) catch return;
    const parent = std.fs.path.dirname(link) orelse return;
    const target = try std.fs.path.resolveAlloc(arena, &.{ parent, buffer[0..length] });
    const path = try std.fs.path.join(arena, &.{ target, std.mem.trimStart(u8, suffix, "/\\") });
    try append_unique(arena, pending, path);
}

fn append_mount(
    arena: std.mem.Allocator,
    mounts: *std.ArrayList(Rule),
    rule: Rule,
) BuildError!void {
    for (mounts.items) |*existing| {
        if (!paths.equal(.native, existing.path, rule.path)) continue;
        existing.write = existing.write and rule.write;
        return;
    }
    if (mounts.items.len == LIST_MAX) return error.TooManyEntries;
    try mounts.append(arena, rule);
}

fn parent_first(_: void, left: Rule, right: Rule) bool {
    return left.path.len < right.path.len;
}

fn contains(items: []const []const u8, item: []const u8) bool {
    for (items) |existing| {
        if (std.mem.eql(u8, existing, item)) return true;
    }
    return false;
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn is_folder(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn is_link(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(
        io,
        path,
        .{ .follow_symlinks = false },
    ) catch return false;
    return stat.kind == .sym_link;
}

/// Grants use only a verified existing prefix. Do not follow a link to a future target.
pub fn resolve_grant_path(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) PathError![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return error.NotAbsolute;
    var head = path;
    for (0..DEPTH_MAX) |_| {
        if (paths.real_path(arena, io, head)) |real| {
            const rest = std.mem.trimStart(u8, path[head.len..], "/\\");
            if (rest.len == 0) return real;
            return std.fs.path.join(arena, &.{ real, rest });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => {},
            else => return error.PathUnresolved,
        }
        head = std.fs.path.dirname(head) orelse return error.PathUnresolved;
    }
    return error.PathUnresolved;
}

/// The real path of `path`, also when its last parts do not exist yet: the longest existing
/// prefix is resolved and the rest is joined to it, so a rule on a missing tree still holds
/// when the tree appears.
pub fn resolve_following_path(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) PathError![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return error.NotAbsolute;
    var head = path;
    var rest: []const u8 = "";
    var hops: u8 = 0;
    var unchecked_tail = false;
    var retried = false;
    for (0..DEPTH_MAX) |_| {
        if (paths.real_path(arena, io, head)) |real| {
            if (rest.len == 0) return real;
            const full = try std.fs.path.join(arena, &.{ real, rest });
            if (!unchecked_tail) return full;
            // An inaccessible suffix is not a missing suffix. Check it under the real prefix.
            if (retried or std.mem.eql(u8, full, path)) return error.PathUnresolved;
            retried = true;
            head = full;
            rest = "";
            unchecked_tail = false;
            continue;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The entry may itself be a readable link even when realpath cannot traverse it.
            error.AccessDenied, error.FileNotFound, error.NotDir, error.SymLinkLoop => {},
            else => return error.PathUnresolved,
        }
        const parent = std.fs.path.dirname(head) orelse return error.PathUnresolved;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.readLinkAbsolute(io, head, &buffer)) |n| {
            if (try link_target(arena, parent, buffer[0..n])) |target| {
                if (hops == 8) return error.PathUnresolved;
                hops += 1;
                head = target;
                continue;
            }
        } else |err| switch (err) {
            error.AccessDenied => unchecked_tail = true,
            error.FileNotFound, error.NotLink, error.NotDir => {},
            else => return error.PathUnresolved,
        }
        rest = try std.fs.path.join(arena, &.{ std.fs.path.basename(head), rest });
        head = parent;
    }
    return error.PathUnresolved;
}

fn link_target(
    arena: std.mem.Allocator,
    parent: []const u8,
    target: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (target.len == 0) return null;
    return try std.fs.path.resolveAlloc(arena, &.{ parent, target });
}

fn grant_path(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{OutOfMemory}!?[]const u8 {
    return resolve_grant_path(arena, io, path) catch |err| switch (err) {
        error.NotAbsolute, error.PathUnresolved => null,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn denial_path(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    unresolved: *std.ArrayList([]const u8),
) BuildError![]const u8 {
    return (try marked_path(arena, io, path, unresolved)).path;
}

const DenialPath = struct { path: []const u8, retry_name: ?[]const u8 = null };

fn marked_path(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    unresolved: *std.ArrayList([]const u8),
) BuildError!DenialPath {
    const real = required_path(arena, io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathUnresolved => {
            for (unresolved.items) |name| {
                if (std.mem.eql(u8, name, path)) return .{ .path = name, .retry_name = name };
            }
            if (unresolved.items.len == LIST_MAX) return error.TooManyEntries;
            const name = try arena.dupe(u8, path);
            try unresolved.append(arena, name);
            return .{ .path = name, .retry_name = name };
        },
    };
    return .{ .path = real };
}

fn required_path(arena: std.mem.Allocator, io: std.Io, name: []const u8) ResolveError![]const u8 {
    return resolve_following_path(arena, io, name) catch |err| switch (err) {
        error.NotAbsolute, error.PathUnresolved => return error.PathUnresolved,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

const Verified = std.StringHashMapUnmanaged([]const u8);

fn cached_path(
    arena: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    verified: *Verified,
) ResolveError![]const u8 {
    if (verified.get(name)) |target| return target;
    const target = try required_path(arena, io, name);
    try verified.put(arena, name, target);
    return target;
}

/// Replace only the unverified denials; never resolve or extend a write grant at launch.
fn refresh_denials(
    arena: std.mem.Allocator,
    io: std.Io,
    profile: *Profile,
    retry: Retry,
    targets: *Verified,
) BuildError!void {
    for (retry.names) |name| _ = try cached_path(arena, io, name, targets);
    const rules = try arena.dupe(Rule, profile.write_rules);
    for (rules) |*rule| {
        if (rule.retry_name) |name| {
            rule.path = targets.get(name).?;
            rule.retry_name = null;
        }
    }
    profile.write_rules = rules;
    const hides = try arena.dupe(Hide, profile.hide);
    var kept: usize = 0;
    for (profile.hide) |original| {
        var item = original;
        if (item.retry_name) |name| {
            item.path = targets.get(name).?;
            if (is_own(profile.own_names, item.path)) continue;
            item.retry_name = null;
        }
        hides[kept] = item;
        kept += 1;
    }
    profile.hide = hides[0..kept];
    const denies = try arena.dupe(Deny, profile.deny);
    for (denies) |*item| {
        if (item.retry_name) |name| {
            item.path = targets.get(name).?;
            item.retry_name = null;
        }
    }
    profile.deny = denies;
    var failed: std.ArrayList([]const u8) = .empty;
    profile.guarded = try guarded_folders(
        arena,
        io,
        profile,
        retry.raw,
        retry.home,
        &failed,
        targets,
    );
    if (failed.items.len != 0) return error.PathUnresolved;
    var recovered: std.ArrayList([]const u8) = .empty;
    for (retry.file_retries) |file| try recovered.append(arena, targets.get(file).?);
    if (recovered.items.len != 0) {
        try protect_file_entries(arena, io, profile, retry.files, recovered.items, targets);
    }
}

const testing = std.testing;

test "sandbox profile stops retaining own inputs at the accepted bound" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var names: [LIST_MAX + 2][]const u8 = @splat(root);
    const buffer = try testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer testing.allocator.free(buffer);
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    var inputs: Inputs = .{ .write = &.{}, .own = names[0..LIST_MAX] };
    try testing.expectEqual(LIST_MAX, (try build(fixed.allocator(), testing.io, inputs)).own.len);
    fixed.reset();
    inputs.own = names[0 .. LIST_MAX + 1];
    try testing.expectError(error.TooManyEntries, build(fixed.allocator(), testing.io, inputs));
    const used = fixed.end_index;
    fixed.reset();
    inputs.own = &names;
    try testing.expectError(error.TooManyEntries, build(fixed.allocator(), testing.io, inputs));
    // After the first overflow nothing after it is inspected or copied.
    try testing.expectEqual(used, fixed.end_index);
    fixed.reset();
    names[LIST_MAX] = "relative";
    inputs.own = names[0 .. LIST_MAX + 1];
    try testing.expectEqual(LIST_MAX, (try build(fixed.allocator(), testing.io, inputs)).own.len);
}

test "sandbox profile counts duplicate protected files once" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "fixture" });
    const file = try tmp.dir.realPathFileAlloc(testing.io, "file", arena);
    const files: [LIST_MAX][]const u8 = @splat(file);
    const profile = try build(arena, testing.io, .{
        .write = &.{},
        .rules = &.{.{ .path = file, .write = true }},
        .read_only_files = &files,
    });
    try testing.expectEqual(2, profile.write_rules.len);
    var out: std.Io.Writer.Allocating = .init(arena);
    try @import("seatbelt.zig").write_profile(&out.writer, &profile);
    const real = profile.read_only_targets[0];
    const pair = try arena.print(
        "(allow file-write* (subpath \"{s}\"))\n(deny file-write* (subpath \"{s}\"))\n",
        .{ real, real },
    );
    try testing.expect(std.mem.find(u8, out.written(), pair) != null);
}

test "sandbox profile bounds raw guard inputs before copying a retry" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try tmp.dir.symLink(io, "pending", "pending", .{});
    const name = try std.fs.path.join(arena, &.{ root, "pending" });
    var hides: [LIST_MAX + 1]Hide = undefined;
    for (&hides, 0..) |*hide, i| hide.* = .{
        .path = try arena.print("{s}/own-{d}", .{ root, i }),
        .tree = false,
    };
    var inputs: Inputs = .{
        .write = &.{},
        .own = &.{root},
        .hide = hides[0..LIST_MAX],
        .deny = &.{.{ .pattern = name, .read = true, .why = "fixture" }},
    };
    const profile = try build(arena, io, inputs);
    try testing.expectError(error.PathUnresolved, profile.for_launch(arena));
    inputs.hide = &hides;
    try testing.expectError(error.TooManyEntries, build(arena, io, inputs));
    try tmp.dir.deleteFile(io, "pending");
    const snapshot = try profile.for_launch(arena);
    try testing.expectEqual(1, snapshot.deny.len);
    try testing.expectEqualStrings(name, snapshot.deny[0].path);
}

test "sandbox resolver ignores an empty readlink result" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expect(try link_target(state.allocator(), "/parent", "") == null);
}

test "sandbox resolver refuses a link cycle and a path beyond its depth limit" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const link = try std.fs.path.join(arena, &.{ base, "link" });
    try tmp.dir.symLink(testing.io, "link", "link", .{});
    try testing.expectError(error.PathUnresolved, resolve_following_path(arena, testing.io, link));
    var path: []const u8 = base;
    for (0..DEPTH_MAX) |_| path = try std.fs.path.join(arena, &.{ path, "missing" });
    try testing.expectError(error.PathUnresolved, resolve_following_path(arena, testing.io, path));
    const profile = try build(arena, testing.io, .{
        .write = &.{ link, path },
        .own = &.{link},
        .sockets_deny = &.{ link, path },
        .hide = &.{.{ .path = link, .tree = true }},
    });
    try testing.expectEqual(0, profile.write_named.len);
    try testing.expectEqual(0, profile.own.len);
    try testing.expectEqualStrings(link, profile.hide[0].path);
    try testing.expectEqualStrings(link, profile.sockets_deny[0]);
    try testing.expectEqualStrings(path, profile.sockets_deny[1]);
    try testing.expect(profile.source.?.unresolved);
    try testing.expectError(error.PathUnresolved, profile.for_launch(arena));
}

test "sandbox profile: a deny glob becomes a tree only when the tree is the rule" {
    try testing.expectEqualStrings("/p/locked", glob_tree("/p/locked/**", false).?);
    try testing.expectEqualStrings("/p/key.pem", glob_tree("/p/key.pem", false).?);
    // A literal folder names the folder only.
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("/p/dir", true));
    try testing.expectEqualStrings("/p/dir", glob_tree("/p/dir/**", true).?);
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("/p/**/.env", false));
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("/p/src/*.key", false));
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("/p/a/*/b/**", false));
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("relative/**", false));
    try testing.expectEqual(@as(?[]const u8, null), glob_tree("/**", false));
}

test "sandbox profile: session trees make a missing git hooks folder and keep it read-only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/w1");
    try tmp.dir.createDirPath(io, "main/.ymir/local/worktrees/w1");
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const main = try std.fs.path.join(arena, &.{ base, "main" });
    const git = try std.fs.path.join(arena, &.{ main, ".git" });
    const hooks = try std.fs.path.join(arena, &.{ git, "hooks" });
    const worktree = try std.fs.path.join(arena, &.{ main, ".ymir/local/worktrees/w1" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.ymir/local/worktrees/w1/.git",
        .data = try arena.print("gitdir: {s}/worktrees/w1\n", .{git}),
    });
    // A project and a subagent: the folder is made and its read-only rule names it.
    for ([_][]const u8{ main, worktree }) |root| {
        try tmp.dir.deleteTree(io, "main/.git/hooks");
        const trees = try session_trees(arena, io, root, "", "");
        try testing.expect(is_folder(io, hooks));
        try testing.expect(contains(trees.write, git));
        const profile = try build(arena, io, .{ .write = trees.write, .rules = trees.rules });
        var named = false;
        for (profile.write_rules) |rule| {
            if (!rule.write and std.mem.eql(u8, rule.path, hooks)) named = true;
        }
        try testing.expect(named);
    }
    // The folder cannot be made: the common dir is not writable at all.
    try tmp.dir.deleteTree(io, "main/.git/hooks");
    var git_dir = try tmp.dir.openDir(io, "main/.git", .{});
    defer git_dir.close(io);
    try git_dir.setPermissions(io, .fromMode(0o555));
    defer git_dir.setPermissions(io, .fromMode(0o755)) catch |err| {
        std.log.warn("the fixture's .git stays read-only: {t}", .{err});
    };
    if (tmp.dir.createDir(io, "main/.git/probe", .default_dir)) |_| {
        return error.SkipZigTest; // a superuser writes anyway
    } else |_| {}
    for ([_][]const u8{ main, worktree }) |root| {
        const trees = try session_trees(arena, io, root, "", "");
        try testing.expect(!is_folder(io, hooks));
        try testing.expect(!contains(trees.write, git));
        const last = trees.rules[trees.rules.len - 1];
        try testing.expectEqualStrings(git, last.path);
        try testing.expect(!last.write);
    }
}

/// A `(allow file-write* ...)` line of Seatbelt text names `(subpath "<tree>")`.
fn seatbelt_allows(text: []const u8, tree: []const u8) !bool {
    const filter = try std.mem.concat(testing.allocator, u8, &.{ "(subpath \"", tree, "\")" });
    defer testing.allocator.free(filter);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "(allow file-write*")) continue;
        if (std.mem.find(u8, line, filter) != null) return true;
    }
    return false;
}

/// bwrap args hold `--bind <tree> <tree>`.
fn bwrap_binds(args: []const []const u8, tree: []const u8) bool {
    if (args.len < 3) return false;
    for (args[0 .. args.len - 2], args[1 .. args.len - 1], args[2..]) |flag, from, to| {
        const write = std.mem.eql(u8, flag, "--bind");
        if (write and std.mem.eql(u8, from, tree) and std.mem.eql(u8, to, tree)) return true;
    }
    return false;
}

// no reference test: `git grep -n -i "sandbox_level\|writes_open" a0301b53d` finds nothing; the
// rows are the writes column of the level table (yw_51781fd2610c5531/design.md, 4.1: locked
// "scratch only; project read-only") and review yw_04ba3225998471c6 B1.
test "sandbox profile: the session profile of each level writes only where the level says" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "main/.git/hooks",
        "main/.ymir/local/worktrees/w1",
        "main/.ymir/local/worktrees/w2",
        "main/.ymir/local/tmp/s1",
        // macOS: `build` also opens the folder above the temp folder.
        "var/t",
    }) |folder| try tmp.dir.createDirPath(io, folder);
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const main = try std.fs.path.join(arena, &.{ base, "main" });
    const git = try std.fs.path.join(arena, &.{ main, ".git" });
    const worktrees = try std.fs.path.join(arena, &.{ main, ".ymir/local/worktrees" });
    const w1 = try std.fs.path.join(arena, &.{ worktrees, "w1" });
    const w2 = try std.fs.path.join(arena, &.{ worktrees, "w2" });
    const scratch = try std.fs.path.join(arena, &.{ main, ".ymir/local/tmp/s1" });
    const temp = try std.fs.path.join(arena, &.{ base, "var/t" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.ymir/local/worktrees/w1/.git",
        .data = try arena.print("gitdir: {s}/worktrees/w1\n", .{git}),
    });
    const Want = struct { own: bool, other: bool };
    const Row = struct { level: level.Level, project: Want, subagent: Want };
    const all: Want = .{ .own = true, .other = true };
    // A subagent never writes another worktree: `.ymir/local` stays read-only for it.
    const own: Want = .{ .own = true, .other = false };
    // Off: the session starts no OS sandbox, so this profile is never applied.
    const rows = [_]Row{
        .{ .level = .off, .project = all, .subagent = own },
        .{ .level = .floor_state, .project = all, .subagent = own },
        .{ .level = .floor_secrets, .project = all, .subagent = own },
        .{ .level = .floor_startup, .project = all, .subagent = own },
        .{ .level = .open, .project = all, .subagent = own },
        .{
            .level = .standard,
            .project = .{ .own = true, .other = true },
            .subagent = .{ .own = true, .other = false },
        },
        .{
            .level = .guarded,
            .project = .{ .own = true, .other = false },
            .subagent = .{ .own = true, .other = false },
        },
        .{
            .level = .locked,
            .project = .{ .own = false, .other = false },
            .subagent = .{ .own = false, .other = false },
        },
    };
    comptime std.debug.assert(rows.len == std.meta.tags(level.Level).len);
    var probe: @import("bwrap.zig").SystemProbe = .{ .io = io };
    for (rows) |row| {
        for ([_][]const u8{ main, w1 }, [_]Want{ row.project, row.subagent }) |root, want| {
            const trees = try session_trees(arena, io, root, scratch, "");
            var inputs = try level_inputs(arena, row.level, trees, scratch);
            inputs.temp = temp;
            const profile = try build(arena, io, inputs);
            const readme = try std.fs.path.join(arena, &.{ root, "README.md" });
            const other = try std.fs.path.join(arena, &.{ w2, "x" });
            errdefer std.debug.print("level {t} at {s}\n", .{ row.level, root });
            try testing.expectEqual(want.own, profile.writable(readme));
            try testing.expectEqual(want.other, profile.writable(other));
            try testing.expect(profile.writable(try std.fs.path.join(arena, &.{ scratch, "x" })));
            try testing.expect(profile.writable(try std.fs.path.join(arena, &.{ temp, "x" })));
            // The backends: Seatbelt text and bwrap args.
            var text: std.Io.Writer.Allocating = .init(arena);
            try @import("seatbelt.zig").write_profile(&text.writer, &profile);
            const args = try @import("bwrap.zig").wrap(arena, probe.probe(), &profile, &.{"x"}, "");
            const blanket = std.mem.find(u8, text.written(), "(deny file-write*)\n") != null;
            try testing.expectEqual(!profile.writes_open, blanket);
            try testing.expectEqual(profile.writes_open, std.mem.eql(u8, args[1], "--bind"));
            if (profile.writes_open) continue;
            const others_open = try seatbelt_allows(text.written(), worktrees) or
                try seatbelt_allows(text.written(), w2);
            try testing.expectEqual(want.other, others_open);
            try testing.expectEqual(want.other, bwrap_binds(args, worktrees));
            const own_open = try seatbelt_allows(text.written(), root);
            try testing.expectEqual(want.own, own_open);
            try testing.expectEqual(want.own, bwrap_binds(args, root));
            try testing.expect(try seatbelt_allows(text.written(), scratch));
            try testing.expect(bwrap_binds(args, scratch));
        }
    }
}

// no reference test: `git grep -n -i "sandbox_level\|writes_open" a0301b53d` finds nothing; the
// rows are the network column of the level table (yw_51781fd2610c5531/design.md, 4.1).
test "sandbox profile: a level's network cap over sandbox_net" {
    try testing.expectEqual(NetMode.on, level_net(.open, .off));
    try testing.expectEqual(NetMode.localhost, level_net(.setting, .localhost));
    try testing.expectEqual(NetMode.allowlist, level_net(.allowlist_most, .on));
    try testing.expectEqual(NetMode.off, level_net(.allowlist_most, .off));
    try testing.expectEqual(NetMode.off, level_net(.closed, .on));
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox profile: open writes go everywhere but the rules and denials" {
    const profile: Profile = .{
        .writes_open = true,
        .write_rules = &.{.{ .path = "/p/.git/hooks", .write = false }},
        .deny = &.{.{ .path = "/h/.zshrc", .read = false, .why = "" }},
    };
    try testing.expect(profile.writable("/h/x"));
    try testing.expect(!profile.writable("/p/.git/hooks/pre-commit"));
    try testing.expect(!profile.writable("/h/.zshrc"));
    const closed: Profile = .{};
    try testing.expect(profile.key() != closed.key());
}

test "sandbox profile: the key tells profiles apart" {
    const a: Profile = .{ .write_roots = &.{"/w"}, .net = .{ .mode = .off } };
    var b = a;
    try testing.expectEqual(a.key(), b.key());
    b.net.mode = .on;
    try testing.expect(a.key() != b.key());
    const c: Profile = .{ .write_roots = &.{ "/w", "/x" }, .net = .{ .mode = .off } };
    const d: Profile = .{ .write_roots = &.{"/w/x"}, .net = .{ .mode = .off } };
    try testing.expect(c.key() != d.key());
    // An allowlist without the proxy is closed: the same shell as `localhost`.
    const e: Profile = .{ .net = .{ .mode = .allowlist } };
    const f: Profile = .{ .net = .{ .mode = .localhost } };
    try testing.expectEqual(e.key(), f.key());
}

test "sandbox profile: writable follows the roots, the rules in order and the denials" {
    const profile: Profile = .{
        .write_roots = &.{"/p"},
        .write_rules = &.{
            .{ .path = "/p/.ymir/local", .write = false },
            .{ .path = "/p/.ymir/local/worktrees", .write = true },
        },
        .deny = &.{.{ .path = "/p/locked", .read = false, .why = "r" }},
    };
    try testing.expect(profile.writable("/p/a"));
    try testing.expect(!profile.writable("/q/a"));
    try testing.expect(!profile.writable("/pq"));
    try testing.expect(!profile.writable("/p/.ymir/local/x"));
    try testing.expect(profile.writable("/p/.ymir/local/worktrees/w/x"));
    try testing.expect(!profile.writable("/p/locked/a"));
}

test "sandbox profile: build resolves roots, adds git rules, lowers denials and guards parents" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "root" });
    try tmp.dir.createDirPath(io, "root/.git/hooks");
    try tmp.dir.createDirPath(io, "root/.git/worktrees/w1");
    try tmp.dir.createDirPath(io, "lreal/.hidden");
    try tmp.dir.symLink(io, "lreal", "lsub", .{ .is_directory = true });
    const hidden = try std.fs.path.join(arena, &.{ base, "lsub/.hidden" });
    const locked = try std.fs.path.join(arena, &.{ root, "locked/**" });
    const wide = try std.fs.path.join(arena, &.{ root, "**/.env" });
    const profile = try build(arena, io, .{
        .write = &.{root},
        .hide = &.{.{ .path = hidden, .tree = true }},
        .deny = &.{
            .{
                .pattern = locked,
                .read = false,
                .why = "the project policy rule \"deny file.write locked/**\"",
            },
            .{ .pattern = wide, .read = true, .why = "wide" },
        },
    });
    const real_root = try paths.real_path(arena, io, root);
    try testing.expectEqualStrings(real_root, profile.write_roots[0]);
    try testing.expect(contains(profile.write_roots, try paths.real_path(arena, io, "/tmp")));
    var hooks = false;
    var worktree_config = false;
    for (profile.write_rules) |rule| {
        if (std.mem.endsWith(u8, rule.path, ".git/hooks") and !rule.write) hooks = true;
        if (std.mem.endsWith(u8, rule.path, "worktrees/w1/config.worktree") and !rule.write)
            worktree_config = true;
    }
    try testing.expect(hooks);
    try testing.expect(worktree_config);
    // The wide glob stays with the code check; the tree glob becomes a denial (missing tree).
    try testing.expectEqual(@as(usize, 1), profile.deny.len);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ real_root, "locked" }),
        profile.deny[0].path,
    );
    // The hidden path is stored by its real spelling.
    const real_base = try paths.real_path(arena, io, base);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ real_base, "lreal/.hidden" }),
        profile.hide[0].path,
    );
    // Guarded: the folder above the hidden path, the link on its way, the folder above .git/hooks.
    try testing.expect(
        contains(profile.guarded, try std.fs.path.join(arena, &.{ real_base, "lreal" })),
    );
    try testing.expect(
        contains(profile.guarded, try std.fs.path.join(arena, &.{ real_base, "lsub" })),
    );
    try testing.expect(
        contains(profile.guarded, try std.fs.path.join(arena, &.{ real_root, ".git" })),
    );
    try testing.expect(contains(profile.guarded, real_root));
}

test "sandbox profile: subagent runs/<id>/out is writable; parent and other runs read-only" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main = try std.fs.path.join(arena, &.{ base, "main" });
    const wt = try std.fs.path.join(arena, &.{ main, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ main, ".ymir/local/tmp/yw_own" });
    const own_run = try std.fs.path.join(arena, &.{ main, ".ymir/local/runs/yw_own" });
    const own_out = try std.fs.path.join(arena, &.{ own_run, "out" });
    const other_run = try std.fs.path.join(arena, &.{ main, ".ymir/local/runs/yw_other" });
    try tmp.dir.createDirPath(io, "main/.git/worktrees/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/worktrees/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/tmp/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/runs/yw_own/out");
    try tmp.dir.createDirPath(io, "main/.ymir/local/runs/yw_other");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.ymir/local/worktrees/yw_own/.git",
        .data = try arena.print("gitdir: {s}/.git/worktrees/yw_own\n", .{main}),
    });
    const trees = try session_trees(arena, io, wt, scratch, own_out);
    const profile = try build(arena, io, .{ .write = trees.write, .rules = trees.rules });
    try testing.expect(profile.writable(try std.fs.path.join(arena, &.{ own_out, "x.md" })));
    try testing.expect(!profile.writable(try std.fs.path.join(arena, &.{ own_run, "x.md" })));
    try testing.expect(!profile.writable(try std.fs.path.join(arena, &.{ other_run, "x.md" })));
    try testing.expect(!profile.writable(try std.fs.path.join(arena, &.{ main, "README.md" })));
    for ([_][]const u8{
        "settings.json",
        "Settings.json",
        "claude-settings.json",
        "CLAUDE-SETTINGS.JSON",
        "session.db",
        "session.db-wal",
        "session.db-shm",
        "session.db-journal",
        "session.db.writer-lock",
    }) |name| {
        try testing.expect(!profile.writable(try std.fs.path.join(arena, &.{ own_run, name })));
    }
}

test "sandbox profile: reviewer_trees opens only scratch and build folders" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.zig-cache");
    try tmp.dir.createDirPath(io, "repo/zig-out");
    try tmp.dir.createDirPath(io, "scratch");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const repo = try std.fs.path.join(arena, &.{ base, "repo" });
    const scratch = try std.fs.path.join(arena, &.{ base, "scratch" });
    const trees = try reviewer_trees(arena, io, repo, scratch);
    try testing.expect(!contains(trees.write, repo));
    try testing.expect(!contains(trees.write, try std.fs.path.join(arena, &.{ repo, ".git" })));
    try testing.expect(contains(trees.write, scratch));
    const zig_cache = try std.fs.path.join(arena, &.{ repo, ".zig-cache" });
    try testing.expect(contains(trees.write, zig_cache));
    try testing.expect(contains(trees.write, try std.fs.path.join(arena, &.{ repo, "zig-out" })));
}
