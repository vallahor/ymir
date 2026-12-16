//! Pure read-only Git RPC helpers (`vcs/status` and `vcs/diff`) shared by the session host
//! (for runnerless/launching sessions) and the session runner.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");
const diff_meta = @import("diff_meta.zig");
const untracked = @import("untracked.zig");
const highlight = @import("../syntax/highlight.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../store/store.zig");
const run_module = @import("../subagent/run.zig");

/// The leading `git` arguments of `vcs/diff` and `vcs/status` that make a read-only Git call
/// safe before trust.
pub const GIT_SAFE_ARGS = 15;

/// Output byte cap for `vcs/diff` patches. `server/src/wire/frame.zig` fixes
/// `MESSAGE_BYTES_MAX = 4 * 1024 * 1024`: at worst-case 6-byte JSON escapes, 512 KiB
/// expands to 3 MiB, leaving 1 MiB for file metadata, omitted rows, spans and framing.
pub const DIFF_BYTES_MAX: usize = 512 * 1024;
pub const DIFF_TIMEOUT_MS: u32 = 2000;
pub const DIFF_OMITTED_MAX: usize = 1024;

pub const DiffJob = struct {
    id: []const u8,
    target_dir: []const u8,
    against: ?[]const u8,
    path: []const u8,
    worktree_out: ?[]const u8,
    base_out: ?[]const u8,
    shared: bool,
    start_ns: u64 = 0,
};

pub const DiffOutcome = union(enum) {
    ok: protocol.VcsDiffResult,
    timed_out,
    failed,
    no_git,
    not_found,
    out_of_memory,
    canceled,
};

pub const SubagentWorktree = struct {
    folder: []const u8,
    worktree: ?[]const u8,
    base: ?[]const u8,
};

pub const SubagentLookup = union(enum) {
    ok: SubagentWorktree,
    invalid_subagent,
    not_found,
    outside,
};

pub fn safe_git_args(target_dir: []const u8) [GIT_SAFE_ARGS][]const u8 {
    return .{
        "git",
        "--no-optional-locks",
        "--literal-pathspecs",
        "-C",
        target_dir,
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.quotePath=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.pager=cat",
        "-c",
        "diff.external=",
    };
}

/// Validates a relative `vcs/diff` path parameter. Returns null when valid, else an error text.
pub fn validate_diff_path(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path.len > std.fs.max_path_bytes or std.fs.path.isAbsolute(path) or
        std.mem.findAny(u8, path, "\\:\x00") != null)
    {
        return "expected a relative Git path";
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return "path leaves the working folder";
    }
    return null;
}

/// Validates the `against` commit/ref parameter. Returns null when valid, else an error text.
pub fn validate_diff_against(base: []const u8) ?[]const u8 {
    if (base.len == 0 or base.len > 255 or base[0] == '-' or
        std.mem.find(u8, base, "..") != null)
    {
        return "expected a commit or ref name";
    }
    for (base) |c| {
        const allowed = std.ascii.isAlphanumeric(c) or
            std.mem.findScalar(u8, "_./-", c) != null;
        if (!allowed) return "expected a commit or ref name";
    }
    return null;
}

/// Resolves a subagent's worktree folder from `project_db`'s `run` table.
pub fn resolve_subagent_worktree(
    project_db: store.Db,
    arena: std.mem.Allocator,
    root: []const u8,
    work: []const u8,
    subagent: []const u8,
) (std.mem.Allocator.Error || paths.Error)!SubagentLookup {
    if (subagent.len == 0) return .invalid_subagent;
    const run = lookup_subagent_run(project_db, arena, subagent) orelse return .not_found;
    const base = if (run.wt_base.len > 0) run.wt_base else null;
    if (run.wt_path.len == 0 or std.mem.eql(u8, run.wt_path, root)) {
        return .{ .ok = .{ .folder = work, .worktree = null, .base = base } };
    }
    const local = try paths.project_file(arena, .native, root, .state);
    const parent = try paths.join(arena, .native, &.{ local, "worktrees" });
    const folder = try std.fs.path.resolveAlloc(arena, &.{run.wt_path});
    if (!path_within(folder, parent)) return .outside;
    return .{ .ok = .{ .folder = folder, .worktree = folder, .base = base } };
}

