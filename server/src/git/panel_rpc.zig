//! The Git panel of a client: one bounded read of the repository (`read`) and the operations its
//! buttons ask for (`act`). The user starts each operation, so a hook of the repository runs as it
//! does in a terminal; the read disables hooks and external programs.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");
const vcs_rpc = @import("vcs_rpc.zig");

const assert = std.debug.assert;

const READ_TIMEOUT_MS = 10_000;
/// A commit runs hooks, and a push or a fetch waits for the network.
const ACTION_TIMEOUT_MS = 120_000;
const OUTPUT_BYTES_MAX = 4 * 1024 * 1024;
const ERROR_BYTES_MAX = 64 * 1024;
const MESSAGE_BYTES_MAX = 400;
const FILES_MAX = 5000;
const BRANCHES_MAX = 200;
const COMMITS_MAX = 100;
const STASHES_MAX = 100;
const NAME_BYTES_MAX = 200;
const ARGS_MAX = 32;
const FIELD = '\x1f';

pub const Error = error{OutOfMemory};

const Output = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

const Repo = struct { root: []const u8, git_dir: []const u8 };

const Mode = enum { read, action };

fn git(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    mode: Mode,
    extra: []const []const u8,
) Error!Output {
    var argv: [ARGS_MAX][]const u8 = undefined;
    const safe = vcs_rpc.safe_git_args(dir);
    const for_action = [_][]const u8{
        "git",            "-C",                   dir,
        "-c",             "core.quotePath=false", "-c",
        "core.pager=cat",
        // No terminal is there to answer: a missing credential must fail, not wait.
        "-c",                   "core.askPass=true",
        "-c",             "core.editor=true",
    };
    const prefix: []const []const u8 = switch (mode) {
        .read => &safe,
        .action => &for_action,
    };
    assert(prefix.len + extra.len <= argv.len);
    @memcpy(argv[0..prefix.len], prefix);
    @memcpy(argv[prefix.len..][0..extra.len], extra);
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(if (mode == .read) READ_TIMEOUT_MS else ACTION_TIMEOUT_MS),
        .clock = .awake,
    } };
    const out = std.process.run(arena, io, .{
        .argv = argv[0 .. prefix.len + extra.len],
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(ERROR_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return failed("git did not finish in time"),
        error.FileNotFound => return failed("git was not found"),
        error.StreamTooLong => return failed("git gave more output than the panel reads"),
        else => return failed("git could not run"),
    };
    return .{ .ok = out.term.eql(.success), .stdout = out.stdout, .stderr = out.stderr };
}

/// Before a command that takes a path: `*` or `:` in a name is a plain letter. Not for every
/// command, because `git stash` gives magic pathspecs to itself.
const LITERAL = "--literal-pathspecs";

fn failed(message: []const u8) Output {
    return .{ .ok = false, .stdout = "", .stderr = message };
}

fn find_repo(arena: std.mem.Allocator, io: std.Io, work: []const u8) Error!?Repo {
    const out = try git(arena, io, work, .read, &.{
        "rev-parse", "--show-toplevel", "--absolute-git-dir",
    });
    if (!out.ok) return null;
    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    const root = std.mem.trimEnd(u8, lines.first(), "\r");
    const git_dir = std.mem.trimEnd(u8, lines.next() orelse return null, "\r");
    if (root.len == 0 or git_dir.len == 0) return null;
    return .{ .root = root, .git_dir = git_dir };
}

fn paused_operation(io: std.Io, arena: std.mem.Allocator, repo: Repo) Error!protocol.XGitPaused {
    const markers = [_]struct { name: []const u8, op: protocol.XGitPaused }{
        .{ .name = "rebase-merge", .op = .rebase },
        .{ .name = "rebase-apply", .op = .rebase },
        .{ .name = "MERGE_HEAD", .op = .merge },
        .{ .name = "CHERRY_PICK_HEAD", .op = .cherry_pick },
        .{ .name = "REVERT_HEAD", .op = .revert },
    };
    for (markers) |marker| {
        const path = try std.fs.path.join(arena, &.{ repo.git_dir, marker.name });
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        return marker.op;
    }
    return .none;
}

/// The state of the repository that holds `work`; `repo` is false when there is none.
pub fn read(
    arena: std.mem.Allocator,
    io: std.Io,
    work: []const u8,
) Error!protocol.XGitPanelResult {
    const repo = try find_repo(arena, io, work) orelse return .{};
    var result: protocol.XGitPanelResult = .{ .repo = true };
    const status = try git(arena, io, repo.root, .read, &.{
        "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal",
    });
    if (!status.ok) {
        result.failure = try message_of(arena, status);
        return result;
    }
    const files = try parse_status(arena, status.stdout, &result);
    result.files = files;
    result.paused = try paused_operation(io, arena, repo);

    const stats = try git(arena, io, repo.root, .read, &.{
        "diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "HEAD",
    });
    if (stats.ok) try add_stats(arena, stats.stdout, files);

    const branches = try git(arena, io, repo.root, .read, &.{
        "for-each-ref",
        "--sort=-committerdate",
        std.fmt.comptimePrint("--count={d}", .{BRANCHES_MAX}),
        "--format=%(refname)%1f%(HEAD)%1f%(upstream:track,nobracket)",
        "refs/heads",
        "refs/remotes",
    });
    if (branches.ok) result.branches = try parse_branches(arena, branches.stdout);

    const commits = try git(arena, io, repo.root, .read, &.{
        "log",
        "-z",
        std.fmt.comptimePrint("--max-count={d}", .{COMMITS_MAX + 1}),
        "--format=%H%x1f%h%x1f%s%x1f%an%x1f%ar",
    });
    if (commits.ok) {
        const all = try parse_commits(arena, commits.stdout);
        result.more_commits = all.len > COMMITS_MAX;
        result.commits = all[0..@min(all.len, COMMITS_MAX)];
    }

    const stashes = try git(arena, io, repo.root, .read, &.{
        "stash",
        "list",
        "-z",
        std.fmt.comptimePrint("--max-count={d}", .{STASHES_MAX}),
        "--format=%gd%x1f%gs%x1f%cr",
    });
    if (stashes.ok) result.stashes = try parse_stashes(arena, stashes.stdout);
    return result;
}

fn status_of(letter: u8) protocol.VcsFileStatus {
    return switch (letter) {
        'A' => .added,
        'D' => .deleted,
        'R', 'C' => .renamed,
        else => .modified,
    };
}

/// The rest of `record` after `count` fields that a space ends.
fn after_fields(record: []const u8, count: u32) ?[]const u8 {
    var rest = record;
    for (0..count) |_| {
        const at = std.mem.findScalar(u8, rest, ' ') orelse return null;
        rest = rest[at + 1 ..];
    }
    return rest;
}

/// `git status --porcelain=v2 --branch -z`: records that a NUL ends; a rename has a second one
/// with the old path. Gives the files; the branch goes in `result`.
fn parse_status(
    arena: std.mem.Allocator,
    text: []const u8,
    result: *protocol.XGitPanelResult,
) Error![]protocol.XGitFile {
    var files: std.ArrayList(protocol.XGitFile) = .empty;
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        if (record.len < 3) continue;
        if (record[0] == '#') {
            parse_branch_header(record, result);
            continue;
        }
        if (files.items.len == FILES_MAX) {
            result.more_files = true;
            break;
        }
        if (record[0] == '?') {
            try files.append(arena, .{ .path = record[2..], .status = .added, .working = true });
            continue;
        }
        if (record.len < 4) continue;
        const index_letter = record[2];
        const work_letter = record[3];
        const fields: u32 = switch (record[0]) {
            '1' => 8,
            '2' => 9,
            'u' => 10,
            else => continue,
        };
        const path = after_fields(record, fields) orelse continue;
        const conflicted = record[0] == 'u';
        const staged = !conflicted and index_letter != '.';
        try files.append(arena, .{
            .path = path,
            .from = if (record[0] == '2') records.next() orelse "" else "",
            .status = if (conflicted)
                .modified
            else
                status_of(if (staged) index_letter else work_letter),
            .staged = staged,
            .working = conflicted or work_letter != '.',
            .conflicted = conflicted,
        });
    }
    return files.items;
}

