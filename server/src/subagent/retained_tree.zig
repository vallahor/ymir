//! Retains the committed source of one execution before cleanup can remove its checkout.
//! The pool creates and reads Git facts. Only the scheduler owner can save the result.

const std = @import("std");
const Io = std.Io;
const Run = @import("run.zig").Run;
const branch_ledger = @import("branch_ledger.zig");
const prep = @import("prep.zig");
const artifacts = @import("cleanup_artifacts.zig");
const eql = std.mem.eql;

pub const OUTPUT_BYTES_MAX = 64 * 1024;
pub const PATH_BYTES_MAX = prep.PATH_MAX;
const REF_BYTES_MAX = PATH_BYTES_MAX;
const TIP_BYTES_MAX = 64;
const ID_BYTES_MAX = 48;
pub const Error = error{Canceled};

pub const Refusal = enum {
    incomplete,
    ref_changed,
    branch_changed,
    repo_lookup,
    repo_unresolved,
    invalid_ref,
    generation_changed,
    ref_conflict,
    identity_uncertain,
    identity_changed,
    save_failed,
    source_changed,
    owner_changed,

    pub fn text(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .incomplete => "retained source identity is incomplete",
            .ref_changed => "retained source ref is missing or changed",
            .branch_changed => "retained source branch is missing or changed; no replacement was adopted",
            .repo_lookup => "cleanup pending: cannot resolve source repository",
            .repo_unresolved => "cleanup pending: unresolved source repository",
            .invalid_ref => "cleanup pending: invalid retained source ref",
            .generation_changed => "cleanup pending: retained generation identity changed",
            .ref_conflict => "cleanup pending: retained source ref conflicts or could not be created",
            .identity_uncertain => "cleanup pending: source directory identity is uncertain",
            .identity_changed => "cleanup pending: source directory identity changed",
            .save_failed => "cleanup pending: retained source metadata could not be saved",
            .source_changed => "cleanup pending: source changed before removal",
            .owner_changed => "cleanup pending: owner changed before removal",
        };
    }

    pub fn cleanup_text(refusal: Refusal) []const u8 {
        return switch (refusal) {
            inline .incomplete, .ref_changed, .branch_changed => |tag| "cleanup pending: " ++ (comptime tag.text()),
            else => refusal.text(),
        };
    }
};

/// Decode only the pinned refusal texts at the DB boundary. Other cleanup text is not
/// part of the subagent status contract.
pub fn cleanup_refusal(why: []const u8) ?Refusal {
    const map = comptime blk: {
        const tags = std.meta.tags(Refusal);
        var entries: [tags.len]struct { []const u8, Refusal } = undefined;
        for (tags, &entries) |refusal, *entry| entry.* = .{ refusal.cleanup_text(), refusal };
        break :blk std.StaticStringMap(Refusal).initComptime(entries);
    };
    return map.get(why);
}

pub const Git = union(enum) { succeeded: []const u8, failed: []const u8 };

/// The caller owns the scratch buffer; the next command invalidates the output.
pub fn git(io: Io, memory: []u8, root: []const u8, args: []const []const u8) std.process.RunError!Git {
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    var argv: [12][]const u8 = undefined;
    std.debug.assert(args.len <= argv.len - 3);
    argv[0..3].* = .{ "git", "-C", root };
    @memcpy(argv[3..][0..args.len], args);
    const result = try std.process.run(fixed.allocator(), io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = prep.git_deadline(io),
    });
    return if (result.term.eql(.success))
        .{ .succeeded = result.stdout }
    else
        .{ .failed = result.stderr };
}

fn output(io: Io, memory: []u8, root: []const u8, args: []const []const u8) Error!?[]const u8 {
    const result = git(io, memory, root, args) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return switch (result) {
        .succeeded => |bytes| bytes,
        .failed => null,
    };
}

fn line(bytes: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, bytes, "\n") orelse bytes;
}

pub fn canonical(io: Io, path: []const u8, buffer: []u8) Error!?[]const u8 {
    if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return null;
    var native: [Io.Dir.max_path_bytes]u8 = undefined;
    const size = Io.Dir.realPathFileAbsolute(io, path, &native) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (size > buffer.len) return null;
    @memcpy(buffer[0..size], native[0..size]);
    return buffer[0..size];
}

const COMMON_ARGS = [_][]const u8{ "rev-parse", "--path-format=absolute", "--git-common-dir" };

fn direct_commit(io: Io, memory: []u8, repo: []const u8, ref: []const u8, tip: []const u8) Error!bool {
    if (tip.len != 40 and tip.len != TIP_BYTES_MAX) return false;
    const bytes = (try output(io, memory, repo, &.{ "for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)", "--", ref })) orelse
        return false;
    // A symref or an annotated tag is not the generation ref set by our CAS.
    var expected: [REF_BYTES_MAX + TIP_BYTES_MAX + 12]u8 = undefined;
    const record = std.mem.print(&expected, "{s}\x00{s}\x00commit\x00\n", .{ ref, tip }) catch
        return false;
    return eql(u8, bytes, record);
}