fn path_within(candidate: []const u8, folder: []const u8) bool {
    if (candidate.len <= folder.len) return false;
    if (!std.mem.startsWith(u8, candidate, folder)) return false;
    return candidate[folder.len] == std.fs.path.sep;
}

fn lookup_subagent_run(
    db: store.Db,
    arena: std.mem.Allocator,
    run_id: []const u8,
) ?run_module.Run {
    var statement = db.prepare("SELECT data FROM run WHERE id = ?1 LIMIT 1") catch return null;
    defer statement.finalize();
    statement.bind_text(1, run_id) catch return null;
    if (!(statement.step() catch return null)) return null;
    const raw = statement.column_text(0);
    if (raw.len == 0) return null;
    return run_module.Run.decode(arena, raw) catch return null;
}

/// Computes read-only `vcs/status` (current Git branch or short HEAD) for `target_dir`.
pub fn compute_vcs_status(
    arena: std.mem.Allocator,
    io: std.Io,
    target_dir: []const u8,
) protocol.VcsStatusResult {
    const safe_args = safe_git_args(target_dir);

    var sym_args: [GIT_SAFE_ARGS + 4][]const u8 = undefined;
    @memcpy(sym_args[0..GIT_SAFE_ARGS], &safe_args);
    sym_args[GIT_SAFE_ARGS..].* = .{ "symbolic-ref", "--short", "-q", "HEAD" };

    var branch: []const u8 = "";
    if (run_diff_git(arena, io, &sym_args)) |sym| {
        if (sym.term == .exited and sym.term.exited == 0) {
            branch = std.mem.trim(u8, sym.stdout, " \t\r\n");
        }
    } else |_| {}

    if (branch.len == 0) {
        var rev_args: [GIT_SAFE_ARGS + 3][]const u8 = undefined;
        @memcpy(rev_args[0..GIT_SAFE_ARGS], &safe_args);
        rev_args[GIT_SAFE_ARGS..].* = .{ "rev-parse", "--short", "HEAD" };
        if (run_diff_git(arena, io, &rev_args)) |rev| {
            if (rev.term == .exited and rev.term.exited == 0) {
                branch = std.mem.trim(u8, rev.stdout, " \t\r\n");
            }
        } else |_| {}
    }

    return .{
        .kind = .git,
        .branch = branch,
    };
}

/// Computes `vcs/diff` with `stats_only = true` (numstat + untracked line counts, no patches).
pub fn compute_stats_vcs_diff(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    job: DiffJob,
) DiffOutcome {
    const safe_args = safe_git_args(job.target_dir);
    var ls_args: [GIT_SAFE_ARGS + 6][]const u8 = undefined;
    @memcpy(ls_args[0..GIT_SAFE_ARGS], &safe_args);
    ls_args[GIT_SAFE_ARGS..].* = .{
        "ls-files", "--others", "--exclude-standard", "-z", "--", job.path,
    };

    var numstat_args: [GIT_SAFE_ARGS + 9][]const u8 = undefined;
    @memcpy(numstat_args[0..GIT_SAFE_ARGS], &safe_args);
    numstat_args[GIT_SAFE_ARGS..][0..6].* = .{
        if (job.against == null) "diff-files" else "diff-index",
        "--numstat",
        "-z",
        "--relative",
        "-M",
        "--ignore-submodules=all",
    };
    var numstat_len: usize = GIT_SAFE_ARGS + 6;
    if (job.against) |base| {
        numstat_args[numstat_len] = base;
        numstat_len += 1;
    }
    numstat_args[numstat_len..][0..2].* = .{ "--", job.path };
    numstat_len += 2;

    var list_memory: std.heap.ArenaAllocator = .init(gpa);
    defer list_memory.deinit();
    var listing = io.async(run_diff_git, .{ list_memory.allocator(), io, &ls_args });
    const tracked = run_diff_bounded(arena, io, numstat_args[0..numstat_len], DIFF_BYTES_MAX);
    const use_list = if (tracked) |tracked_out| tracked_out.term.eql(.success) else |_| false;
    const list_result = if (use_list) listing.await(io) else listing.cancel(io);
    const out = tracked catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        error.Timeout => return .timed_out,
        else => return .failed,
    };
    if (!out.term.eql(.success)) {
        const no_git = diff_has_no_git(io, arena, job.target_dir) catch return .out_of_memory;
        if (no_git) return .no_git;
        return .not_found;
    }
    var tracked_stats: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    diff_meta.parse_numstat_z(
        arena,
        out.stdout,
        &.{},
        &tracked_stats,
        DIFF_OMITTED_MAX,
    ) catch return .out_of_memory;
    var stat_files: std.ArrayList(protocol.VcsDiffFile) = .empty;
    stat_files.ensureTotalCapacity(arena, tracked_stats.items.len) catch return .out_of_memory;
    for (tracked_stats.items) |entry| {
        stat_files.appendAssumeCapacity(.{
            .path = entry.path,
            .old_path = entry.old_path,
            .status = if (entry.old_path != null) .renamed else .modified,
            .is_test = entry.is_test,
            .added = entry.added,
            .deleted = entry.removed,
        });
    }
    var truncated = out.truncated;
    const listed = list_result catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => null,
    };
    if (listed) |names| if (names.term.eql(.success)) {
        const appended = append_untracked_stats(
            io,
            arena,
            job.target_dir,
            names.stdout,
            &stat_files,
            DIFF_OMITTED_MAX,
        ) catch return .out_of_memory;
        if (appended) truncated = true;
    };
    return .{ .ok = .{
        .diff = "",
        .files = stat_files.items,
        .truncated = truncated,
        .worktree = job.worktree_out,
        .base = job.base_out,
        .shared = job.shared,
    } };
}