fn parse_branch_header(record: []const u8, result: *protocol.XGitPanelResult) void {
    if (std.mem.cutPrefix(u8, record, "# branch.head ")) |name| {
        result.detached = std.mem.eql(u8, name, "(detached)");
        if (!result.detached) result.branch = name;
    } else if (std.mem.cutPrefix(u8, record, "# branch.oid ")) |hash| {
        // Before `branch.head`: a detached head keeps the short hash as its name.
        result.branch = hash[0..@min(hash.len, 8)];
    } else if (std.mem.cutPrefix(u8, record, "# branch.upstream ")) |_| {
        result.upstream = true;
    } else if (std.mem.cutPrefix(u8, record, "# branch.ab ")) |counts| {
        const ahead, const behind = std.mem.cutScalar(u8, counts, ' ') orelse return;
        result.ahead = number_of(ahead);
        result.behind = number_of(behind);
    }
}

/// The digits of `text` after a sign or a word (`+3`, `behind 2`); 0 when there are none.
fn number_of(text: []const u8) u32 {
    const start = std.mem.findAny(u8, text, "0123456789") orelse return 0;
    return std.fmt.parseInt(u32, text[start..], 10) catch 0;
}

/// `git diff --numstat -z`: `added TAB removed TAB path`; a rename has an empty path, then the
/// old and the new path in two records.
fn add_stats(
    arena: std.mem.Allocator,
    text: []const u8,
    files: []protocol.XGitFile,
) Error!void {
    var by_path: std.StringHashMapUnmanaged(u32) = .empty;
    try by_path.ensureTotalCapacity(arena, @intCast(files.len));
    for (files, 0..) |file, index| by_path.putAssumeCapacity(file.path, @intCast(index));
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        const added, const rest = std.mem.cutScalar(u8, record, '\t') orelse continue;
        const removed, var path = std.mem.cutScalar(u8, rest, '\t') orelse continue;
        if (path.len == 0) {
            _ = records.next() orelse break;
            path = records.next() orelse break;
        }
        const index = by_path.get(path) orelse continue;
        files[index].added = number_of(added);
        files[index].removed = number_of(removed);
    }
}

