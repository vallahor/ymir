//! The print of a working tree: two prints of one tree are equal while no file changed, so a
//! batch that changed a file without an edit (a shell command, a script) shows as a change.
//! Inside git the print covers each file under the folder that differs from a base commit or is
//! untracked, with its content (past `FILE_BYTES_MAX`, its size and change time) or its absence.
//! A commit, a log or a status changes no file and so no print. Outside git it covers the names,
//! sizes and change times of the files. The walk skips hidden folders.

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const XxHash3 = std.hash.XxHash3;

/// The outside-git walk finishes its current directory when this entry count is reached.
pub const SCAN_ENTRIES_MAX = 20_000;
/// A larger file's print is its size and change time, not its content.
pub const FILE_BYTES_MAX = 1 << 20;
const git_run = @import("../git/run.zig");
const ChangedFiles = @import("../harness/changed_files.zig");

/// The bytes of one git output read at most.
const GIT_OUTPUT_MAX = 1 << 20;
/// The length of the longest commit id (SHA-256).
const BASE_MAX = 64;
/// The hash of a clean git work tree with no changed or untracked files.
const CLEAN_GIT_HASH: u64 = 1;

pub const Print = struct {
    hash: u64 = 0,
    git: bool = false,
    /// The commit a git print compares the work tree to: HEAD at the first print of a
    /// comparison. Empty: no commit yet, so every file differs from the empty tree.
    base: [BASE_MAX]u8 = @splat(0),
    base_len: u8 = 0,

    pub fn base_id(print: *const Print) []const u8 {
        return print.base[0..print.base_len];
    }

    fn set_base(print: *Print, id: []const u8) void {
        if (id.len > 0 and id.len <= BASE_MAX) {
            @memcpy(print.base[0..id.len], id);
            print.base_len = @intCast(id.len);
        } else {
            print.base = @splat(0);
            print.base_len = 0;
        }
    }
};

/// A complete print for result reuse. Unlike the trace display, an incomplete scan is a miss.
pub const Proof = [32]u8;

/// The result of comparing the tree with an earlier print, plus the new baseline print.
pub const DiffPrint = struct {
    diff: Tree.Diff,
    print: Print,
};

/// Both a print and a reuse proof taken from one git status scan.
pub const PrintAndProof = struct {
    print: Print,
    proof: ?Proof,
};

pub const Tree = struct {
    io: Io,
    cwd: []const u8,
    git_env: ?*const std.process.Environ.Map = null,
    /// Optional shared private-index cache (untracked cache) for fast warm git status.
    index_cache: ?*ChangedFiles = null,

    /// The print of the tree at `cwd`. `from`: an earlier git print whose base this one keeps, so
    /// a commit since then changes no print.
    pub fn take(tree: Tree, gpa: Allocator, from: Print) error{OutOfMemory}!Print {
        assert(tree.cwd.len > 0);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const scope = try git_scope(arena, tree);
        const status_res = try status_git(arena, tree, scope, false);
        const output = status_res.successful() orelse return walk(arena, tree.io, tree.cwd);
        const parsed = try parse_status_v2(arena, output, scope.sub_prefix);
        if (from.git and !std.mem.eql(u8, parsed.head_oid, from.base_id())) {
            var print: Print = .{ .git = true, .base = from.base, .base_len = from.base_len };
            print.hash = try hash_against_base(arena, gpa, tree, from, parsed.untracked.items);
            return print;
        }
        var print: Print = .{ .git = true };
        print.set_base(parsed.head_oid);
        print.hash = try print_hash_for_head(arena, gpa, tree, print, parsed);
        return print;
    }

    /// The same project files as the trace, with identity and change time for clean files too.
    /// Inside git, hashes HEAD, the real index bytes (verifying its stat before and after), and
    /// only dirty/untracked files from one `git status --porcelain=v2`, so large repos do not
    /// truncate. A git command failure, an unreadable file or a scan limit is not proof of
    /// equality.
    pub fn proof(tree: Tree, gpa: Allocator) Allocator.Error!?Proof {
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const arena = memory.allocator();
        const scope = try git_scope(arena, tree);
        const index_before = try stat_real_index(arena, tree.io, scope.repo_root);
        const status_res = try status_git(arena, tree, scope, true);
        if (status_res.success and !status_res.truncated) {
            const parsed = try parse_status_v2(arena, status_res.output, scope.sub_prefix);
            return proof_from_git(arena, gpa, tree, scope, index_before, parsed);
        }
        if (status_res.code != 128 or status_res.truncated) return null;
        return proof_from_walk(arena, tree);
    }

    /// Takes both the print and the reuse proof from a single `git status` scan.
    pub fn take_and_proof(tree: Tree, gpa: Allocator) Allocator.Error!PrintAndProof {
        assert(tree.cwd.len > 0);
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const arena = memory.allocator();
        const scope = try git_scope(arena, tree);
        const index_before = try stat_real_index(arena, tree.io, scope.repo_root);
        const status_res = try status_git(arena, tree, scope, true);
        if (status_res.success and !status_res.truncated) {
            const parsed = try parse_status_v2(arena, status_res.output, scope.sub_prefix);
            var print: Print = .{ .git = true };
            print.set_base(parsed.head_oid);
            print.hash = try print_hash_for_head(arena, gpa, tree, print, parsed);
            const result_proof = try proof_from_git(arena, gpa, tree, scope, index_before, parsed);
            return .{ .print = print, .proof = result_proof };
        }
        if (status_res.code == 128 and !status_res.truncated) {
            const print = try walk(arena, tree.io, tree.cwd);
            return .{ .print = print, .proof = try proof_from_walk(arena, tree) };
        }
        return .{ .print = try walk(arena, tree.io, tree.cwd), .proof = null };
    }

    pub const Diff = enum { unchanged, changed, head_moved };

    /// How the tree changed since `before`, together with the new baseline print against current
    /// HEAD so callers do not need a second scan.
    pub fn diff_print(tree: Tree, gpa: Allocator, before: Print) error{OutOfMemory}!DiffPrint {
        assert(tree.cwd.len > 0);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const scope = try git_scope(arena, tree);
        const status_res = try status_git(arena, tree, scope, false);
        const output = status_res.successful() orelse {
            const now = try walk(arena, tree.io, tree.cwd);
            return .{ .diff = if (now.hash == before.hash) .unchanged else .changed, .print = now };
        };
        const parsed = try parse_status_v2(arena, output, scope.sub_prefix);
        var now: Print = .{ .git = true };
        now.set_base(parsed.head_oid);
        now.hash = try print_hash_for_head(arena, gpa, tree, now, parsed);
        if (!before.git) {
            return .{ .diff = if (now.hash == before.hash) .unchanged else .changed, .print = now };
        }
        if (std.mem.eql(u8, now.base_id(), before.base_id())) {
            return .{ .diff = if (now.hash == before.hash) .unchanged else .changed, .print = now };
        }
        const against_before = try hash_against_base(
            arena,
            gpa,
            tree,
            before,
            parsed.untracked.items,
        );
        if (against_before == before.hash) return .{ .diff = .unchanged, .print = now };
        if (before.base_len == 0 or now.base_len == 0) return .{ .diff = .changed, .print = now };
        if (now.hash == before.hash or now.hash == CLEAN_GIT_HASH) {
            return .{ .diff = .head_moved, .print = now };
        }
        return .{ .diff = .changed, .print = now };
    }

    /// How the tree changed since `before`: unchanged (including a commit), moved to another
    /// HEAD with no new uncommitted work (fast-forward, merge, checkout), or changed.
    pub fn diff(tree: Tree, gpa: Allocator, before: Print) error{OutOfMemory}!Diff {
        return (try tree.diff_print(gpa, before)).diff;
    }

    /// The tree changed since `before`. A commit changes no print. A HEAD move (fast-forward,
    /// merge, checkout) brings in commits, not new work.
    pub fn differs(tree: Tree, gpa: Allocator, before: Print) error{OutOfMemory}!bool {
        return try tree.diff(gpa, before) == .changed;
    }
};

const GitScope = struct {
    repo_root: ?[]const u8 = null,
    sub_prefix: []const u8 = "",
    is_subdir: bool = false,
};

fn ceiling_blocks(
    arena: Allocator,
    io: Io,
    git_env: ?*const std.process.Environ.Map,
    rc: []const u8,
    rr: []const u8,
) bool {
    const env = git_env orelse return false;
    const ceilings = env.get("GIT_CEILING_DIRECTORIES") orelse return false;
    const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
    var parts = std.mem.splitScalar(u8, ceilings, sep);
    while (parts.next()) |raw| {
        if (raw.len == 0) continue;
        const resolved = Io.Dir.cwd().realPathFileAlloc(io, raw, arena) catch raw;
        const c = std.mem.trimEnd(u8, resolved, "/");
        if (c.len == 0) continue;
        if (rc.len > c.len and std.mem.startsWith(u8, rc, c) and rc[c.len] == '/' and
            rr.len <= c.len)
        {
            return true;
        }
    }
    return false;
}