pub const ValidateOptions = struct { check_branch: bool = true };

/// Validates the saved ref and, unless disabled, the exact named branch; never adopts a branch.
pub fn validate(io: Io, memory: []u8, run: *const Run, options: ValidateOptions) Error!?Refusal {
    if (run.wt_ref.len == 0 or run.wt_tip.len == 0 or run.wt_repo.len == 0 or
        run.wt_saved_path.len == 0) return .incomplete;
    if (!try direct_commit(io, memory, run.wt_repo, run.wt_ref, run.wt_tip)) return .ref_changed;
    if (!options.check_branch or run.wt_branch.len == 0 or eql(u8, run.wt_branch, "HEAD"))
        return null;
    var buffer: [REF_BYTES_MAX]u8 = undefined;
    const branch = std.mem.print(&buffer, "refs/heads/{s}", .{run.wt_branch}) catch
        return .branch_changed;
    if (!try direct_commit(io, memory, run.wt_repo, branch, run.wt_tip)) return .branch_changed;
    return null;
}

pub const Identities = struct {
    tree_buffer: [ID_BYTES_MAX]u8 = undefined,
    admin_buffer: [ID_BYTES_MAX]u8 = undefined,
    tree_size: u8 = 0,
    admin_size: u8 = 0,

    pub fn tree(ids: *const Identities) []const u8 {
        return ids.tree_buffer[0..ids.tree_size];
    }

    pub fn admin(ids: *const Identities) []const u8 {
        return ids.admin_buffer[0..ids.admin_size];
    }
};

fn directory_id(path: []const u8, buffer: []u8) ?u8 {
    switch (@import("builtin").os.tag) {
        .linux, .macos, .freebsd => {},
        else => return null,
    }
    var sentinel: [PATH_BYTES_MAX + 1]u8 = undefined;
    const name = std.mem.printSentinel(&sentinel, "{s}", .{path}, 0) catch return null;
    // Linux C libraries expose `statx`, not `fstatat`; the other systems `fstatat`.
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .INO = true };
        const flags = linux.AT.SYMLINK_NOFOLLOW;
        if (std.c.statx(std.c.AT.FDCWD, name, flags, mask, &status) != 0) return null;
        if (status.mode & std.c.S.IFMT != std.c.S.IFDIR or status.ino == 0) return null;
        const device = linux_device(status.dev_major, status.dev_minor);
        const result = std.mem.print(buffer, "{d}/{d}", .{ device, status.ino }) catch return null;
        return @intCast(result.len);
    }
    var stat: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, name, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    if (stat.mode & std.c.S.IFMT != std.c.S.IFDIR or stat.ino == 0) return null;
    const result = std.mem.print(buffer, "{d}/{d}", .{ stat.dev, stat.ino }) catch return null;
    return @intCast(result.len);
}

/// The `st_dev` value of a device: the `makedev` encoding of the GNU and musl C libraries.
fn linux_device(major: u32, minor: u32) u64 {
    const high: u64 = major;
    const low: u64 = minor;
    return ((high & 0xfffff000) << 32) | ((high & 0xfff) << 8) |
        ((low & 0xffffff00) << 12) | (low & 0xff);
}

fn registry_contains(io: Io, memory: []u8, repo: []const u8, tree: []const u8) Error!?bool {
    const bytes = (try output(io, memory, repo, &.{ "worktree", "list", "--porcelain", "-z" })) orelse return null;
    if (!std.mem.startsWith(u8, bytes, "worktree ") or !std.mem.endsWith(u8, bytes, "\x00\x00"))
        return null;
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        const path = std.mem.cutPrefix(u8, record, "worktree ") orelse continue;
        if (eql(u8, path, tree)) return true;
        if (!std.fs.path.isAbsolute(path)) return null;
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const resolved = (try canonical(io, path, &path_buffer)) orelse return null;
        if (eql(u8, resolved, tree)) return true;
    }
    return false;
}