fn parse_branches(
    arena: std.mem.Allocator,
    text: []const u8,
) Error![]const protocol.XGitBranch {
    var list: std.ArrayList(protocol.XGitBranch) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, FIELD);
        const ref = fields.first();
        const head = fields.next() orelse continue;
        const track = fields.next() orelse continue;
        const remote_name = std.mem.cutPrefix(u8, ref, "refs/remotes/");
        const name = remote_name orelse std.mem.cutPrefix(u8, ref, "refs/heads/") orelse continue;
        if (remote_name != null and std.mem.endsWith(u8, name, "/HEAD")) continue;
        var branch: protocol.XGitBranch = .{
            .name = name,
            .remote = remote_name != null,
            .current = std.mem.eql(u8, head, "*"),
        };
        var parts = std.mem.splitSequence(u8, track, ", ");
        while (parts.next()) |part| {
            if (std.mem.startsWith(u8, part, "ahead ")) branch.ahead = number_of(part);
            if (std.mem.startsWith(u8, part, "behind ")) branch.behind = number_of(part);
        }
        try list.append(arena, branch);
    }
    return list.items;
}

fn parse_commits(
    arena: std.mem.Allocator,
    text: []const u8,
) Error![]const protocol.XGitCommit {
    var list: std.ArrayList(protocol.XGitCommit) = .empty;
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        var fields = std.mem.splitScalar(u8, record, FIELD);
        const hash = fields.first();
        if (hash.len == 0) continue;
        try list.append(arena, .{
            .hash = hash,
            .short = fields.next() orelse continue,
            .subject = fields.next() orelse continue,
            .author = fields.next() orelse continue,
            .age = fields.next() orelse continue,
        });
    }
    return list.items;
}

fn parse_stashes(
    arena: std.mem.Allocator,
    text: []const u8,
) Error![]const protocol.XGitStash {
    var list: std.ArrayList(protocol.XGitStash) = .empty;
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        var fields = std.mem.splitScalar(u8, record, FIELD);
        const ref = fields.first();
        if (ref.len == 0) continue;
        try list.append(arena, .{
            .ref = ref,
            .message = fields.next() orelse continue,
            .age = fields.next() orelse continue,
        });
    }
    return list.items;
}

/// What git said, cut to one notice.
fn message_of(arena: std.mem.Allocator, out: Output) Error![]const u8 {
    const errors = std.mem.trim(u8, out.stderr, " \t\r\n");
    const text = if (errors.len > 0) errors else std.mem.trim(u8, out.stdout, " \t\r\n");
    var end = @min(text.len, MESSAGE_BYTES_MAX);
    // Do not cut inside a UTF-8 sequence.
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    const cut = text[0..end];
    return if (std.unicode.utf8ValidateSlice(cut)) cut else arena.dupe(u8, "git failed");
}