fn git_scope(arena: Allocator, tree: Tree) error{OutOfMemory}!GitScope {
    if (tree.git_env) |env| {
        if (env.get("GIT_DIR") != null or env.get("GIT_WORK_TREE") != null) return .{};
    }
    const real_cwd = Io.Dir.cwd().realPathFileAlloc(tree.io, tree.cwd, arena) catch return .{};
    const rc = std.mem.trimEnd(u8, real_cwd, "/");
    if (rc.len == 0) return .{};
    const root_raw = (try ChangedFiles.git_root(arena, tree.io, rc)) orelse return .{};
    const real_root = Io.Dir.cwd().realPathFileAlloc(tree.io, root_raw, arena) catch return .{};
    const rr = std.mem.trimEnd(u8, real_root, "/");
    if (rr.len == 0) return .{};
    if (ceiling_blocks(arena, tree.io, tree.git_env, rc, rr)) return .{};
    if (std.mem.eql(u8, rc, rr)) return .{ .repo_root = rr };
    if (rc.len > rr.len and std.mem.startsWith(u8, rc, rr) and rc[rr.len] == '/') {
        const sub = try std.fmt.allocPrint(arena, "{s}/", .{rc[rr.len + 1 ..]});
        return .{ .repo_root = rr, .sub_prefix = sub, .is_subdir = true };
    }
    return .{};
}

const StatusParsed = struct {
    head_oid: []const u8 = "",
    saw_oid: bool = false,
    unknown: bool = false,
    has_both_xy: bool = false,
    changed: std.ArrayList([]const u8) = .empty,
    untracked: std.ArrayList([]const u8) = .empty,
};

fn after_spaces(record: []const u8, spaces: u8) ?[]const u8 {
    var left = spaces;
    for (record, 0..) |byte, index| {
        if (byte == ' ') {
            left -= 1;
            if (left == 0) return record[index + 1 ..];
        }
    }
    return null;
}

fn strip_scope(path: []const u8, sub_prefix: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    if (sub_prefix.len == 0) return path;
    if (!std.mem.startsWith(u8, path, sub_prefix)) return null;
    const rest = path[sub_prefix.len..];
    return if (rest.len > 0) rest else null;
}

fn parse_status_v2(
    arena: Allocator,
    output: []const u8,
    sub_prefix: []const u8,
) error{OutOfMemory}!StatusParsed {
    var parsed: StatusParsed = .{};
    var parts = std.mem.splitScalar(u8, output, 0);
    while (parts.next()) |record| {
        if (record.len == 0) continue;
        switch (record[0]) {
            '#' => {
                const oid_prefix = "# branch.oid ";
                if (std.mem.startsWith(u8, record, oid_prefix)) {
                    const val = std.mem.trim(u8, record[oid_prefix.len..], " \t\r\n");
                    parsed.saw_oid = true;
                    const HeadTag = enum { @"(initial)" };
                    parsed.head_oid = if (std.meta.stringToEnum(HeadTag, val) != null)
                        ""
                    else
                        val;
                }
            },
            '1' => {
                if (record.len < 4) {
                    parsed.unknown = true;
                    continue;
                }
                const path = after_spaces(record, 8) orelse {
                    parsed.unknown = true;
                    continue;
                };
                if (strip_scope(path, sub_prefix)) |rel| {
                    try parsed.changed.append(arena, rel);
                    if (record[2] != '.' and record[3] != '.') parsed.has_both_xy = true;
                }
            },
            '2' => {
                if (record.len < 4) {
                    parsed.unknown = true;
                    continue;
                }
                const path = after_spaces(record, 9) orelse {
                    parsed.unknown = true;
                    continue;
                };
                const orig = parts.next() orelse "";
                var in_scope = false;
                if (strip_scope(path, sub_prefix)) |rel| {
                    try parsed.changed.append(arena, rel);
                    in_scope = true;
                }
                if (record[2] == 'R' or record[3] == 'R') {
                    if (strip_scope(orig, sub_prefix)) |rel| {
                        try parsed.changed.append(arena, rel);
                        in_scope = true;
                    }
                }
                if (in_scope and record[2] != '.' and record[3] != '.') parsed.has_both_xy = true;
            },
            'u' => {
                const path = after_spaces(record, 10) orelse {
                    parsed.unknown = true;
                    continue;
                };
                if (strip_scope(path, sub_prefix)) |rel| {
                    try parsed.changed.append(arena, rel);
                    parsed.has_both_xy = true;
                }
            },
            '?' => {
                if (record.len < 3 or record[1] != ' ') {
                    parsed.unknown = true;
                    continue;
                }
                if (strip_scope(record[2..], sub_prefix)) |rel| {
                    try parsed.changed.append(arena, rel);
                    try parsed.untracked.append(arena, rel);
                }
            },
            '!' => {},
            else => parsed.unknown = true,
        }
    }
    return parsed;
}

fn status_git(
    arena: Allocator,
    tree: Tree,
    scope: GitScope,
    for_proof: bool,
) error{OutOfMemory}!git_run.Result {
    const can_cache = tree.index_cache != null and scope.repo_root != null and
        !(tree.git_env != null and tree.git_env.?.get("GIT_CEILING_DIRECTORIES") != null);
    if (can_cache) {
        const cache = tree.index_cache.?;
        if (try cache.acquire_index(arena, scope.repo_root.?)) |lease| {
            const res = try run_status_cmd(arena, tree, scope, for_proof, lease.path);
            if (res.success) {
                cache.release_index(lease.slot, true);
                return res;
            }
            cache.release_index(lease.slot, false);
        }
    }
    return run_status_cmd(arena, tree, scope, for_proof, null);
}

fn run_status_cmd(
    arena: Allocator,
    tree: Tree,
    scope: GitScope,
    for_proof: bool,
    private_index: ?[]const u8,
) error{OutOfMemory}!git_run.Result {
    var args_buf: [28][]const u8 = undefined;
    var n: usize = 0;
    if (for_proof) {
        args_buf[n] = "-c";
        args_buf[n + 1] = "core.checkStat=default";
        args_buf[n + 2] = "-c";
        args_buf[n + 3] = "core.trustctime=true";
        args_buf[n + 4] = "-c";
        args_buf[n + 5] = "core.ignoreStat=false";
        n += 6;
    }
    if (private_index != null) {
        args_buf[n] = "-c";
        args_buf[n + 1] = "core.untrackedCache=true";
        args_buf[n + 2] = "-c";
        args_buf[n + 3] = "status.showUntrackedFiles=all";
        args_buf[n + 4] = "-c";
        args_buf[n + 5] = "core.splitIndex=false";
        n += 6;
    } else {
        args_buf[n] = "--no-optional-locks";
        n += 1;
    }
    args_buf[n] = "status";
    args_buf[n + 1] = "--porcelain=v2";
    args_buf[n + 2] = "--branch";
    args_buf[n + 3] = "-z";
    args_buf[n + 4] = "--untracked-files=all";
    args_buf[n + 5] = "--no-renames";
    n += 6;
    if (for_proof) {
        args_buf[n] = "--ignore-submodules=none";
        n += 1;
    }
    if (scope.is_subdir) {
        args_buf[n] = "--";
        args_buf[n + 1] = ".";
        n += 2;
    }
    const args = args_buf[0..n];
    if (private_index) |index_path| {
        if (tree.git_env) |base_env| {
            var env = try base_env.clone(arena);
            try env.put("GIT_INDEX_FILE", index_path);
            try env.put("GIT_OPTIONAL_LOCKS", "1");
            const alt: Tree = .{ .io = tree.io, .cwd = tree.cwd, .git_env = &env };
            return if (for_proof)
                git_run.run(arena, alt.io, alt.git_env, alt.cwd, args, GIT_OUTPUT_MAX)
            else
                git(arena, alt, args);
        }
        if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi) {
            return run_env_git(arena, tree.io, tree.cwd, index_path, args, for_proof);
        }
    }
    return if (for_proof)
        git_run.run(arena, tree.io, tree.git_env, tree.cwd, args, GIT_OUTPUT_MAX)
    else
        git(arena, tree, args);
}

fn run_env_git(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    index_path: []const u8,
    args: []const []const u8,
    with_timeout: bool,
) error{OutOfMemory}!git_run.Result {
    const assign = try std.fmt.allocPrint(arena, "GIT_INDEX_FILE={s}", .{index_path});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "/usr/bin/env",
        assign,
        "GIT_OPTIONAL_LOCKS=1",
        "LC_ALL=C",
        "git",
        "-c",
        "core.quotepath=false",
        "-c",
        "core.fsmonitor=false",
        "-C",
        cwd,
    });
    try argv.appendSlice(arena, args);
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (with_timeout) {
        var started: git_run.Started = .{ .child = child };
        return git_run.wait(arena, io, &started, GIT_OUTPUT_MAX);
    }
    defer child.kill(io);
    return read_git_child(arena, io, &child);
}

fn print_hash_for_head(
    arena: Allocator,
    gpa: Allocator,
    tree: Tree,
    print: Print,
    parsed: StatusParsed,
) error{OutOfMemory}!u64 {
    if (parsed.has_both_xy and parsed.head_oid.len > 0) {
        return hash_against_base(arena, gpa, tree, print, parsed.untracked.items);
    }
    return hash_print_files(arena, gpa, tree.io, tree.cwd, parsed.changed.items);
}

fn hash_against_base(
    arena: Allocator,
    gpa: Allocator,
    tree: Tree,
    base_print: Print,
    untracked: []const []const u8,
) error{OutOfMemory}!u64 {
    // Its commit is gone: the print differs from the earlier one.
    const differ = if (base_print.base_len > 0)
        (try git(arena, tree, &.{
            "diff",
            base_print.base_id(),
            "--name-only",
            "-z",
            "--relative",
            "--no-renames",
            "--no-ext-diff",
            "--no-textconv",
        })).successful() orelse "\x00[base gone]"
    else
        (try git(arena, tree, &.{ "ls-files", "-c", "-z" })).output;
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, differ, 0);
    while (parts.next()) |name| {
        if (name.len > 0) try names.append(arena, name);
    }
    try names.appendSlice(arena, untracked);
    return hash_print_files(arena, gpa, tree.io, tree.cwd, names.items);
}