/// Checks both the registered linked checkout and its private admin directory. A main
/// checkout, an aliased leaf or a changed common directory never grants removal authority.
pub fn identity(io: Io, memory: []u8, tree: []const u8, repo: []const u8, out: *Identities) Error!bool {
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const resolved = (try canonical(io, tree, &path_buffer)) orelse return false;
    if (!eql(u8, resolved, tree)) return false;
    const common = (try output(io, memory, tree, &COMMON_ARGS)) orelse return false;
    const common_path = (try canonical(io, line(common), &path_buffer)) orelse return false;
    if (!eql(u8, common_path, repo)) return false;
    const admin = (try output(io, memory, tree, &.{ "rev-parse", "--absolute-git-dir" })) orelse
        return false;
    const admin_path = (try canonical(io, line(admin), &path_buffer)) orelse return false;
    if (!eql(u8, admin_path, line(admin))) return false;
    const parent = std.fs.path.dirname(admin_path) orelse return false;
    if (!eql(u8, std.fs.path.basename(parent), "worktrees")) return false;
    if (!eql(u8, std.fs.path.dirname(parent) orelse return false, repo)) return false;
    out.tree_size = directory_id(tree, &out.tree_buffer) orelse return false;
    out.admin_size = directory_id(admin_path, &out.admin_buffer) orelse return false;
    return (try registry_contains(io, memory, repo, tree)) orelse false;
}

/// Both kinds of absence are required. A permissions error is not absence.
pub fn registry_absent(io: Io, memory: []u8, repo: []const u8, canonical_path: []const u8) Error!bool {
    if (!std.fs.path.isAbsolute(canonical_path)) return false;
    if (Io.Dir.cwd().statFile(io, canonical_path, .{ .follow_symlinks = false })) |_| {
        return false;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.Canceled => return error.Canceled,
        else => return false,
    }
    const listed = (try registry_contains(io, memory, repo, canonical_path)) orelse return false;
    return !listed;
}

pub const Generation = struct {
    ref_buffer: [REF_BYTES_MAX]u8 = undefined,
    tip_buffer: [TIP_BYTES_MAX]u8 = undefined,
    repo_buffer: [PATH_BYTES_MAX]u8 = undefined,
    path_buffer: [PATH_BYTES_MAX]u8 = undefined,
    ref_size: u16 = 0,
    tip_size: u8 = 0,
    repo_size: u16 = 0,
    path_size: u16 = 0,
    ids: Identities = .{},

    pub fn fields(source: *const Generation, branch: []const u8) Run {
        return .{
            .wt_ref = source.ref_buffer[0..source.ref_size],
            .wt_tip = source.tip_buffer[0..source.tip_size],
            .wt_repo = source.repo_buffer[0..source.repo_size],
            .wt_saved_path = source.path_buffer[0..source.path_size],
            .wt_branch = branch,
            .wt_identity = source.ids.tree(),
            .wt_admin_identity = source.ids.admin(),
        };
    }
};

pub fn repository(io: Io, memory: []u8, path: []const u8, buffer: []u8) Error!?Refusal {
    const common = (try output(io, memory, path, &COMMON_ARGS)) orelse return .repo_lookup;
    const resolved = (try canonical(io, line(common), buffer)) orelse return .repo_unresolved;
    if (resolved.len == buffer.len) return .repo_unresolved;
    buffer[resolved.len] = 0;
    return null;
}

/// Observe and retain a single clean source. The caller must save the output before removal.
pub fn retain(io: Io, memory: []u8, root: []const u8, run: *const Run, source: *Generation) Error!?Refusal {
    if (try repository(io, memory, run.wt_path, &source.repo_buffer)) |why| return why;
    const repo = std.mem.sliceTo(&source.repo_buffer, 0);
    source.repo_size = @intCast(repo.len);
    const root_common = (try output(io, memory, root, &COMMON_ARGS)) orelse return .identity_uncertain;
    var root_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const root_repo = (try canonical(io, line(root_common), &root_buffer)) orelse
        return .identity_uncertain;
    if (!eql(u8, root_repo, repo)) return .identity_uncertain;
    const path = (try canonical(io, run.wt_path, &source.path_buffer)) orelse
        return .identity_uncertain;
    source.path_size = @intCast(path.len);
    const ref = std.mem.print(&source.ref_buffer, "refs/ymir/retained/{s}/{d}", .{
        run.id, run.attempts,
    }) catch return .invalid_ref;
    source.ref_size = @intCast(ref.len);
    if (try output(io, memory, repo, &.{ "check-ref-format", ref }) == null) return .invalid_ref;
    const raw_tip = (try output(io, memory, path, &.{ "rev-parse", "--verify", "HEAD^{commit}" })) orelse return .source_changed;
    const hash = line(raw_tip);
    if (hash.len != 40 and hash.len != TIP_BYTES_MAX) return .source_changed;
    @memcpy(source.tip_buffer[0..hash.len], hash);
    source.tip_size = @intCast(hash.len);
    const saved = source.fields(run.wt_branch);
    if (eql(u8, run.wt_ref, ref)) {
        if (!eql(u8, run.wt_tip, saved.wt_tip) or !eql(u8, run.wt_repo, repo) or
            !eql(u8, run.wt_saved_path, path)) return .generation_changed;
    } else {
        const zeroes: [TIP_BYTES_MAX]u8 = @splat('0');
        if (try output(io, memory, repo, &.{ "update-ref", "--no-deref", ref, saved.wt_tip, zeroes[0..saved.wt_tip.len] }) == null) {
            if (!try direct_commit(io, memory, repo, ref, saved.wt_tip)) return .ref_conflict;
        }
    }
    if (try validate(io, memory, &saved, .{})) |why| return why;
    if (!try identity(io, memory, path, repo, &source.ids)) return .identity_uncertain;
    if (run.wt_identity.len != 0 and eql(u8, run.wt_saved_path, path)) {
        if (!eql(u8, run.wt_identity, source.ids.tree()) or
            !eql(u8, run.wt_admin_identity, source.ids.admin())) return .identity_changed;
    }
    return null;
}