/// Why `params` cannot run, or null.
pub fn refusal_of(params: *const protocol.XGitActionParams) ?[]const u8 {
    return switch (params.op) {
        .stage, .unstage, .discard => vcs_rpc.validate_diff_path(params.target),
        .switch_branch,
        .create_branch,
        .delete_branch,
        .merge,
        .rebase,
        => if (valid_name(params.target)) null else "invalid branch name",
        .rename_branch => if (valid_name(params.target) and valid_name(params.text))
            null
        else
            "invalid branch name",
        .cherry_pick,
        .revert,
        .reset_soft,
        .reset_mixed,
        .reset_hard,
        => if (valid_hash(params.target)) null else "invalid commit",
        .stash_apply, .stash_pop, .stash_drop => if (valid_stash(params.target))
            null
        else
            "invalid stash",
        .commit, .amend => if (std.mem.trim(u8, params.text, " \t\r\n").len == 0)
            "a commit needs a message"
        else
            null,
        .stage_all,
        .unstage_all,
        .discard_all,
        .undo_commit,
        .fetch,
        .pull,
        .push,
        .stash,
        .resume_paused,
        .abort_paused,
        => null,
    };
}

fn valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_BYTES_MAX or name[0] == '-') return false;
    if (std.mem.find(u8, name, "..") != null or std.mem.find(u8, name, "@{") != null) return false;
    for (name) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
        if (std.mem.findScalar(u8, "~^:?*[\\", byte) != null) return false;
    }
    return true;
}