fn hash_print_files(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    cwd: []const u8,
    raw_names: []const []const u8,
) error{OutOfMemory}!u64 {
    const names = try arena.dupe([]const u8, raw_names);
    std.mem.sort([]const u8, names, {}, less);
    var hash: u64 = CLEAN_GIT_HASH;
    for (names, 0..) |name, index| {
        if (index > 0 and std.mem.eql(u8, names[index - 1], name)) continue;
        hash = XxHash3.hash(hash, name);
        const full = try std.fs.path.join(arena, &.{ cwd, name });
        var stamp = [2]i64{ -1, 0 };
        if (std.Io.Dir.cwd().statFile(io, full, .{})) |stat| {
            if (stat.size > FILE_BYTES_MAX) {
                stamp = .{ @intCast(stat.size), @truncate(stat.mtime.nanoseconds) };
            } else if (std.Io.Dir.cwd().readFileAlloc(
                io,
                full,
                gpa,
                .limited(FILE_BYTES_MAX + 1),
            )) |data| {
                // One file's bytes at a time in memory.
                defer gpa.free(data);
                stamp = .{ @intCast(data.len), 0 };
                if (data.len > 0) hash = XxHash3.hash(hash, data);
            } else |_| {
                stamp = .{ -2, 0 };
            }
        } else |_| {}
        hash = XxHash3.hash(hash, std.mem.asBytes(&stamp));
    }
    return hash;
}

const IndexState = union(enum) {
    none,
    absent: []const u8,
    present: struct { path: []const u8, stat: ChangedFiles.IndexFingerprint },
    err,
};

fn stat_real_index(
    arena: Allocator,
    io: Io,
    repo_root: ?[]const u8,
) error{OutOfMemory}!IndexState {
    const root = repo_root orelse return .none;
    const path = (try ChangedFiles.real_index_path(arena, io, root)) orelse return .err;
    const stat = Io.Dir.cwd().statFile(
        io,
        path,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return .{ .absent = path },
        else => return .err,
    };
    if (stat.kind != .file) return .err;
    return .{ .present = .{ .path = path, .stat = .of(stat) } };
}

fn check_index_unchanged(io: Io, before: IndexState) bool {
    return switch (before) {
        .present => |p| blk: {
            const stat = Io.Dir.cwd().statFile(io, p.path, .{ .follow_symlinks = false }) catch
                break :blk false;
            break :blk stat.kind == .file and p.stat.eql(.of(stat));
        },
        .absent => |path| blk: {
            _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
                break :blk err == error.FileNotFound;
            };
            break :blk false;
        },
        .none, .err => false,
    };
}

const ATTRIBUTES_FILE_MAX: usize = 1 << 20;

fn is_gitattributes_path(path: []const u8) bool {
    return std.mem.eql(u8, path, ".gitattributes") or
        std.mem.endsWith(u8, path, "/.gitattributes");
}

fn attr_token_normalizes(token: []const u8) bool {
    if (token.len == 0 or token[0] == '-' or token[0] == '!') return false;
    const name = if (std.mem.findScalar(u8, token, '=')) |eq| token[0..eq] else token;
    const Normalizing = enum { text, eol, crlf, ident, filter, @"working-tree-encoding" };
    return std.meta.stringToEnum(Normalizing, name) != null;
}

fn attributes_file_blocks_proof(gpa: Allocator, io: Io, path: []const u8) Allocator.Error!bool {
    const cwd = Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    if (stat.kind != .file) return true;
    const data = cwd.readFileAlloc(
        io,
        path,
        gpa,
        .limited(ATTRIBUTES_FILE_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return false,
        else => return true,
    };
    defer gpa.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        _ = tokens.next() orelse continue; // pattern or [attr]macro
        while (tokens.next()) |tok| {
            if (attr_token_normalizes(tok)) return true;
        }
    }
    return false;
}

fn resolve_attributes_path(
    arena: Allocator,
    tree: Tree,
    raw: []const u8,
) Allocator.Error!?[]const u8 {
    if (raw.len > 0 and raw[0] == '~') {
        if (!std.mem.startsWith(u8, raw, "~/")) return null;
        const home = if (tree.git_env) |env| env.get("HOME") else null;
        const h = home orelse return null;
        if (h.len == 0) return null;
        if (std.fs.path.isAbsolute(h)) {
            return try std.fs.path.join(arena, &.{ h, raw[2..] });
        }
        return try std.fs.path.join(arena, &.{ tree.cwd, h, raw[2..] });
    }
    if (!std.fs.path.isAbsolute(raw)) {
        return try std.fs.path.join(arena, &.{ tree.cwd, raw });
    }
    return raw;
}

fn canonical_config_key(arena: Allocator, raw_key: []const u8) Allocator.Error![]u8 {
    const key = try arena.dupe(u8, raw_key);
    const first_dot = std.mem.findScalar(u8, key, '.');
    const last_dot = std.mem.findScalarLast(u8, key, '.');
    if (first_dot) |f| {
        const l = last_dot.?;
        if (f == l) {
            for (key) |*b| b.* = std.ascii.toLower(b.*);
        } else {
            for (key[0..f]) |*b| b.* = std.ascii.toLower(b.*);
            for (key[l + 1 ..]) |*b| b.* = std.ascii.toLower(b.*);
        }
    } else {
        for (key) |*b| b.* = std.ascii.toLower(b.*);
    }
    return key;
}

fn default_global_attributes_blocks_proof(
    arena: Allocator,
    gpa: Allocator,
    tree: Tree,
) Allocator.Error!bool {
    const env = tree.git_env orelse return false;
    if (env.get("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0) {
            const path = if (std.fs.path.isAbsolute(xdg))
                try std.fs.path.join(arena, &.{ xdg, "git", "attributes" })
            else
                try std.fs.path.join(arena, &.{ tree.cwd, xdg, "git", "attributes" });
            return attributes_file_blocks_proof(gpa, tree.io, path);
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            const path = if (std.fs.path.isAbsolute(home))
                try std.fs.path.join(arena, &.{ home, ".config", "git", "attributes" })
            else
                try std.fs.path.join(arena, &.{ tree.cwd, home, ".config", "git", "attributes" });
            return attributes_file_blocks_proof(gpa, tree.io, path);
        }
    }
    return false;
}

fn git_config_blocks_proof(
    arena: Allocator,
    gpa: Allocator,
    tree: Tree,
    repo_root: []const u8,
) Allocator.Error!bool {
    const res = try git_run.run(
        arena,
        tree.io,
        tree.git_env,
        tree.cwd,
        &.{
            "config",
            "--get-regexp",
            "^(core\\.autocrlf|core\\.attributesfile|filter\\..+\\.(clean|process))$",
        },
        GIT_OUTPUT_MAX,
    );
    if (res.truncated) return true;
    if (!res.success and res.code != 1) return true;
    var values: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    if (res.success) {
        var lines = std.mem.splitScalar(u8, res.output, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            const space = std.mem.findScalar(u8, line, ' ');
            const raw_key = if (space) |i| line[0..i] else line;
            const val: ?[]const u8 = if (space) |i| line[i + 1 ..] else null;
            const key = try canonical_config_key(arena, raw_key);
            try values.put(arena, key, val);
        }
    }
    var saw_attributesfile = false;
    var it = values.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "core.autocrlf")) {
            const v = val orelse return true;
            if (v.len > 0 and !std.ascii.eqlIgnoreCase(v, "false")) return true;
        } else if (std.mem.eql(u8, key, "core.attributesfile")) {
            saw_attributesfile = true;
            const v = val orelse return true;
            if (v.len == 0) continue;
            const resolved = (try resolve_attributes_path(arena, tree, v)) orelse return true;
            if (try attributes_file_blocks_proof(gpa, tree.io, resolved)) return true;
            if (!std.fs.path.isAbsolute(v) and v[0] != '~') {
                const root_resolved = try std.fs.path.join(arena, &.{ repo_root, v });
                if (!std.mem.eql(u8, root_resolved, resolved)) {
                    if (try attributes_file_blocks_proof(gpa, tree.io, root_resolved)) return true;
                }
            }
        } else if (std.mem.startsWith(u8, key, "filter.") and
            (std.mem.endsWith(u8, key, ".clean") or std.mem.endsWith(u8, key, ".process")))
        {
            const v = val orelse return true;
            if (v.len > 0) return true;
        }
    }
    if (!saw_attributesfile) {
        if (try default_global_attributes_blocks_proof(arena, gpa, tree)) return true;
    }
    return false;
}

fn info_attributes_blocks_proof(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    index_path: []const u8,
) Allocator.Error!bool {
    const git_dir = std.fs.path.dirname(index_path) orelse return true;
    const info_attr = try std.fs.path.join(arena, &.{ git_dir, "info", "attributes" });
    if (try attributes_file_blocks_proof(gpa, io, info_attr)) return true;
    const commondir_path = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
    var buf: [4096]u8 = undefined;
    const raw = Io.Dir.cwd().readFile(io, commondir_path, &buf) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    const rel = std.mem.trim(u8, raw, " \t\r\n");
    if (rel.len == 0) return false;
    const common_dir = if (std.fs.path.isAbsolute(rel))
        rel
    else
        try std.fs.path.join(arena, &.{ git_dir, rel });
    const common_attr = try std.fs.path.join(arena, &.{ common_dir, "info", "attributes" });
    return attributes_file_blocks_proof(gpa, io, common_attr);
}

