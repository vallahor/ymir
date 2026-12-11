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
        print.hash = try hash_print_files(arena, gpa, tree.io, tree.cwd, parsed.changed.items);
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
            return proof_from_git(arena, tree, scope, index_before, parsed);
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
            print.hash = try hash_print_files(arena, gpa, tree.io, tree.cwd, parsed.changed.items);
            const result_proof = try proof_from_git(arena, tree, scope, index_before, parsed);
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
        now.hash = try hash_print_files(arena, gpa, tree.io, tree.cwd, parsed.changed.items);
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

fn git_scope(arena: Allocator, tree: Tree) error{OutOfMemory}!GitScope {
    const cwd_trimmed = std.mem.trimEnd(u8, tree.cwd, "/");
    const root_raw = (try ChangedFiles.git_root(arena, tree.io, cwd_trimmed)) orelse return .{};
    const root = std.mem.trimEnd(u8, root_raw, "/");
    if (cwd_trimmed.len <= root.len) return .{ .repo_root = root };
    const real_cwd = Io.Dir.cwd().realPathFileAlloc(tree.io, cwd_trimmed, arena) catch cwd_trimmed;
    const real_root = Io.Dir.cwd().realPathFileAlloc(tree.io, root, arena) catch root;
    const rc = std.mem.trimEnd(u8, real_cwd, "/");
    const rr = std.mem.trimEnd(u8, real_root, "/");
    if (rc.len > rr.len and std.mem.startsWith(u8, rc, rr) and rc[rr.len] == '/') {
        const sub = try std.fmt.allocPrint(arena, "{s}/", .{rc[rr.len + 1 ..]});
        return .{ .repo_root = root, .sub_prefix = sub, .is_subdir = true };
    }
    return .{ .repo_root = root };
}

const StatusParsed = struct {
    head_oid: []const u8 = "",
    saw_oid: bool = false,
    unknown: bool = false,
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
                const path = after_spaces(record, 8) orelse {
                    parsed.unknown = true;
                    continue;
                };
                if (strip_scope(path, sub_prefix)) |rel| try parsed.changed.append(arena, rel);
            },
            '2' => {
                const path = after_spaces(record, 9) orelse {
                    parsed.unknown = true;
                    continue;
                };
                const orig = parts.next() orelse "";
                if (strip_scope(path, sub_prefix)) |rel| try parsed.changed.append(arena, rel);
                if (record.len >= 4 and (record[2] == 'R' or record[3] == 'R')) {
                    if (strip_scope(orig, sub_prefix)) |rel| try parsed.changed.append(arena, rel);
                }
            },
            'u' => {
                const path = after_spaces(record, 10) orelse {
                    parsed.unknown = true;
                    continue;
                };
                if (strip_scope(path, sub_prefix)) |rel| try parsed.changed.append(arena, rel);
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
    var args_buf: [24][]const u8 = undefined;
    var n: usize = 0;
    if (for_proof) {
        args_buf[n] = "-c";
        args_buf[n + 1] = "core.checkStat=default";
        args_buf[n + 2] = "-c";
        args_buf[n + 3] = "core.trustctime=true";
        n += 4;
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

fn proof_from_git(
    arena: Allocator,
    tree: Tree,
    scope: GitScope,
    index_before: IndexState,
    parsed: StatusParsed,
) Allocator.Error!?Proof {
    if (parsed.unknown or !parsed.saw_oid) return null;
    var hash = ProofHash.init(.{});
    hash.update(&.{1});
    hash.update(parsed.head_oid);
    hash.update(&.{0});
    hash.update(scope.sub_prefix);
    hash.update(&.{0});
    var bytes_left = proof_bytes_max;
    switch (index_before) {
        .present => |p| {
            hash.update(&.{1});
            if (!proof_file(tree.io, p.path, &hash, &bytes_left)) return null;
        },
        .absent => hash.update(&.{0}),
        .none, .err => return null,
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