fn valid_hash(hash: []const u8) bool {
    if (hash.len < 4 or hash.len > 64) return false;
    for (hash) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn valid_stash(ref: []const u8) bool {
    const open = std.mem.cutPrefix(u8, ref, "stash@{") orelse return false;
    const digits = std.mem.cutSuffix(u8, open, "}") orelse return false;
    if (digits.len == 0 or digits.len > 6) return false;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// Runs one operation of the panel in the repository that holds `work`.
pub fn act(
    arena: std.mem.Allocator,
    io: std.Io,
    work: []const u8,
    params: *const protocol.XGitActionParams,
) Error!protocol.XGitActionResult {
    assert(refusal_of(params) == null);
    const repo = try find_repo(arena, io, work) orelse
        return .{ .ok = false, .message = "This folder is not in a Git repository" };
    const target = params.target;
    const out = switch (params.op) {
        .stage => try run(arena, io, repo, &.{ LITERAL, "add", "--all", "--", target }),
        .stage_all => try run(arena, io, repo, &.{ "add", "--all" }),
        .unstage => try unstage(arena, io, repo, target),
        .unstage_all => try unstage(arena, io, repo, "."),
        .discard => try discard(arena, io, repo, target),
        .discard_all => discard: {
            const restored = try run(arena, io, repo, &.{ "restore", "--worktree", "--", "." });
            if (!restored.ok) break :discard restored;
            break :discard try run(arena, io, repo, &.{ "clean", "-f", "-d" });
        },
        .commit => try run(arena, io, repo, &.{ "commit", "-m", params.text }),
        .amend => try run(arena, io, repo, &.{ "commit", "--amend", "-m", params.text }),
        .undo_commit => try run(arena, io, repo, &.{ "reset", "--soft", "HEAD~1" }),
        .fetch => try run(arena, io, repo, &.{"fetch"}),
        .pull => try run(arena, io, repo, &.{ "pull", "--no-edit" }),
        .push => push: {
            const upstream = try run(arena, io, repo, &.{
                "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}",
            });
            if (upstream.ok) break :push try run(arena, io, repo, &.{"push"});
            break :push try run(arena, io, repo, &.{ "push", "--set-upstream", "origin", "HEAD" });
        },
        .switch_branch => switched: {
            // A remote branch opens its local branch, which git creates with tracking.
            const local = if (params.remote)
                target[(std.mem.findScalar(u8, target, '/') orelse 0) + 1 ..]
            else
                target;
            break :switched try run(arena, io, repo, &.{ "switch", local });
        },
        .create_branch => try run(arena, io, repo, &.{ "switch", "--create", target }),
        .delete_branch => try run(arena, io, repo, &.{ "branch", "-d", target }),
        .rename_branch => try run(arena, io, repo, &.{ "branch", "-m", target, params.text }),
        .merge => try run(arena, io, repo, &.{ "merge", "--no-edit", target }),
        .rebase => try run(arena, io, repo, &.{ "rebase", target }),
        .cherry_pick => try run(arena, io, repo, &.{ "cherry-pick", target }),
        .revert => try run(arena, io, repo, &.{ "revert", "--no-edit", target }),
        .reset_soft => try run(arena, io, repo, &.{ "reset", "--soft", target }),
        .reset_mixed => try run(arena, io, repo, &.{ "reset", "--mixed", target }),
        .reset_hard => try run(arena, io, repo, &.{ "reset", "--hard", target }),
        .stash => try stash(arena, io, repo, params),
        .stash_apply => try run(arena, io, repo, &.{ "stash", "apply", target }),
        .stash_pop => try run(arena, io, repo, &.{ "stash", "pop", target }),
        .stash_drop => try run(arena, io, repo, &.{ "stash", "drop", target }),
        .resume_paused, .abort_paused => paused: {
            const command = switch (try paused_operation(io, arena, repo)) {
                .none => break :paused failed("No Git operation is paused"),
                .merge => "merge",
                .rebase => "rebase",
                .cherry_pick => "cherry-pick",
                .revert => "revert",
            };
            const flag = if (params.op == .abort_paused) "--abort" else "--continue";
            break :paused try run(arena, io, repo, &.{ command, flag });
        },
    };
    return .{ .ok = out.ok, .message = try message_of(arena, out) };
}

fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: Repo,
    args: []const []const u8,
) Error!Output {
    return git(arena, io, repo.root, .action, args);
}

/// `restore --staged` needs a commit; before the first one, the index entry goes away.
fn unstage(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: Repo,
    path: []const u8,
) Error!Output {
    const head = try run(arena, io, repo, &.{ "rev-parse", "--verify", "--quiet", "HEAD" });
    if (head.ok) return run(arena, io, repo, &.{ LITERAL, "restore", "--staged", "--", path });
    return run(arena, io, repo, &.{
        LITERAL, "rm", "--cached", "-r", "--quiet", "--", path,
    });
}

fn discard(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: Repo,
    path: []const u8,
) Error!Output {
    const tracked = try run(arena, io, repo, &.{
        LITERAL, "ls-files", "--error-unmatch", "--", path,
    });
    if (tracked.ok) return run(arena, io, repo, &.{
        LITERAL, "restore", "--worktree", "--", path,
    });
    return run(arena, io, repo, &.{ LITERAL, "clean", "-f", "-d", "--", path });
}

fn stash(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: Repo,
    params: *const protocol.XGitActionParams,
) Error!Output {
    var args: [8][]const u8 = undefined;
    var list: std.ArrayList([]const u8) = .initBuffer(&args);
    list.appendSliceAssumeCapacity(&.{ "stash", "push" });
    // Git refuses `--staged` with `--include-untracked`.
    if (params.staged_only) {
        list.appendAssumeCapacity("--staged");
    } else if (params.untracked) list.appendAssumeCapacity("--include-untracked");
    if (params.keep_index) list.appendAssumeCapacity("--keep-index");
    if (params.text.len > 0) list.appendSliceAssumeCapacity(&.{ "-m", params.text });
    return run(arena, io, repo, list.items);
}

test "git panel: status records give the branch, the staged, changed, renamed and new files" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var result: protocol.XGitPanelResult = .{ .repo = true };
    const files = try parse_status(arena, "# branch.oid 0123456789abcdef\x00" ++
        "# branch.head main\x00" ++
        "# branch.upstream origin/main\x00# branch.ab +4 -2\x00" ++
        "1 M. N... 100644 100644 100644 aa bb a b.txt\x00" ++
        "1 .D N... 100644 100644 000000 aa bb gone.txt\x00" ++
        "2 R. N... 100644 100644 100644 aa bb R100 new.txt\x00old.txt\x00" ++
        "u UU N... 100644 100644 100644 100644 aa bb cc both.txt\x00? fresh/\x00", &result);
    try add_stats(arena, "3\t1\ta b.txt\x00-\t-\tgone.txt\x00" ++
        "5\t0\t\x00old.txt\x00new.txt\x00", files);
    try std.testing.expectEqualStrings("main", result.branch);
    try std.testing.expect(result.upstream and !result.detached);
    try std.testing.expectEqual(4, result.ahead);
    try std.testing.expectEqual(2, result.behind);
    try std.testing.expectEqualDeep(@as([]const protocol.XGitFile, &.{
        .{ .path = "a b.txt", .staged = true, .added = 3, .removed = 1 },
        .{ .path = "gone.txt", .status = .deleted, .working = true },
        .{ .path = "new.txt", .from = "old.txt", .status = .renamed, .staged = true, .added = 5 },
        .{ .path = "both.txt", .working = true, .conflicted = true },
        .{ .path = "fresh/", .status = .added, .working = true },
    }), files);
}