/// Validates every entry and extension in a git index (v2, v3, v4) for reuse safety.
/// Returns false if any entry is a symlink (0120000), gitlink (0160000), non-regular file,
/// has assume-unchanged or skip-worktree set, or uses split-index/sparse-index extensions.
fn index_entries_safe(
    arena: Allocator,
    data: []const u8,
    oid_len: usize,
    attr_paths: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    if (data.len < 12 + oid_len) return false;
    if (!std.mem.eql(u8, data[0..4], "DIRC")) return false;
    const version = std.mem.readInt(u32, data[4..8], .big);
    if (version < 2 or version > 4) return false;
    const entry_count = std.mem.readInt(u32, data[8..12], .big);
    const end = data.len - oid_len;
    const base_len: usize = 40 + oid_len + 2;
    var pos: usize = 12;
    var prev_path: std.ArrayList(u8) = .empty;
    for (0..entry_count) |_| {
        const entry_start = pos;
        if (pos + base_len > end) return false;
        const mode = std.mem.readInt(u32, data[pos + 24 ..][0..4], .big);
        // Only regular files (0100644 / 0100755); reject symlinks (0120000) and gitlinks (0160000).
        if ((mode & 0o170000) != 0o100000) return false;
        const flags = std.mem.readInt(u16, data[pos + 40 + oid_len ..][0..2], .big);
        // Bit 15 (0x8000): CE_VALID (assume-unchanged).
        if ((flags & 0x8000) != 0) return false;
        var header_len: usize = base_len;
        if ((flags & 0x4000) != 0) {
            if (version < 3 or pos + base_len + 2 > end) return false;
            const ext_flags = std.mem.readInt(u16, data[pos + base_len ..][0..2], .big);
            // Bit 14 (0x4000) of extended flags: CE_SKIP_WORKTREE.
            if ((ext_flags & 0x4000) != 0) return false;
            header_len += 2;
        }
        pos += header_len;
        if (version < 4) {
            const name_hint: usize = flags & 0x0FFF;
            const path_len: usize = if (name_hint < 0x0FFF) blk: {
                if (pos + name_hint >= end or data[pos + name_hint] != 0) return false;
                break :blk name_hint;
            } else blk: {
                const nul = std.mem.findScalarPos(u8, data[0..end], pos, 0) orelse return false;
                break :blk nul - pos;
            };
            const entry_path = data[pos .. pos + path_len];
            if (is_gitattributes_path(entry_path)) {
                try attr_paths.append(arena, try arena.dupe(u8, entry_path));
            }
            const padded = (header_len + path_len + 8) & ~@as(usize, 7);
            pos = entry_start + padded;
            if (pos > end) return false;
        } else {
            // Index v4 path compression: varint strip-len from prev_path + NUL suffix.
            var strip_len: usize = 0;
            var saw_end = false;
            var v: usize = 0;
            while (v < 10 and pos < end) : (v += 1) {
                const b = data[pos];
                pos += 1;
                if (v == 0) {
                    strip_len = b & 0x7F;
                } else {
                    const inc, const add_ov = @addWithOverflow(strip_len, 1);
                    if (add_ov != 0) return false;
                    const shifted, const shl_ov = @shlWithOverflow(inc, 7);
                    if (shl_ov != 0) return false;
                    strip_len = shifted | (b & 0x7F);
                }
                if ((b & 0x80) == 0) {
                    saw_end = true;
                    break;
                }
            }
            if (!saw_end or strip_len > prev_path.items.len) return false;
            const nul = std.mem.findScalarPos(u8, data[0..end], pos, 0) orelse return false;
            const suffix = data[pos..nul];
            prev_path.shrinkRetainingCapacity(prev_path.items.len - strip_len);
            try prev_path.appendSlice(arena, suffix);
            if (is_gitattributes_path(prev_path.items)) {
                try attr_paths.append(arena, try arena.dupe(u8, prev_path.items));
            }
            pos = nul + 1;
        }
    }
    while (pos < end) {
        if (pos + 8 > end) return false;
        const sig = data[pos..][0..4];
        const ext_len = std.mem.readInt(u32, data[pos + 4 ..][0..4], .big);
        pos += 8;
        if (ext_len > end - pos) return false;
        // Optional extensions begin with 'A'..'Z' per git index format; reject all mandatory
        // (e.g. 'link', 'sdir', unknown) and malformed/zeroed extension signatures.
        if (sig[0] < 'A' or sig[0] > 'Z') return false;
        pos += ext_len;
    }
    return pos == end;
}

fn proof_index_file(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    path: []const u8,
    head_oid: []const u8,
    hash: *ProofHash,
    bytes_left: *u64,
    attr_paths: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    const cwd = Io.Dir.cwd();
    const kind = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (kind.kind != .file) return false;
    const file = cwd.openFile(io, path, .{ .follow_symlinks = false }) catch return false;
    defer file.close(io);
    const before = file.stat(io) catch return false;
    if (before.kind != .file) return false;
    if (before.size > bytes_left.*) return false;
    bytes_left.* -= before.size;
    const size: usize = std.math.cast(usize, before.size) orelse return false;
    const data = try gpa.alloc(u8, size);
    defer gpa.free(data);
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var filled: usize = 0;
    while (filled < size) {
        const chunk = reader.interface.take(@min(size - filled, buffer.len)) catch return false;
        @memcpy(data[filled .. filled + chunk.len], chunk);
        filled += chunk.len;
    }
    const after = file.stat(io) catch return false;
    if (before.size != after.size or before.mtime.nanoseconds != after.mtime.nanoseconds or
        before.ctime.nanoseconds != after.ctime.nanoseconds)
    {
        return false;
    }
    hash.update(&.{1});
    proof_stamp(hash, before);
    hash.update(data);
    if (head_oid.len == 40) {
        return index_entries_safe(arena, data, 20, attr_paths);
    }
    if (head_oid.len == 64) {
        return index_entries_safe(arena, data, 32, attr_paths);
    }
    if (head_oid.len == 0) {
        const saved = attr_paths.items.len;
        if (try index_entries_safe(arena, data, 20, attr_paths)) return true;
        attr_paths.shrinkRetainingCapacity(saved);
        return index_entries_safe(arena, data, 32, attr_paths);
    }
    return false;
}

fn proof_from_git(
    arena: Allocator,
    gpa: Allocator,
    tree: Tree,
    scope: GitScope,
    index_before: IndexState,
    parsed: StatusParsed,
) Allocator.Error!?Proof {
    if (parsed.unknown or !parsed.saw_oid) return null;
    const repo_root = scope.repo_root orelse return null;
    if (try git_config_blocks_proof(arena, gpa, tree, repo_root)) return null;
    const index_path = switch (index_before) {
        .present => |p| p.path,
        .absent => |path| path,
        .none, .err => return null,
    };
    if (try info_attributes_blocks_proof(arena, gpa, tree.io, index_path)) return null;
    var hash = ProofHash.init(.{});
    hash.update(&.{1});
    hash.update(parsed.head_oid);
    hash.update(&.{0});
    hash.update(scope.sub_prefix);
    hash.update(&.{0});
    var bytes_left = proof_bytes_max;
    var attr_paths: std.ArrayList([]const u8) = .empty;
    switch (index_before) {
        .present => |p| {
            hash.update(&.{1});
            if (!try proof_index_file(
                arena,
                gpa,
                tree.io,
                p.path,
                parsed.head_oid,
                &hash,
                &bytes_left,
                &attr_paths,
            )) return null;
        },
        .absent => hash.update(&.{0}),
        .none, .err => return null,
    }
    for (parsed.untracked.items) |rel| {
        if (is_gitattributes_path(rel)) {
            const full_rel = if (scope.sub_prefix.len > 0)
                try std.fmt.allocPrint(arena, "{s}{s}", .{ scope.sub_prefix, rel })
            else
                rel;
            try attr_paths.append(arena, full_rel);
        }
    }
    // Always check `repo_root/.gitattributes` (covers gitignored root attributes even when
    // `tree.cwd` is the repo root) and parent `.gitattributes` up to repo_root in subdirectories.
    const root_attr = try std.fs.path.join(arena, &.{ repo_root, ".gitattributes" });
    if (try attributes_file_blocks_proof(gpa, tree.io, root_attr)) return null;
    if (scope.is_subdir) {
        var prefix = std.mem.trimEnd(u8, scope.sub_prefix, "/");
        while (prefix.len > 0) {
            const p = try std.fs.path.join(arena, &.{ repo_root, prefix, ".gitattributes" });
            if (try attributes_file_blocks_proof(gpa, tree.io, p)) return null;
            const slash = std.mem.findScalarLast(u8, prefix, '/') orelse break;
            prefix = prefix[0..slash];
        }
    }
    for (attr_paths.items) |rel| {
        const full = try std.fs.path.join(arena, &.{ repo_root, rel });
        if (try attributes_file_blocks_proof(gpa, tree.io, full)) return null;
    }
    const names = try arena.dupe([]const u8, parsed.changed.items);
    std.mem.sort([]const u8, names, {}, less);
    for (names, 0..) |name, index| {
        if (index > 0 and std.mem.eql(u8, names[index - 1], name)) continue;
        const full = try std.fs.path.join(arena, &.{ tree.cwd, name });
        hash.update(name);
        hash.update(&.{0});
        if (!proof_file(tree.io, full, &hash, &bytes_left)) return null;
    }
    if (!check_index_unchanged(tree.io, index_before)) return null;
    return hash.finalResult();
}