/// Computes full `vcs/diff` (tracked unified patch + untracked file patches + highlights).
pub fn compute_full_vcs_diff(
    gpa: std.mem.Allocator,
    io: std.Io,
    highlighter_opt: ?*highlight.Highlighter,
    cancel: ?*const std.atomic.Value(bool),
    arena: std.mem.Allocator,
    job: DiffJob,
) DiffOutcome {
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const safe_args = safe_git_args(job.target_dir);
    var fixed: [GIT_SAFE_ARGS + 12][]const u8 = undefined;
    @memcpy(fixed[0..GIT_SAFE_ARGS], &safe_args);
    fixed[GIT_SAFE_ARGS..].* = .{
        if (job.against == null) "diff-files" else "diff-index",
        "--patch",
        "--relative",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "-M",
        "--ignore-submodules=all",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--output-indicator-new=+",
        "--output-indicator-old=-",
    };
    var ls_args: [GIT_SAFE_ARGS + 6][]const u8 = undefined;
    @memcpy(ls_args[0..GIT_SAFE_ARGS], &safe_args);
    ls_args[GIT_SAFE_ARGS..].* = .{
        "ls-files", "--others", "--exclude-standard", "-z", "--", job.path,
    };
    var args: [fixed.len + 4][]const u8 = undefined;
    @memcpy(args[0..fixed.len], &fixed);
    args[fixed.len] = "--output-indicator-context= ";
    var len: usize = fixed.len + 1;
    if (job.against) |base| {
        args[len] = base;
        len += 1;
    }
    args[len..][0..2].* = .{ "--", job.path };
    len += 2;
    var list_memory: std.heap.ArenaAllocator = .init(gpa);
    defer list_memory.deinit();
    var listing = io.async(run_diff_git, .{ list_memory.allocator(), io, &ls_args });
    const tracked = run_diff_patch(arena, io, args[0..len], DIFF_BYTES_MAX);
    const use_list = if (tracked) |patch| patch.term.eql(.success) else |_| false;
    const list_result = if (use_list) listing.await(io) else listing.cancel(io);
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const out = tracked catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        error.Timeout => return .timed_out,
        else => return .failed,
    };
    if (!out.term.eql(.success)) {
        const no_git = diff_has_no_git(io, arena, job.target_dir) catch return .out_of_memory;
        if (no_git) return .no_git;
        return .not_found;
    }
    var text: std.ArrayList(u8) = .fromOwnedSlice(out.stdout);
    var untracked_omitted: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    var truncated = out.truncated;
    const listed = list_result catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => null,
    };
    if (listed) |names| if (names.term.eql(.success)) {
        const appended = untracked.append_patches(
            io,
            arena,
            job.target_dir,
            names.stdout,
            &text,
            DIFF_BYTES_MAX,
            &untracked_omitted,
            DIFF_OMITTED_MAX,
        ) catch return .out_of_memory;
        if (appended) truncated = true;
    };
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const diff_text = display_patch(arena, text.items) catch return .out_of_memory;
    const parsed_files = diff_meta.parse_diff_files(arena, text.items) catch return .out_of_memory;
    var omitted: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    if (out.truncated) {
        var numstat_args: [GIT_SAFE_ARGS + 9][]const u8 = undefined;
        @memcpy(numstat_args[0..GIT_SAFE_ARGS], &safe_args);
        numstat_args[GIT_SAFE_ARGS..][0..6].* = .{
            if (job.against == null) "diff-files" else "diff-index",
            "--numstat",
            "-z",
            "--relative",
            "-M",
            "--ignore-submodules=all",
        };
        var numstat_len: usize = GIT_SAFE_ARGS + 6;
        if (job.against) |base| {
            numstat_args[numstat_len] = base;
            numstat_len += 1;
        }
        numstat_args[numstat_len..][0..2].* = .{ "--", job.path };
        numstat_len += 2;
        const numstat = run_diff_bounded(
            arena,
            io,
            numstat_args[0..numstat_len],
            DIFF_BYTES_MAX,
        ) catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.Timeout => return .timed_out,
            else => return .failed,
        };
        if (!numstat.term.eql(.success)) return .failed;
        diff_meta.parse_numstat_z(
            arena,
            numstat.stdout,
            parsed_files,
            &omitted,
            DIFF_OMITTED_MAX,
        ) catch return .out_of_memory;
    }
    for (untracked_omitted.items) |entry| {
        if (omitted.items.len >= DIFF_OMITTED_MAX) break;
        omitted.append(arena, entry) catch return .out_of_memory;
    }
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const diff_files = if (highlighter_opt) |highlighter|
        highlight.attach_diff_highlights(highlighter, arena, diff_text, parsed_files) catch
            return .out_of_memory
    else
        parsed_files;
    return .{ .ok = .{
        .diff = diff_text,
        .files = diff_files,
        .omitted = omitted.items,
        .truncated = truncated,
        .worktree = job.worktree_out,
        .base = job.base_out,
        .shared = job.shared,
    } };
}