test "git panel: a long status keeps the first files and says that there are more" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.Io.Writer.Allocating = .init(arena);
    for (0..5000) |index| try text.writer.print("? file_{d}\x00", .{index});
    var result: protocol.XGitPanelResult = .{ .repo = true };
    const all = try parse_status(arena, text.written(), &result);
    try std.testing.expectEqual(5000, all.len);
    try std.testing.expect(!result.more_files);
    try text.writer.writeAll("? one_more\x00");
    const cut = try parse_status(arena, text.written(), &result);
    try std.testing.expectEqual(5000, cut.len);
    try std.testing.expect(result.more_files);
}

test "git panel: an operand cannot be an option or leave the repository" {
    const cases = [_]protocol.XGitActionParams{
        .{ .session = "s", .op = .stage, .target = "../x" },
        .{ .session = "s", .op = .switch_branch, .target = "--orphan" },
        .{ .session = "s", .op = .rename_branch, .target = "a", .text = "-f" },
        .{ .session = "s", .op = .reset_hard, .target = "HEAD~3" },
        .{ .session = "s", .op = .stash_drop, .target = "--all" },
        .{ .session = "s", .op = .commit, .text = " \n" },
    };
    for (cases) |case| try std.testing.expect(refusal_of(&case) != null);
    try std.testing.expectEqual(null, refusal_of(&.{ .session = "s", .op = .fetch }));
}

test "git panel: stage, commit, stash and discard change a real repository" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "config", "user.name", "t" },
        &.{ "config", "user.email", "t@example.com" },
        &.{ "config", "commit.gpgsign", "false" },
    }) |args| try std.testing.expect((try git(arena, io, root, .action, args)).ok);
    try tmp.dir.createDirPath(io, "sub");
    const work = try std.fs.path.join(arena, &.{ root, "sub" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    // A stash of the new files removes an empty folder, and `work` must stay.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/keep.txt", .data = "keep\n" });

    const steps = [_]protocol.XGitActionParams{
        .{ .session = "s", .op = .stage, .target = "a.txt" },
        .{ .session = "s", .op = .unstage, .target = "a.txt" },
        .{ .session = "s", .op = .stage_all },
        .{ .session = "s", .op = .commit, .text = "First" },
    };
    for (steps) |step| try std.testing.expect((try act(arena, io, work, &step)).ok);
    const clean = try read(arena, io, work);
    try std.testing.expectEqual(0, clean.files.len);
    try std.testing.expectEqualStrings("First", clean.commits[0].subject);
    try std.testing.expectEqualStrings("main", clean.branches[0].name);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "new\n" });
    const changed = try read(arena, io, work);
    try std.testing.expectEqual(2, changed.files.len);
    try std.testing.expectEqual(1, changed.files[0].added);

    const put_away: protocol.XGitActionParams =
        .{ .session = "s", .op = .stash, .text = "later", .untracked = true };
    try std.testing.expect((try act(arena, io, work, &put_away)).ok);
    const stashed = try read(arena, io, work);
    try std.testing.expectEqual(0, stashed.files.len);
    try std.testing.expectEqualStrings("stash@{0}", stashed.stashes[0].ref);
    const back: protocol.XGitActionParams =
        .{ .session = "s", .op = .stash_pop, .target = "stash@{0}" };
    try std.testing.expect((try act(arena, io, work, &back)).ok);
    for ([_][]const u8{ "a.txt", "b.txt" }) |path| {
        const drop: protocol.XGitActionParams =
            .{ .session = "s", .op = .discard, .target = path };
        try std.testing.expect((try act(arena, io, work, &drop)).ok);
    }
    try std.testing.expectEqual(0, (try read(arena, io, work)).files.len);
    const missing: protocol.XGitActionParams =
        .{ .session = "s", .op = .switch_branch, .target = "missing" };
    const refused = try act(arena, io, work, &missing);
    try std.testing.expect(!refused.ok and refused.message.len > 0);
}