fn proof_from_walk(arena: Allocator, tree: Tree) Allocator.Error!?Proof {
    var names: std.ArrayList([]const u8) = .empty;
    if (!try proof_walk(tree, arena, &names)) return null;
    std.mem.sort([]const u8, names.items, {}, less);
    var hash = ProofHash.init(.{});
    hash.update(&.{0});
    var bytes_left = proof_bytes_max;
    for (names.items, 0..) |name, index| {
        if (index > 0 and std.mem.eql(u8, names.items[index - 1], name)) continue;
        const full = try std.fs.path.join(arena, &.{ tree.cwd, name });
        hash.update(name);
        hash.update(&.{0});
        if (!proof_file(tree.io, full, &hash, &bytes_left)) return null;
    }
    return hash.finalResult();
}

pub fn of(gpa: Allocator, io: Io, cwd: []const u8, from: Print) error{OutOfMemory}!Print {
    return (Tree{ .io = io, .cwd = cwd }).take(gpa, from);
}

pub fn changed(gpa: Allocator, io: Io, cwd: []const u8, before: Print) error{OutOfMemory}!bool {
    return (Tree{ .io = io, .cwd = cwd }).differs(gpa, before);
}

pub const git_environment = git_run.environment;

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Keep capped stdout even on failure: the unborn-tree index list uses that prefix. The read
/// blocks until git ends, with no time limit: a git cut short by a slow disk or a busy machine
/// would give a print that differs from the last one, a change no command made.
fn git(
    arena: Allocator,
    tree: Tree,
    args: []const []const u8,
) error{OutOfMemory}!git_run.Result {
    const io = tree.io;
    var started = try git_run.start(arena, io, tree.git_env, tree.cwd, args);
    const child = if (started.child) |*child| child else return .{};
    defer child.kill(io);
    return read_git_child(arena, io, child);
}

fn read_git_child(
    arena: Allocator,
    io: Io,
    child: *std.process.Child,
) error{OutOfMemory}!git_run.Result {
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    var output: std.ArrayList(u8) = .empty;
    reader.interface.appendRemaining(
        arena,
        &output,
        .limited(GIT_OUTPUT_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{
            .output = output.items[0..GIT_OUTPUT_MAX],
            .truncated = true,
        },
        error.ReadFailed => return .{},
    };
    const term = child.wait(io) catch return .{};
    const code: i32 = switch (term) {
        .exited => |exit| exit,
        else => -1,
    };
    return .{ .output = output.items, .success = term.success(), .code = code };
}

/// The print outside git: each file's path, size and change time, breadth first.
fn walk(arena: Allocator, io: Io, cwd: []const u8) error{OutOfMemory}!Print {
    var hash: u64 = 2;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, cwd);
    var seen: u32 = 0;
    var index: usize = 0;
    while (index < queue.items.len and seen < SCAN_ENTRIES_MAX) : (index += 1) {
        var folder = std.Io.Dir.cwd().openDir(
            io,
            queue.items[index],
            .{ .iterate = true },
        ) catch continue;
        defer folder.close(io);
        var entries = folder.iterate();
        while (true) {
            const entry = (entries.next(io) catch break) orelse break;
            seen +|= 1;
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            const full = try std.fs.path.join(arena, &.{ queue.items[index], entry.name });
            if (entry.kind == .directory) {
                try queue.append(arena, full);
                continue;
            }
            const stat = folder.statFile(io, entry.name, .{}) catch continue;
            const stamp = [2]i64{ @intCast(@min(
                stat.size,
                std.math.maxInt(i64),
            )), @truncate(stat.mtime.nanoseconds) };
            hash = XxHash3.hash(hash, full);
            hash = XxHash3.hash(hash, std.mem.asBytes(&stamp));
        }
    }
    return .{ .hash = hash };
}

/// No partial walk is suitable for reuse. Do not follow directory symlinks.
fn proof_walk(
    tree: Tree,
    arena: Allocator,
    names: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, "");
    var index: u32 = 0;
    var seen: u32 = 0;
    while (index < queue.items.len) : (index += 1) {
        const relative = queue.items[index];
        const full = try std.fs.path.join(arena, &.{ tree.cwd, relative });
        var dir = Io.Dir.cwd().openDir(tree.io, full, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return false;
        defer dir.close(tree.io);
        var entries = dir.iterate();
        while (seen < SCAN_ENTRIES_MAX) {
            const entry = (entries.next(tree.io) catch return false) orelse break;
            seen += 1;
            // A failed git scan of a repository must not become a non-git proof.
            if (std.mem.eql(u8, entry.name, ".git")) return false;
            const name = try std.fs.path.join(arena, &.{ relative, entry.name });
            if (entry.kind == .directory) {
                try queue.append(arena, name);
            } else {
                try names.append(arena, name);
            }
        }
        if (seen >= SCAN_ENTRIES_MAX) return false;
    }
    return true;
}

const ProofHash = std.crypto.hash.sha2.Sha256;
const proof_bytes_max: u64 = 128 * 1024 * 1024;

fn proof_stamp(hash: *ProofHash, stat: Io.File.Stat) void {
    hash.update(std.mem.asBytes(&stat.inode));
    hash.update(std.mem.asBytes(&stat.size));
    var stamp: [32]u8 = undefined;
    std.mem.writeInt(i128, stamp[0..16], stat.mtime.nanoseconds, .little);
    std.mem.writeInt(i128, stamp[16..32], stat.ctime.nanoseconds, .little);
    hash.update(&stamp);
}

fn proof_file(io: Io, path: []const u8, hash: *ProofHash, bytes_left: *u64) bool {
    const cwd = Io.Dir.cwd();
    // An untracked pipe or device is not a test input we can fingerprint.
    const kind = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            hash.update(&.{0});
            return true;
        },
        else => return false,
    };
    if (kind.kind != .file) return false;
    const file = cwd.openFile(io, path, .{ .follow_symlinks = false }) catch return false;
    defer file.close(io);
    const before = file.stat(io) catch return false;
    if (before.kind != .file) return false;
    hash.update(&.{1});
    proof_stamp(hash, before);
    if (before.size > bytes_left.*) return false;
    bytes_left.* -= before.size;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var left = before.size;
    while (left > 0) {
        const bytes = reader.interface.take(@intCast(@min(left, buffer.len))) catch return false;
        hash.update(bytes);
        left -= bytes.len;
    }
    const after = file.stat(io) catch return false;
    return before.size == after.size and before.mtime.nanoseconds == after.mtime.nanoseconds and
        before.ctime.nanoseconds == after.ctime.nanoseconds;
}

const testing = std.testing;

test "tree print: an inherited alternate index does not add clean files to the print" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked", .data = "one" });
    try run_git(io, cwd, &.{ "add", "tracked" });
    try run_git(io, cwd, &.{ "commit", "-qm", "initial" });
    const clean = try of(testing.allocator, io, cwd, .{});
    var parent = try testing.environ.createMap(testing.allocator);
    defer parent.deinit();
    const index = try std.fs.path.join(testing.allocator, &.{ cwd, ".git", "empty-index" });
    defer testing.allocator.free(index);
    try parent.put("GIT_INDEX_FILE", index);
    var env = try git_environment(testing.allocator, &parent);
    defer env.deinit();
    const tree: Tree = .{ .io = io, .cwd = cwd, .git_env = &env };
    try testing.expectEqual(clean, try tree.take(testing.allocator, .{}));
}

test "tree print: a wide last directory includes its last entry" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "wide", .default_dir);
    var dir = try tmp.dir.openDir(io, "wide", .{ .iterate = true });
    defer dir.close(io);
    for (0..SCAN_ENTRIES_MAX) |index| {
        var buf: [16]u8 = undefined;
        const name = try std.mem.print(&buf, "f{d}", .{index});
        (try dir.createFile(io, name, .{})).close(io);
    }
    var entries = dir.iterate();
    var last: [16]u8 = undefined;
    var len: usize = 0;
    while (try entries.next(io)) |entry| {
        len = entry.name.len;
        @memcpy(last[0..len], entry.name);
    }
    try testing.expect(len > 0);
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const before = try walk(scratch.allocator(), io, cwd);
    try dir.writeFile(io, .{ .sub_path = last[0..len], .data = "changed" });
    try testing.expect(before.hash != (try walk(scratch.allocator(), io, cwd)).hash);
}

fn run_git(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(
        arena_state.allocator(),
        &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" },
    );
    try argv.appendSlice(arena_state.allocator(), args);
    const tree: Tree = .{ .io = io, .cwd = cwd };
    if (!(try git(arena_state.allocator(), tree, argv.items)).success) return error.GitFailed;
}

// reference: src/harness/outcome_ctx_test.odin:79
test "tree print: clean tree, edits, commits and later edits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "a" });
    const clean = try of(gpa, io, cwd, .{});
    try testing.expectEqual(clean.hash, (try of(gpa, io, cwd, clean)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try testing.expect((try of(gpa, io, cwd, .{})).hash != clean.hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "n\n" });
    const before = try of(gpa, io, cwd, .{});
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "b" });
    try run_git(io, cwd, &.{ "log", "-1" });
    try run_git(io, cwd, &.{"status"});
    try testing.expectEqual(before.hash, (try of(gpa, io, cwd, before)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "m\n" });
    try testing.expect((try of(gpa, io, cwd, before)).hash != before.hash);
}