/// Counts lines of readable untracked text files for `vcs/diff` with `stats_only = true`,
/// matching `untracked.append_patches` limits and filters without building unified patches.
pub fn append_untracked_stats(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    names: []const u8,
    out_files: *std.ArrayList(protocol.VcsDiffFile),
    files_max: usize,
) std.mem.Allocator.Error!bool {
    const binary_probe: usize = 8 * 1024;
    var inspected: u32 = 0;
    var truncated = false;
    var parts = std.mem.splitScalar(u8, names, 0);
    var scratch: []u8 = &.{};
    const cwd = std.Io.Dir.cwd();
    while (parts.next()) |name| {
        if (name.len == 0) continue;
        var quoted = false;
        for (name) |c| {
            if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') {
                quoted = true;
                break;
            }
        }
        if (quoted) continue;
        if (inspected == untracked.FILES_MAX) return truncated;
        inspected += 1;
        const full = try std.fs.path.join(arena, &.{ dir, name });
        const kind = cwd.statFile(io, full, .{ .follow_symlinks = false }) catch continue;
        if (kind.kind != .file or kind.size > untracked.FILE_BYTES_MAX) continue;
        const file = cwd.openFile(io, full, .{ .follow_symlinks = false }) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        if (stat.kind != .file or stat.size > untracked.FILE_BYTES_MAX) continue;
        const size: usize = @intCast(stat.size);
        if (size > scratch.len) {
            scratch = try arena.alloc(u8, size);
        }
        const data = scratch[0..size];
        const read = file.readPositionalAll(io, data, 0) catch continue;
        if (read != size) continue;
        const probe = data[0..@min(data.len, binary_probe)];
        if (std.mem.findScalar(u8, probe, 0) != null) continue;
        if (out_files.items.len >= files_max) {
            truncated = true;
            break;
        }
        const added: i64 = if (data.len == 0) 0 else blk: {
            const body = if (data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
            break :blk @intCast(std.mem.countScalar(u8, body, '\n') + 1);
        };
        const path = try arena.dupe(u8, name);
        if (!std.unicode.utf8ValidateSlice(path)) {
            for (path) |*byte| {
                if (byte.* >= 0x80) byte.* = '?';
            }
        }
        try out_files.append(arena, .{
            .path = path,
            .status = .added,
            .is_test = diff_meta.is_test_file(path),
            .added = added,
            .deleted = 0,
        });
    }
    return truncated;
}