/// Never let Git implicitly discard work or a live artifact transaction: Git removes ignored
/// files without asking, and a live process can still write them. Build outputs may go
/// (`cleanup_artifacts.tree_work`); other ignored files hold.
pub fn ready_to_remove(
    io: Io,
    memory: []u8,
    saved: *const Run,
    run_id: []const u8,
) Error!?Refusal {
    if (try validate(io, memory, saved, .{})) |why| return why;
    var ids: Identities = .{};
    if (!try identity(io, memory, saved.wt_saved_path, saved.wt_repo, &ids)) return .source_changed;
    if (!eql(u8, ids.tree(), saved.wt_identity) or !eql(u8, ids.admin(), saved.wt_admin_identity))
        return .source_changed;
    const path = saved.wt_saved_path;
    const admin = (try output(io, memory, path, &.{ "rev-parse", "--absolute-git-dir" })) orelse
        return .source_changed;
    var marker_buffer: [PATH_BYTES_MAX + 48]u8 = undefined;
    for ([_][]const u8{ "ymir-owned-artifacts.build.json", "ymir-owned-artifacts.json.tmp" }) |name| {
        const marker = std.mem.print(&marker_buffer, "{s}/{s}", .{ line(admin), name }) catch
            return .source_changed;
        if (Io.Dir.cwd().statFile(io, marker, .{ .follow_symlinks = false })) |_| {
            return .source_changed;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.Canceled => return error.Canceled,
            else => return .source_changed,
        }
    }
    const head = (try output(io, memory, path, &.{ "rev-parse", "--verify", "HEAD^{commit}" })) orelse return .source_changed;
    if (!eql(u8, line(head), saved.wt_tip)) return .source_changed;
    const branch = (try output(io, memory, path, &.{ "rev-parse", "--abbrev-ref", "HEAD" })) orelse return .source_changed;
    const expected = if (saved.wt_branch.len == 0) "HEAD" else saved.wt_branch;
    if (!eql(u8, line(branch), expected)) return .source_changed;
    var held_buffer: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const work = artifacts.tree_work_for_run(
        io,
        memory,
        path,
        run_id,
        &held_buffer,
    ) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.NotWorktree => return .source_changed,
    };
    const held = work orelse return .source_changed;
    if (held.len != 0) return .source_changed;
    return null;
}

/// A merged managed branch can go only after a verified git bundle is written and it still
/// points to the saved tip.
pub fn remove_merged_branch(
    io: Io,
    memory: []u8,
    saved: *const Run,
    id: []const u8,
    base: []const u8,
    bundle_path: []const u8,
) Error!bool {
    if (base.len == 0 or eql(u8, base, "HEAD") or bundle_path.len == 0) return false;
    var buffer: [REF_BYTES_MAX]u8 = undefined;
    const ref = std.mem.print(&buffer, "refs/heads/ymir/{s}", .{id}) catch return false;
    if (!eql(u8, ref["refs/heads/".len..], saved.wt_branch)) return false;
    if (try output(io, memory, saved.wt_repo, &.{ "merge-base", "--is-ancestor", saved.wt_tip, base }) == null)
        return false;
    const registry = (try output(io, memory, saved.wt_repo, &.{
        "worktree", "list", "--porcelain", "-z",
    })) orelse return false;
    if (!std.mem.startsWith(u8, registry, "worktree ") or
        !std.mem.endsWith(u8, registry, "\x00\x00")) return false;
    var entries = std.mem.splitScalar(u8, registry, 0);
    while (entries.next()) |entry| {
        const branch = std.mem.cutPrefix(u8, entry, "branch ") orelse continue;
        if (eql(u8, branch, ref)) return false;
    }
    _ = branch_ledger.delete_ref_with_bundle(
        io,
        memory,
        saved.wt_repo,
        saved.wt_branch,
        saved.wt_tip,
        bundle_path,
        .{ .base = base },
    ) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}