// reference: src/harness/outcome_ctx_test.odin:106
test "tree print: a fast-forward changes the old-base hash but is not work" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q", "-b", "main" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "a" });
    try run_git(io, cwd, &.{ "checkout", "-qb", "side" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "b" });
    try run_git(io, cwd, &.{ "checkout", "-q", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dirty.txt", .data = "d\n" });
    const before = try of(gpa, io, cwd, .{});
    try run_git(io, cwd, &.{ "merge", "-q", "--ff-only", "side" });
    try testing.expect((try of(gpa, io, cwd, before)).hash != before.hash);
    try testing.expect(!try changed(gpa, io, cwd, before));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "three\n" });
    try testing.expect(try changed(gpa, io, cwd, before));
    try run_git(io, cwd, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try testing.expect(!try changed(gpa, io, cwd, before));
}

test "tree print: a shell change, a new file and a removal change the git print; a commit does not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const first = try of(testing.allocator, io, cwd, .{});
    try testing.expect(first.git);
    try testing.expect(first.base_len > 0);
    try testing.expect(!try changed(testing.allocator, io, cwd, first));
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "two" });
    try testing.expect(try changed(testing.allocator, io, cwd, first));
    const second = try of(testing.allocator, io, cwd, first);
    // A commit of the change: the print against the same base stays.
    try run_git(io, cwd, &.{ "commit", "-q", "-a", "-m", "b" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new" });
    try testing.expect(try changed(testing.allocator, io, cwd, second));
    const third = try of(testing.allocator, io, cwd, second);
    try tmp.dir.deleteFile(io, "a.txt");
    try testing.expect(try changed(testing.allocator, io, cwd, third));
}

test "tree print: a git of the print that runs past the git run time limit gives the same print" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    const clean = try of(testing.allocator, io, cwd, .{});
    // A FIFO as the excludes file: each git of the print that reads it waits in its open until a
    // writer opens the FIFO. The first writer comes past the time limit of `git_run`.
    const fifo = try std.fs.path.join(testing.allocator, &.{ cwd, ".git", "excludes" });
    defer testing.allocator.free(fifo);
    try run_shell(io, "mkfifo \"$0\"", fifo);
    try run_git(io, cwd, &.{ "config", "core.excludesFile", fifo });
    var seconds_buffer: [16]u8 = undefined;
    const seconds = try std.mem.print(
        &seconds_buffer,
        "{d}",
        .{@divCeil(git_run.TIMEOUT_MS, std.time.ms_per_s) + 1},
    );
    // Each open of the writer lets one waiting git read an empty file.
    var argv_buffer: [128]u8 = undefined;
    const script = try std.mem.print(
        &argv_buffer,
        "sleep {s}; i=0; while [ $i -lt 100000 ]; " ++
            "do exec 3<>\"$0\"; exec 3>&-; i=$((i+1)); done",
        .{seconds},
    );
    var opener = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script, fifo },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer opener.kill(io);
    const slow = try of(testing.allocator, io, cwd, .{});
    try testing.expectEqual(clean, slow);
}

fn run_shell(io: Io, script: []const u8, argument: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script, argument },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.ShellFailed;
}

test "tree print: after 32 MiB a small file still uses bytes, not modification time" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try run_git(io, cwd, &.{ "init", "-q" });
    for (0..32) |index| {
        var buf: [16]u8 = undefined;
        const name = try std.mem.print(&buf, "a{d}", .{index});
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.setLength(io, FILE_BYTES_MAX);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "old" });
    const stat = try tmp.dir.statFile(io, "z", .{});
    const first = try of(testing.allocator, io, cwd, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "new" });
    try tmp.dir.setTimestamps(io, "z", .{ .modify_timestamp = .{ .new = stat.mtime } });
    const replaced = try changed(testing.allocator, io, cwd, first);
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = "old" });
    try tmp.dir.setTimestamps(io, "z", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
    const touched = try changed(testing.allocator, io, cwd, first);
    try testing.expect(replaced);
    try testing.expect(!touched);
}

test "tree print: ignored state files are no change; tracked ones that change are a change" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try tmp.dir.createDirPath(io, ".ymir/local");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-wal", .data = "w1" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    // A state file in the first commit: its later writes are changes, as for any tracked file.
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/.gitignore", .data = "*\n" });
    const first = try of(testing.allocator, io, cwd, .{});
    try testing.expect(!try changed(testing.allocator, io, cwd, first));
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-wal", .data = "w2" });
    try testing.expect(try changed(testing.allocator, io, cwd, first));
    // An untracked state file under the folder's own .gitignore is no part of the print.
    const second = try of(testing.allocator, io, cwd, first);
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-shm", .data = "s1" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/project.db-shm", .data = "s2" });
    try testing.expect(!try changed(testing.allocator, io, cwd, second));
}

test "tree print: outside git the walk sees a new file and leaves hidden folders out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "one" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const first = try walk(arena_state.allocator(), io, cwd);
    try testing.expectEqual(first.hash, (try walk(arena_state.allocator(), io, cwd)).hash);
    try tmp.dir.createDirPath(io, ".hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden/x", .data = "x" });
    try testing.expectEqual(first.hash, (try walk(arena_state.allocator(), io, cwd)).hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "two" });
    try testing.expect(first.hash != (try walk(arena_state.allocator(), io, cwd)).hash);
}

test "tree print: proof works past 20k files and 1 MiB and detects tracked same-mtime edits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    // Create 20,500 files with >55-byte paths (>20k entries and >1 MiB if listed in full).
    const dirs = 205;
    const per_dir = 100;
    for (0..dirs) |d| {
        var dir_buf: [64]u8 = undefined;
        const dir_name = try std.fmt.bufPrint(
            &dir_buf,
            "dir_for_large_repo_proof_past_one_mib_cap_{d:0>3}",
            .{d},
        );
        try tmp.dir.createDir(io, dir_name, .default_dir);
        var sub = try tmp.dir.openDir(io, dir_name, .{});
        defer sub.close(io);
        for (0..per_dir) |f| {
            var name_buf: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "file_{d:0>2}.txt", .{f});
            (try sub.createFile(io, name, .{})).close(io);
        }
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "good\nx 1\n" });
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "large" });

    var cache: ChangedFiles = .init(gpa, io);
    defer cache.deinit();
    const tree: Tree = .{ .io = io, .cwd = cwd, .index_cache = &cache };
    const clean1 = (try tree.proof(gpa)) orelse return error.MissingProof;
    const clean2 = (try tree.proof(gpa)) orelse return error.MissingProof;
    try testing.expectEqual(clean1, clean2);

    // Same-size edit with original mtime restored must produce a different proof.
    const orig_stat = try tmp.dir.statFile(io, "target.txt", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "good\nx 2\n" });
    try tmp.dir.setTimestamps(io, "target.txt", .{
        .modify_timestamp = .{ .new = orig_stat.mtime },
    });
    const dirty = (try tree.proof(gpa)) orelse return error.MissingProof;
    try testing.expect(!std.mem.eql(u8, &clean1, &dirty));

    // A new untracked file also changes the proof.
    try tmp.dir.writeFile(io, .{ .sub_path = "untracked.txt", .data = "hi\n" });
    const with_untracked = (try tree.proof(gpa)) orelse return error.MissingProof;
    try testing.expect(!std.mem.eql(u8, &dirty, &with_untracked));
}

test "tree print: diff_print returns the new baseline and respects subdirectory scope" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "root\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const sub_cwd = try std.fs.path.join(gpa, &.{ cwd, "sub" });
    defer gpa.free(sub_cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "base" });

    const sub_tree: Tree = .{ .io = io, .cwd = sub_cwd };
    const before = try sub_tree.take(gpa, .{});
    // Editing outside sub/ does not change sub's print.
    try tmp.dir.writeFile(io, .{ .sub_path = "other.txt", .data = "changed\n" });
    const outside = try sub_tree.diff_print(gpa, before);
    try testing.expectEqual(Tree.Diff.unchanged, outside.diff);
    try testing.expectEqual(before, outside.print);
    // Editing inside sub/ changes sub's print and diff_print returns the fresh baseline.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "two\n" });
    const inside = try sub_tree.diff_print(gpa, before);
    try testing.expectEqual(Tree.Diff.changed, inside.diff);
    try testing.expectEqual(try sub_tree.take(gpa, .{}), inside.print);
    // Committing the change is unchanged against the old baseline and updates HEAD in .print.
    try run_git(io, cwd, &.{ "add", "-A" });
    try run_git(io, cwd, &.{ "commit", "-q", "-m", "next" });
    const committed = try sub_tree.diff_print(gpa, inside.print);
    try testing.expectEqual(Tree.Diff.unchanged, committed.diff);
    try testing.expectEqual(try sub_tree.take(gpa, .{}), committed.print);
    try testing.expect(!std.mem.eql(u8, inside.print.base_id(), committed.print.base_id()));
}