/// Keep valid sections byte-for-byte. For an unreadable section send its headers and
/// a binary marker. Metadata still borrows the paths from the original (bounded) patch.
pub fn display_patch(arena: std.mem.Allocator, patch: []u8) std.mem.Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(patch)) return patch;
    var display: std.ArrayList(u8) = .empty;
    var offset: usize = 0;
    while (offset < patch.len) {
        const end = if (std.mem.findPos(u8, patch, offset, "\ndiff --git ")) |next|
            next + 1
        else
            patch.len;
        const section = patch[offset..end];
        offset = end;
        if (std.unicode.utf8ValidateSlice(section)) {
            try display.appendSlice(arena, section);
            continue;
        }
        const headers = if (std.mem.find(u8, section, "\n@@ ")) |hunk|
            section[0 .. hunk + 1]
        else
            section;
        if (!std.unicode.utf8ValidateSlice(headers)) {
            var lines = std.mem.splitScalar(u8, headers, '\n');
            while (lines.next()) |line| {
                if (!std.unicode.utf8ValidateSlice(line)) {
                    for (@constCast(line)) |*byte| {
                        if (byte.* >= 0x80) byte.* = '?';
                    }
                }
            }
        }
        try display.appendSlice(arena, headers);
        try display.appendSlice(arena, "Binary files differ\n");
    }
    return display.items;
}

pub const DiffRunResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    truncated: bool,
};

pub fn run_diff_git(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
) std.process.RunError!std.process.RunResult {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(DIFF_TIMEOUT_MS),
        .clock = .awake,
    } };
    return std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(DIFF_BYTES_MAX),
        .stderr_limit = .limited(4096),
        .timeout = timeout.toDeadline(io),
    });
}

/// Runs a read-only Git command, reading stdout up to `bytes_max`. Past the cap, stops Git
/// and returns the bounded prefix with `truncated = true`.
pub fn run_diff_bounded(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    bytes_max: usize,
) std.process.RunError!DiffRunResult {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(DIFF_TIMEOUT_MS),
        .clock = .awake,
    } };
    const deadline = timeout.toDeadline(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, multi_reader_buffer.toStreams(), &.{
        child.stdout.?,
        child.stderr.?,
    });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    var truncated = false;
    while (multi_reader.fill(64, deadline)) |_| {
        if (stdout_reader.buffered().len > bytes_max) {
            truncated = true;
            break;
        }
        if (stderr_reader.buffered().len > 4096) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    if (truncated) {
        const kept = try arena.dupe(u8, stdout_reader.buffered()[0..bytes_max]);
        return .{
            .term = .{ .exited = 0 },
            .stdout = kept,
            .truncated = true,
        };
    }
    try multi_reader.checkAnyError();
    const term = try child.wait(io);
    return .{
        .term = term,
        .stdout = try multi_reader.toOwnedSlice(0),
        .truncated = false,
    };
}

/// Runs a unified-diff Git command and keeps only complete whole-file sections inside `bytes_max`.
pub fn run_diff_patch(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    bytes_max: usize,
) std.process.RunError!DiffRunResult {
    var result = try run_diff_bounded(arena, io, argv, bytes_max);
    if (result.truncated) {
        result.stdout = result.stdout[0..trim_whole_files(result.stdout).len];
    }
    return result;
}

/// Drops the trailing incomplete file section from a truncated unified patch.
fn trim_whole_files(patch: []const u8) []const u8 {
    const at = std.mem.findLast(u8, patch, "\ndiff --git ") orelse return patch[0..0];
    return patch[0 .. at + 1];
}

pub fn diff_has_no_git(io: std.Io, arena: std.mem.Allocator, work: []const u8) paths.Error!bool {
    const cwd = std.Io.Dir.cwd();
    cwd.access(io, work, .{}) catch return false;
    const probe: paths.FileSystemProbe = .{ .io = io };
    const root = try paths.project_root(arena, .native, work, probe.probe());
    const marker = try paths.join(arena, .native, &.{ root, ".git" });
    cwd.access(io, marker, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return false,
    };
    return false;
}