test "tree print: proof rejects symlinks, gitlinks, flags, autocrlf and clean filters" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Helper to create a clean committed repo under root/<name>.
    const make_repo = struct {
        fn run(io_arg: Io, alloc: Allocator, base: []const u8, name: []const u8) ![]u8 {
            const dir = try std.fs.path.join(alloc, &.{ base, name });
            errdefer alloc.free(dir);
            try Io.Dir.cwd().createDirPath(io_arg, dir);
            try run_git(io_arg, dir, &.{ "init", "-q" });
            const file = try std.fs.path.join(alloc, &.{ dir, "a.txt" });
            defer alloc.free(file);
            try Io.Dir.cwd().writeFile(io_arg, .{ .sub_path = file, .data = "one\n" });
            try run_git(io_arg, dir, &.{ "add", "a.txt" });
            try run_git(io_arg, dir, &.{ "commit", "-qm", "init" });
            return dir;
        }
    }.run;

    // 1. Tracked symlink (0120000) -> proof returns null.
    const sym_repo = make_repo(io, gpa, root, "sym") catch return error.SkipZigTest;
    defer gpa.free(sym_repo);
    const sym_tree: Tree = .{ .io = io, .cwd = sym_repo };
    try testing.expect((try sym_tree.proof(gpa)) != null);
    const link_path = try std.fs.path.join(gpa, &.{ sym_repo, "link.txt" });
    defer gpa.free(link_path);
    try Io.Dir.cwd().symLink(io, "a.txt", link_path, .{});
    try run_git(io, sym_repo, &.{ "add", "link.txt" });
    try run_git(io, sym_repo, &.{ "commit", "-qm", "symlink" });
    try testing.expectEqual(@as(?Proof, null), try sym_tree.proof(gpa));

    // 2. Gitlink / submodule (0160000) -> proof returns null.
    const sub_src = try make_repo(io, gpa, root, "sub_src");
    defer gpa.free(sub_src);
    const gl_repo = try make_repo(io, gpa, root, "gitlink");
    defer gpa.free(gl_repo);
    try run_git(
        io,
        gl_repo,
        &.{ "-c", "protocol.file.allow=always", "submodule", "-q", "add", sub_src, "mod" },
    );
    try run_git(io, gl_repo, &.{ "commit", "-qm", "sub" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = gl_repo }).proof(gpa));

    // 3. assume-unchanged and skip-worktree (including index version 4) -> proof returns null.
    const au_repo = try make_repo(io, gpa, root, "assume");
    defer gpa.free(au_repo);
    try run_git(io, au_repo, &.{ "update-index", "--index-version", "4" });
    try testing.expect((try (Tree{ .io = io, .cwd = au_repo }).proof(gpa)) != null);
    try run_git(io, au_repo, &.{ "update-index", "--assume-unchanged", "a.txt" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = au_repo }).proof(gpa));
    try run_git(io, au_repo, &.{ "update-index", "--no-assume-unchanged", "a.txt" });
    try testing.expect((try (Tree{ .io = io, .cwd = au_repo }).proof(gpa)) != null);
    try run_git(io, au_repo, &.{ "update-index", "--skip-worktree", "a.txt" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = au_repo }).proof(gpa));

    // 4. core.ignoreStat=true still detects edits via -c core.ignoreStat=false.
    const ig_repo = try make_repo(io, gpa, root, "ignorestat");
    defer gpa.free(ig_repo);
    try run_git(io, ig_repo, &.{ "config", "core.ignoreStat", "true" });
    const ig_tree: Tree = .{ .io = io, .cwd = ig_repo };
    const before_ig = (try ig_tree.proof(gpa)) orelse return error.MissingProof;
    const ig_file = try std.fs.path.join(gpa, &.{ ig_repo, "a.txt" });
    defer gpa.free(ig_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ig_file, .data = "two\n" });
    const after_ig = (try ig_tree.proof(gpa)) orelse return error.MissingProof;
    try testing.expect(!std.mem.eql(u8, &before_ig, &after_ig));

    // 5. core.autocrlf=true, filter.*.clean, and normalizing .gitattributes -> proof returns null.
    const crlf_repo = try make_repo(io, gpa, root, "autocrlf");
    defer gpa.free(crlf_repo);
    try run_git(io, crlf_repo, &.{ "config", "core.autocrlf", "true" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = crlf_repo }).proof(gpa));
    try run_git(io, crlf_repo, &.{ "config", "core.autocrlf", "false" });
    try testing.expect((try (Tree{ .io = io, .cwd = crlf_repo }).proof(gpa)) != null);
    try run_git(io, crlf_repo, &.{ "config", "filter.norm.clean", "cat" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = crlf_repo }).proof(gpa));
    try run_git(io, crlf_repo, &.{ "config", "--unset", "filter.norm.clean" });
    const attr_file = try std.fs.path.join(gpa, &.{ crlf_repo, ".gitattributes" });
    defer gpa.free(attr_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = attr_file, .data = "* text=auto\n" });
    try testing.expectEqual(@as(?Proof, null), try (Tree{ .io = io, .cwd = crlf_repo }).proof(gpa));
}

test "tree print: index-only staged changes match git diff HEAD on reset and commit" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    // skip: missing git binary on PATH.
    run_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v1\n" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try run_git(io, cwd, &.{ "commit", "-qm", "init" });
    const tree: Tree = .{ .io = io, .cwd = cwd };

    // Stage v2 then revert worktree to v1 (status: 1 MM, worktree == HEAD).
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v2\n" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v1\n" });
    const before_reset = try tree.take(gpa, .{});
    try run_git(io, cwd, &.{ "reset", "-q", "HEAD", "a.txt" });
    try testing.expectEqual(Tree.Diff.unchanged, (try tree.diff_print(gpa, before_reset)).diff);

    // Stage a new file then remove it from worktree (status: 1 AD, worktree == HEAD).
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new\n" });
    try run_git(io, cwd, &.{ "add", "b.txt" });
    try tmp.dir.deleteFile(io, "b.txt");
    const before_ad = try tree.take(gpa, .{});
    try run_git(io, cwd, &.{ "reset", "-q", "HEAD", "b.txt" });
    try testing.expectEqual(Tree.Diff.unchanged, (try tree.diff_print(gpa, before_ad)).diff);

    // Commit a staged-only change (1 MM -> commit): worktree did not change vs old HEAD.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v2\n" });
    try run_git(io, cwd, &.{ "add", "a.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v1\n" });
    const before_commit = try tree.take(gpa, .{});
    try run_git(io, cwd, &.{ "commit", "-qm", "staged-only" });
    try testing.expectEqual(Tree.Diff.unchanged, (try tree.diff_print(gpa, before_commit)).diff);
}

test "tree print: git_scope canonicalizes symlinked subdir and cross-repo symlinks" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);

    // Repo A with a long subdirectory name and a short symlink pointing into it.
    const repo_a = try std.fs.path.join(gpa, &.{ base, "repo_alpha_long_name" });
    defer gpa.free(repo_a);
    const sub_a = try std.fs.path.join(gpa, &.{ repo_a, "nested_subdirectory_path" });
    defer gpa.free(sub_a);
    try Io.Dir.cwd().createDirPath(io, sub_a);
    run_git(io, repo_a, &.{ "init", "-q" }) catch return error.SkipZigTest;
    const out_file = try std.fs.path.join(gpa, &.{ repo_a, "outside.txt" });
    defer gpa.free(out_file);
    const in_file = try std.fs.path.join(gpa, &.{ sub_a, "inside.txt" });
    defer gpa.free(in_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_file, .data = "out1\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = in_file, .data = "in1\n" });
    try run_git(io, repo_a, &.{ "add", "-A" });
    try run_git(io, repo_a, &.{ "commit", "-qm", "init-a" });

    const short_link = try std.fs.path.join(gpa, &.{ base, "s" });
    defer gpa.free(short_link);
    try Io.Dir.cwd().symLink(io, sub_a, short_link, .{});

    var cache: ChangedFiles = .init(gpa, io);
    defer cache.deinit();
    const sym_tree: Tree = .{ .io = io, .cwd = short_link, .index_cache = &cache };
    const before = try sym_tree.take(gpa, .{});
    // Edit outside the symlinked subdir must not change the print.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_file, .data = "out2\n" });
    try testing.expectEqual(Tree.Diff.unchanged, (try sym_tree.diff_print(gpa, before)).diff);
    // Edit inside the symlinked subdir must change the print.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = in_file, .data = "in2\n" });
    try testing.expectEqual(Tree.Diff.changed, (try sym_tree.diff_print(gpa, before)).diff);

    // Cross-repo symlink: link inside repo A pointing to repo B must use repo B's index.
    const repo_b = try std.fs.path.join(gpa, &.{ base, "repo_b" });
    defer gpa.free(repo_b);
    try Io.Dir.cwd().createDirPath(io, repo_b);
    try run_git(io, repo_b, &.{ "init", "-q" });
    const b_file = try std.fs.path.join(gpa, &.{ repo_b, "b.txt" });
    defer gpa.free(b_file);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = b_file, .data = "b1\n" });
    try run_git(io, repo_b, &.{ "add", "b.txt" });
    try run_git(io, repo_b, &.{ "commit", "-qm", "init-b" });

    const link_in_a = try std.fs.path.join(gpa, &.{ repo_a, "to_b" });
    defer gpa.free(link_in_a);
    try Io.Dir.cwd().symLink(io, repo_b, link_in_a, .{});

    const cross_tree: Tree = .{ .io = io, .cwd = link_in_a, .index_cache = &cache };
    const direct_b: Tree = .{ .io = io, .cwd = repo_b, .index_cache = &cache };
    const p_cross = (try cross_tree.proof(gpa)) orelse return error.MissingProof;
    const p_direct = (try direct_b.proof(gpa)) orelse return error.MissingProof;
    try testing.expectEqual(p_direct, p_cross);
    try testing.expectEqual(try direct_b.take(gpa, .{}), try cross_tree.take(gpa, .{}));
}

fn build_v4_index(
    gpa: Allocator,
    entry_count: u32,
    entries_body: []const u8,
    ext_bytes: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "DIRC");
    var v4: [4]u8 = undefined;
    std.mem.writeInt(u32, &v4, 4, .big);
    try out.appendSlice(gpa, &v4);
    var cnt: [4]u8 = undefined;
    std.mem.writeInt(u32, &cnt, entry_count, .big);
    try out.appendSlice(gpa, &cnt);
    try out.appendSlice(gpa, entries_body);
    try out.appendSlice(gpa, ext_bytes);
    // Trailing 20-byte SHA-1 checksum placeholder.
    try out.appendNTimes(gpa, 0, 20);
    return out.toOwnedSlice(gpa);
}

fn append_v4_entry_header(out: *std.ArrayList(u8), gpa: Allocator, mode: u32) !void {
    // 24 bytes stat fields, 4 bytes mode, 12 bytes uid/gid/size, 20 bytes sha1, 2 bytes flags = 62 bytes.
    try out.appendNTimes(gpa, 0, 24);
    var m: [4]u8 = undefined;
    std.mem.writeInt(u32, &m, mode, .big);
    try out.appendSlice(gpa, &m);
    try out.appendNTimes(gpa, 0, 12 + 20 + 2);
}

test "tree print: index_entries_safe rejects v4 varint overflow and non-optional extensions" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid baseline: 1 regular entry + optional 'TREE' extension.
    var valid_entries: std.ArrayList(u8) = .empty;
    defer valid_entries.deinit(gpa);
    try append_v4_entry_header(&valid_entries, gpa, 0o100644);
    try valid_entries.appendSlice(gpa, &.{ 0x00, 'a', 0x00 });
    const tree_ext = [_]u8{ 'T', 'R', 'E', 'E', 0, 0, 0, 0 };
    const valid_idx = try build_v4_index(gpa, 1, valid_entries.items, &tree_ext);
    defer gpa.free(valid_idx);
    var attrs: std.ArrayList([]const u8) = .empty;
    try testing.expect(try index_entries_safe(arena, valid_idx, 20, &attrs));

    // Malformed v4 varint that wraps modulo 2^64 to strip_len=0 must be rejected.
    var ov_entries: std.ArrayList(u8) = .empty;
    defer ov_entries.deinit(gpa);
    try append_v4_entry_header(&ov_entries, gpa, 0o100644);
    try ov_entries.appendSlice(gpa, &.{ 0x00, 'a', 0x00 });
    try append_v4_entry_header(&ov_entries, gpa, 0o100644);
    try ov_entries.appendSlice(gpa, &.{
        0x80, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xff, 0x00, 'b', 0x00,
    });
    const ov_idx = try build_v4_index(gpa, 2, ov_entries.items, &.{});
    defer gpa.free(ov_idx);
    try testing.expect(!try index_entries_safe(arena, ov_idx, 20, &attrs));

    // Unknown mandatory extension ('xabc') and zeroed trailing extension bytes must be rejected.
    const mandatory_ext = [_]u8{ 'x', 'a', 'b', 'c', 0, 0, 0, 0 };
    const mandatory_idx = try build_v4_index(gpa, 1, valid_entries.items, &mandatory_ext);
    defer gpa.free(mandatory_idx);
    try testing.expect(!try index_entries_safe(arena, mandatory_idx, 20, &attrs));

    const zero_ext = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    const zero_idx = try build_v4_index(gpa, 1, valid_entries.items, &zero_ext);
    defer gpa.free(zero_idx);
    try testing.expect(!try index_entries_safe(arena, zero_idx, 20, &attrs));
}

test "tree print: proof blocks on global attributes, valueless autocrlf, dotted/process filters, relative/tilde attributesfile, and gitignored root .gitattributes" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const make_repo = struct {
        fn call(tio: Io, alloc: Allocator, base: []const u8, name: []const u8) ![]u8 {
            const dir = try std.fs.path.join(alloc, &.{ base, name });
            errdefer alloc.free(dir);
            try Io.Dir.cwd().createDirPath(tio, dir);
            try run_git(tio, dir, &.{ "init", "-q" });
            const f = try std.fs.path.join(alloc, &.{ dir, "a.txt" });
            defer alloc.free(f);
            try Io.Dir.cwd().writeFile(tio, .{ .sub_path = f, .data = "one\n" });
            try run_git(tio, dir, &.{ "add", "a.txt" });
            try run_git(tio, dir, &.{ "commit", "-qm", "init" });
            return dir;
        }
    }.call;

    const repo = make_repo(io, gpa, root, "repo") catch return error.SkipZigTest;
    defer gpa.free(repo);
    const home_dir = try std.fs.path.join(gpa, &.{ root, "fake_home" });
    defer gpa.free(home_dir);
    try Io.Dir.cwd().createDirPath(io, home_dir);
    const xdg_dir = try std.fs.path.join(gpa, &.{ root, "fake_xdg" });
    defer gpa.free(xdg_dir);
    try Io.Dir.cwd().createDirPath(io, xdg_dir);

    var env_map = try testing.environ.createMap(gpa);
    defer env_map.deinit();
    var git_env = try git_environment(gpa, &env_map);
    defer git_env.deinit();
    try git_env.put("HOME", home_dir);
    try git_env.put("XDG_CONFIG_HOME", xdg_dir);
    try git_env.put("GIT_CONFIG_NOSYSTEM", "1");
    try git_env.put("GIT_CONFIG_GLOBAL", "/dev/null");

    const tree: Tree = .{ .io = io, .cwd = repo, .git_env = &git_env };
    try testing.expect((try tree.proof(gpa)) != null);

    // B1a: core.attributesfile unset -> $XDG_CONFIG_HOME/git/attributes blocks proof.
    const xdg_git = try std.fs.path.join(gpa, &.{ xdg_dir, "git" });
    defer gpa.free(xdg_git);
    try Io.Dir.cwd().createDirPath(io, xdg_git);
    const xdg_attr = try std.fs.path.join(gpa, &.{ xdg_git, "attributes" });
    defer gpa.free(xdg_attr);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = xdg_attr, .data = "* text=auto\n" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try Io.Dir.cwd().deleteFile(io, xdg_attr);

    // B1c: unreadable/non-regular $XDG_CONFIG_HOME/git/attributes fails closed.
    try Io.Dir.cwd().createDirPath(io, xdg_attr);
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try Io.Dir.cwd().deleteDir(io, xdg_attr);

    // B1b: XDG_CONFIG_HOME unset -> $HOME/.config/git/attributes blocks proof.
    _ = git_env.swapRemove("XDG_CONFIG_HOME");
    const home_git = try std.fs.path.join(gpa, &.{ home_dir, ".config", "git" });
    defer gpa.free(home_git);
    try Io.Dir.cwd().createDirPath(io, home_git);
    const home_attr = try std.fs.path.join(gpa, &.{ home_git, "attributes" });
    defer gpa.free(home_attr);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = home_attr, .data = "* eol=lf\n" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try Io.Dir.cwd().deleteFile(io, home_attr);
    try testing.expect((try tree.proof(gpa)) != null);

    // B2: valueless `core.autocrlf` in .git/config means true -> blocks proof.
    const git_cfg = try std.fs.path.join(gpa, &.{ repo, ".git", "config" });
    defer gpa.free(git_cfg);
    const orig_cfg = try Io.Dir.cwd().readFileAlloc(io, git_cfg, gpa, .limited(1 << 20));
    defer gpa.free(orig_cfg);
    const with_valueless = try std.fmt.allocPrint(gpa, "{s}\n[core]\n\tautocrlf\n", .{orig_cfg});
    defer gpa.free(with_valueless);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = git_cfg, .data = with_valueless });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = git_cfg, .data = orig_cfg });
    try testing.expect((try tree.proof(gpa)) != null);

    // B3a: dotted filter name `filter.my.tool.clean` -> blocks proof.
    try run_git(io, repo, &.{ "config", "filter.my.tool.clean", "cat" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try run_git(io, repo, &.{ "config", "--unset", "filter.my.tool.clean" });

    // B3b: process filter `filter.lfs.process` -> blocks proof.
    try run_git(io, repo, &.{ "config", "filter.lfs.process", "git-lfs filter-process" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try run_git(io, repo, &.{ "config", "--unset", "filter.lfs.process" });
    try testing.expect((try tree.proof(gpa)) != null);

    // B4a: relative core.attributesfile resolves against tree.cwd -> blocks proof.
    const rel_attr = try std.fs.path.join(gpa, &.{ repo, "local.attrs" });
    defer gpa.free(rel_attr);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = rel_attr, .data = "* text=auto\n" });
    try run_git(io, repo, &.{ "config", "core.attributesfile", "local.attrs" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try Io.Dir.cwd().deleteFile(io, rel_attr);

    // B4b: `~user/...` core.attributesfile -> unresolvable, fails closed.
    try run_git(io, repo, &.{ "config", "core.attributesfile", "~otheruser/gitattributes" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
    try run_git(io, repo, &.{ "config", "--unset", "core.attributesfile" });
    try testing.expect((try tree.proof(gpa)) != null);

    // B5: gitignored root `.gitattributes` when cwd is repo_root -> blocks proof.
    const exclude_path = try std.fs.path.join(gpa, &.{ repo, ".git", "info", "exclude" });
    defer gpa.free(exclude_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = exclude_path, .data = ".gitattributes\n" });
    const root_attr = try std.fs.path.join(gpa, &.{ repo, ".gitattributes" });
    defer gpa.free(root_attr);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = root_attr, .data = "* text=auto\n" });
    try testing.expectEqual(@as(?Proof, null), try tree.proof(gpa));
}
