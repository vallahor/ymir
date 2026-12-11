//! Render the sections collected by one public bash call. Every section before the patch
//! consists of line records; Git prefixes or quotes user content in those records.
const std = @import("std");
const List = std.ArrayList(u8);
const Allocator = std.mem.Allocator;

pub const BREAK = "\n__ymir_git_section__";
pub const NEXT = " && printf '\\n__ymir_git_section__\\n' && ";

const END = "\n__ymir_git_end__";
pub const FINISH = " && printf '\\n__ymir_git_end__'";
pub const PATCH_LINES_MAX = 2000;
pub const BYTES_MAX = 1 << 20;
const RECORDS_MAX = 10000;

/// An absent final record is not an empty check or an empty patch.
fn check_patch(patch: []const u8) error{ReportLimit}!void {
    const lines = std.mem.count(u8, std.mem.trim(u8, patch, "\n"), "\n");
    if (lines >= PATCH_LINES_MAX) return error.ReportLimit;
}

pub const FILES_MAX = 12;
pub const LOG_MAX = 50;
pub const FILE_LOG_FORMAT = "--format='%x09%h%x09%s' --name-only --no-color --no-show-signature";

pub const CommitLog = struct {
    pub const Commit = struct {
        hash: []const u8,
        subject: []const u8,
        files: [FILES_MAX][]const u8 = undefined,
        total_files: u32 = 0,
    };

    commits: []const Commit,
    more: bool,
    limit: u32,
};

/// Only a commit header starts with a literal tab: Git quotes paths with tabs,
/// and writes each subject on the same line as its hash.
pub fn parse_file_log(
    arena: Allocator,
    bytes: []const u8,
    limit: u32,
) (Allocator.Error || error{ InvalidReport, ReportLimit })!CommitLog {
    std.debug.assert(limit <= LOG_MAX);
    if (bytes.len > BYTES_MAX) return error.ReportLimit;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var commits: std.ArrayList(CommitLog.Commit) = .empty;
    var more = false;
    while (lines.next()) |line| {
        if (line[0] == '\t') {
            const hash, const subject = std.mem.cutScalar(u8, line[1..], '\t') orelse
                return error.InvalidReport;
            if (hash.len == 0) return error.InvalidReport;
            if (commits.items.len == limit) {
                more = true;
                break;
            }
            try commits.append(arena, .{ .hash = hash, .subject = subject });
        } else {
            if (commits.items.len == 0) return error.InvalidReport;
            const commit = &commits.items[commits.items.len - 1];
            if (commit.total_files < FILES_MAX) commit.files[commit.total_files] = line;
            commit.total_files += 1;
        }
    }
    return .{ .commits = commits.items, .more = more, .limit = limit };
}

/// Append the log after the preceding report line, without a trailing newline.
pub fn append_file_log(arena: Allocator, out: *List, log: CommitLog) Allocator.Error!void {
    if (log.commits.len == 0) return;
    if (log.more) try out.print(arena, "\nshown: {d} newest (log={d} shows more)", .{
        log.commits.len, @min(LOG_MAX, log.limit * 2),
    });
    var with_files = false;
    for (log.commits) |*commit| {
        if (commit.total_files > 0) with_files = true;
    }
    try out.print(arena, "\ncommits[{d}]{{hash,subject{s}}}:", .{
        log.commits.len, if (with_files) ",files" else "",
    });
    var cells: std.Io.Writer.Allocating = .init(arena);
    var files: List = .empty;
    const model_text = @import("../harness/model_text.zig");
    for (log.commits) |*commit| {
        cells.clearRetainingCapacity();
        model_text.cell(&cells.writer, commit.hash) catch return error.OutOfMemory;
        cells.writer.writeByte(',') catch return error.OutOfMemory;
        model_text.cell(&cells.writer, commit.subject) catch return error.OutOfMemory;
        if (with_files) {
            files.clearRetainingCapacity();
            for (commit.files[0..@min(FILES_MAX, commit.total_files)], 0..) |path, i| {
                if (i > 0) try files.appendSlice(arena, ", ");
                try files.appendSlice(arena, path);
            }
            if (commit.total_files > FILES_MAX) {
                try files.print(arena, " … {d} more", .{commit.total_files - FILES_MAX});
            }
            cells.writer.writeByte(',') catch return error.OutOfMemory;
            model_text.cell(&cells.writer, files.items) catch return error.OutOfMemory;
        }
        try out.print(arena, "\n  {s}", .{cells.written()});
    }
}

pub fn render(
    arena: Allocator,
    bytes: []const u8,
    base: ?[]const u8,
    hunks: bool,
    file_log: ?CommitLog,
) ![]const u8 {
    if (bytes.len > BYTES_MAX or std.mem.count(u8, bytes, "\n") > RECORDS_MAX) {
        return error.ReportLimit;
    }
    const complete = std.mem.trimEnd(u8, bytes, "\r\n");
    if (!std.mem.endsWith(u8, complete, END)) return error.IncompleteReport;
    const records = complete[0 .. complete.len - END.len];
    const section_count: usize = if (hunks) 5 else 4;
    if (std.mem.count(u8, records, BREAK) != section_count) return error.IncompleteReport;
    var sections = std.mem.splitSequence(u8, records, BREAK);
    var header = std.mem.tokenizeScalar(u8, sections.next().?, '\n');
    const branch = header.next() orelse return error.InvalidReport;
    const head = header.next() orelse return error.InvalidReport;
    var out: List = .empty;
    try out.print(arena, "{s} @ {s}", .{ branch, head });
    if (base) |name| {
        const fork = header.next() orelse return error.InvalidReport;
        const count_line = header.next() orelse return error.InvalidReport;
        var counts = std.mem.tokenizeAny(u8, count_line, " \t");
        const behind = counts.next() orelse return error.InvalidReport;
        const ahead = counts.next() orelse return error.InvalidReport;
        try out.print(arena, ", base {s} (fork {s}): {s} ahead, {s} behind", .{
            name, fork[0..@min(7, fork.len)], ahead, behind,
        });
    }
    if (header.next() != null) return error.InvalidReport;
    const status_section = sections.next() orelse return error.InvalidReport;
    var status = std.mem.tokenizeScalar(u8, status_section, '\n');
    var rows: List = .empty;
    var count: usize = 0;
    var untracked: usize = 0;
    while (status.next()) |line| {
        if (line.len < 4) return error.InvalidReport;
        const code = std.mem.trim(u8, line[0..2], " ");
        if (std.mem.eql(u8, code, "??")) untracked += 1;
        try rows.print(arena, "{s}{s} {s}", .{ if (count == 0) ": " else ", ", code, line[3..] });
        count += 1;
    }
    try out.print(arena, "\nstatus: {d}{s}", .{ count, rows.items });
    rows.clearRetainingCapacity();
    count = 0;
    const log_section = sections.next() orelse return error.InvalidReport;
    var log = std.mem.tokenizeScalar(u8, log_section, '\n');
    if (file_log) |commits| try append_file_log(arena, &out, commits);
    while (file_log == null) {
        const line = log.next() orelse break;
        const hash, const subject = std.mem.cutScalar(u8, line, '\t') orelse
            return error.InvalidReport;
        var cells: std.Io.Writer.Allocating = .init(arena);
        const model_text = @import("../harness/model_text.zig");
        try model_text.cell(&cells.writer, hash);
        try cells.writer.writeByte(',');
        try model_text.cell(&cells.writer, subject);
        try rows.print(arena, "\n  {s}", .{cells.written()});
        count += 1;
    }
    if (count > 0) {
        try out.print(arena, "\ncommits[{d}]{{hash,subject}}:{s}", .{ count, rows.items });
    }
    var stats = std.mem.tokenizeScalar(u8, sections.next() orelse return error.InvalidReport, '\n');
    rows.clearRetainingCapacity();
    count = 0;
    var adds: u64 = 0;
    var dels: u64 = 0;
    while (stats.next()) |line| {
        const a, const rest = std.mem.cutScalar(u8, line, '\t') orelse return error.InvalidReport;
        const d, const path = std.mem.cutScalar(u8, rest, '\t') orelse return error.InvalidReport;
        try rows.print(arena, "{s}{s}", .{ if (count == 0) ": " else ", ", path });
        if (std.mem.eql(u8, a, "-")) try rows.appendSlice(arena, " (binary)") else {
            adds += try std.fmt.parseInt(u32, a, 10);
            dels += try std.fmt.parseInt(u32, d, 10);
            try rows.print(arena, " +{s} -{s}", .{ a, d });
        }
        count += 1;
    }
    try out.print(arena, "\ndiff ({s}): {d} file{s}, +{d} -{d}{s}", .{
        if (base != null) "vs fork point" else "uncommitted",
        count,
        if (count == 1) "" else "s",
        adds,
        dels,
        rows.items,
    });
    if (untracked > 0) try out.print(arena, " (and {d} untracked, not in the diff)", .{untracked});
    rows.clearRetainingCapacity();
    count = 0;
    var check = std.mem.tokenizeScalar(u8, sections.next() orelse return error.InvalidReport, '\n');
    while (check.next()) |line| {
        if (std.mem.findScalar(u8, " +-", line[0]) != null) continue;
        try rows.print(arena, "\n  {s}", .{line});
        count += 1;
    }
    if (count == 0) {
        try out.appendSlice(arena, "\ncheck: clean");
    } else {
        try out.print(arena, "\ncheck: {d} problem{s}{s}", .{
            count,
            if (count == 1) "" else "s",
            rows.items,
        });
    }
    if (hunks) {
        rows.clearRetainingCapacity();
        count = 0;
        var path: []const u8 = "";
        var body = false;
        try check_patch(sections.rest());
        var patch = std.mem.tokenizeScalar(u8, sections.rest(), '\n');
        while (patch.next()) |line| {
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                body = false;
                path = "";
            } else if (std.mem.startsWith(u8, line, "@@")) {
                try rows.print(arena, "\n{s} {s}", .{ path, line });
                body = true;
                count += 1;
            } else if (body) {
                try rows.print(arena, "\n{s}", .{line});
            } else if (std.mem.startsWith(u8, line, "+++ b/") or
                std.mem.startsWith(u8, line, "--- a/"))
            {
                path = line[6..];
            }
        }
        try out.print(arena, "\nhunks: {d}{s}", .{ count, rows.items });
    }
    return out.items;
}

// ---- state: the git facts of one git{} call, from direct git launches

const git_run = @import("../git/run.zig");
const git_symbols = @import("git_symbols.zig");
const Finder = @import("../scout/finder.zig");

/// The bytes of one git output kept (git is killed past it).
pub const STATE_OUTPUT_MAX = 4 << 20;
pub const STATE_STATUS_MAX = 40;
pub const STATE_STAT_MAX = 40;
pub const STATE_CHECK_MAX = 20;
/// Lines of hunks shown in all.
pub const STATE_HUNK_LINES = 160;
pub const STATE_LOG_MAX = 50;
/// Files listed per commit.
pub const STATE_FILES_MAX = 12;
pub const EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

pub const StateOptions = struct {
    /// "": the uncommitted changes. A ref: the worktree against its fork point with HEAD.
    base: []const u8 = "",
    /// One commit: its message and its own diff; status is left out.
    rev: []const u8 = "",
    /// "A..B" or "A...B" (from their fork point): the log of A..B and the diff A to B.
    range: []const u8 = "",
    /// Pathspecs that limit status, diff and hunks; they go after `--`.
    paths: []const []const u8 = &.{},
    /// Hunks that hold one of these (literal); `hunks`: every hunk.
    names: []const []const u8 = &.{},
    hunks: bool = false,
    /// Commits listed (0: 5; at most STATE_LOG_MAX).
    log: i64 = 0,
    /// The changed files of each listed commit.
    files: bool = false,
    /// Index-only diff (`git diff --cached`), scoped by paths/names/context.
    staged: bool = false,
    /// Context lines of a hunk (0: 3; at most 20).
    context: i64 = 0,
    finder: ?Finder = null,
};

/// The JSON report (with its short form in `text`), or why git could not answer.
pub const StateAnswer = union(enum) {
    report: struct { json: []const u8, text: []const u8 },
    refused: []const u8,
};

/// The real git of `state`: direct launches in one folder.
pub const DirectGit = struct {
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    /// Bytes of stdout one git keeps.
    cap: usize = STATE_OUTPUT_MAX,

    pub const Handle = git_run.Started;

    pub fn start(git: *DirectGit, arena: Allocator, args: []const []const u8) Allocator.Error!Handle {
        return git_run.start(arena, git.io, git.env, git.dir, args);
    }

    pub fn wait(git: *DirectGit, arena: Allocator, handle: *Handle) Allocator.Error!git_run.Result {
        return git_run.wait(arena, git.io, handle, git.cap);
    }
};

const StateItem = struct { path: []const u8, code: []const u8 = "", add: i64 = 0, del: i64 = 0 };
const StateCommit = struct { hash: []const u8, subject: []const u8, files: []const []const u8 };
const StateHunk = struct { path: []const u8, head: []const u8, text: []const u8 = "", lines: u32 = 0 };

/// The lines of `text` split at '\n' with a trailing '\r' cut; a last empty piece is no line.
const Lines = struct {
    rest: []const u8,
    done: bool = false,

    fn next(lines: *Lines) ?[]const u8 {
        if (lines.done) return null;
        if (std.mem.findScalar(u8, lines.rest, '\n')) |i| {
            const line = lines.rest[0..i];
            lines.rest = lines.rest[i + 1 ..];
            return std.mem.trimEnd(u8, line, "\r");
        }
        lines.done = true;
        if (lines.rest.len == 0) return null;
        return std.mem.trimEnd(u8, lines.rest, "\r");
    }
};

/// A ref or hash safe to pass as an argument: never an option.
fn safe_ref(s: []const u8) bool {
    return s.len > 0 and s[0] != '-';
}

fn parse_int(s: []const u8) i64 {
    return std.fmt.parseInt(i64, s, 10) catch 0;
}

/// A path as status v1 shows it: quoted when it has a space and git did not quote it.
fn v1_path(arena: Allocator, p: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, p, "\"") and std.mem.findScalar(u8, p, ' ') != null) {
        return std.mem.concat(arena, u8, &.{ "\"", p, "\"" });
    }
    return p;
}

fn diff_args(
    arena: Allocator,
    with_patch: bool,
    check: bool,
    staged: bool,
    context: i64,
    from: []const u8,
    to: []const u8,
    spec: []const []const u8,
) Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "diff", "--no-color", "--no-ext-diff", "--no-textconv" });
    if (staged) try a.append(arena, "--cached");
    if (check) {
        try a.append(arena, "--check");
    } else if (with_patch) {
        try a.appendSlice(arena, &.{ "--numstat", "-p", try arena.print("-U{d}", .{context}) });
    } else try a.append(arena, "--numstat");
    try a.append(arena, from);
    if (to.len > 0) try a.append(arena, to);
    try a.appendSlice(arena, spec);
    return a.items;
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// The two ends of a range ("" when no range); an empty end is HEAD. `three`: "A...B".
const Range = struct { a: []const u8 = "", b: []const u8 = "", three: bool = false };

/// Null: the range has no "..".
fn split_range(range: []const u8) ?Range {
    if (range.len == 0) return .{};
    const i = std.mem.find(u8, range, "..") orelse return null;
    var r: Range = .{ .a = range[0..i], .b = range[i + 2 ..] };
    if (std.mem.startsWith(u8, r.b, ".")) {
        r.b = r.b[1..];
        r.three = true;
    }
    if (r.a.len == 0) r.a = "HEAD";
    if (r.b.len == 0) r.b = "HEAD";
    return r;
}

/// Why `state` refuses `o` before any git runs, in the order of its checks: the range form, a
/// ref that looks like an option, more than one of base, rev and range. Null: git may run.
pub fn refusal(arena: Allocator, o: StateOptions) Allocator.Error!?[]const u8 {
    const range = split_range(o.range) orelse return try arena.print(
        "range {f}: give A..B or A...B",
        .{std.json.fmt(o.range, .{})},
    );
    for ([_][]const u8{ o.base, o.rev, range.a, range.b }) |r| {
        if (r.len > 0 and !safe_ref(r)) {
            return try arena.print("bad ref {f}", .{std.json.fmt(r, .{})});
        }
    }
    const given = @as(u8, @intFromBool(o.base.len > 0)) + @intFromBool(o.rev.len > 0) +
        @intFromBool(o.range.len > 0);
    if (given > 1) return "give one of base, rev or range";
    if (o.staged and given > 0) return "staged cannot be combined with base, rev or range";
    return null;
}

/// git{} (text and structured): branch, HEAD, status, the recent log, the diff stat,
/// `diff --check` and the hunks that hold given names, in one bounded report. Only git runs (no shell).
pub fn state(
    comptime Git: type,
    git: *Git,
    arena: Allocator,
    dir: []const u8,
    o: StateOptions,
) Allocator.Error!StateAnswer {
    if (try refusal(arena, o)) |why| return .{ .refused = why };
    const range = split_range(o.range).?;
    const range_a = range.a;
    const range_b = range.b;
    const three = range.three;
    var nlog: i64 = std.math.clamp(if (o.log > 0) o.log else 5, 1, STATE_LOG_MAX);
    const context: i64 = std.math.clamp(if (o.context > 0) o.context else 3, 0, 20);
    var spec_list: std.ArrayList([]const u8) = .empty;
    try spec_list.append(arena, "--");
    for (o.paths) |p| {
        if (p.len > 0) try spec_list.append(arena, p);
    }
    const spec = spec_list.items;
    const with_patch = o.hunks or o.names.len > 0;
    var log_args: std.ArrayList([]const u8) = .empty;
    try log_args.appendSlice(arena, &.{
        "log", "--no-color", try arena.print("-n{d}", .{nlog + 1}), "--format=%x01%h%x09%s",
    });
    if (o.files) try log_args.append(arena, "--name-only");
    // The default view: log and diff start with the status (the diff from HEAD; again from the
    // empty tree when there is no commit).
    const plain = o.rev.len == 0 and o.base.len == 0 and o.range.len == 0;
    var log_h: ?Git.Handle = null;
    var ns_h: ?Git.Handle = null;
    var ck_h: ?Git.Handle = null;
    var full_h: ?Git.Handle = null;
    var rev_verify_h: ?Git.Handle = null;
    var base_mb_h: ?Git.Handle = null;
    var base_lr_h: ?Git.Handle = null;
    var range_a_h: ?Git.Handle = null;
    var range_b_h: ?Git.Handle = null;
    var range_mb_h: ?Git.Handle = null;
    var range_lr_h: ?Git.Handle = null;
    if (plain) {
        try log_args.appendSlice(arena, spec);
        log_h = try git.start(arena, log_args.items);
    }
    var st_args: std.ArrayList([]const u8) = .empty;
    try st_args.appendSlice(arena, &.{
        "status", "--porcelain=v2", "--branch", "--untracked-files=normal",
    });
    try st_args.appendSlice(arena, spec);
    var st_h: ?Git.Handle = try git.start(arena, st_args.items);
    if (o.rev.len > 0) {
        const verify = try std.mem.concat(arena, u8, &.{ o.rev, "^{commit}" });
        rev_verify_h = try git.start(arena, &.{ "rev-parse", "--verify", "--quiet", verify });
    } else if (o.base.len > 0) {
        base_mb_h = try git.start(arena, &.{ "merge-base", o.base, "HEAD" });
        base_lr_h = try git.start(arena, &.{
            "rev-list",                                             "--left-right", "--count",
            try std.mem.concat(arena, u8, &.{ o.base, "...HEAD" }),
        });
    } else if (o.range.len > 0) {
        const va = try std.mem.concat(arena, u8, &.{ range_a, "^{commit}" });
        const vb = try std.mem.concat(arena, u8, &.{ range_b, "^{commit}" });
        range_a_h = try git.start(arena, &.{ "rev-parse", "--verify", "--quiet", va });
        range_b_h = try git.start(arena, &.{ "rev-parse", "--verify", "--quiet", vb });
        if (three) {
            range_mb_h = try git.start(arena, &.{ "merge-base", range_a, range_b });
        }
        range_lr_h = try git.start(arena, &.{
            "rev-list",                                                   "--left-right", "--count",
            try std.mem.concat(arena, u8, &.{ range_a, "...", range_b }),
        });
    }
    const st = try wait_git(Git, git, arena, &st_h);
    if (st.code != 0) {
        for ([_]*?Git.Handle{
            &log_h,      &ns_h,       &ck_h,      &rev_verify_h,
            &base_mb_h,  &base_lr_h,  &range_a_h, &range_b_h,
            &range_mb_h, &range_lr_h,
        }) |h| _ = try wait_git(Git, git, arena, h);
        return .{ .refused = switch (st.end) {
            .timed_out => try arena.print(
                "git status did not end within {d} s in {s} (the machine may be busy): " ++
                    "no state was read. Run git{{}} again.",
                .{ @divExact(git_run.TIMEOUT_MS, std.time.ms_per_s), dir },
            ),
            .not_started, .exited, .killed => try arena.print(
                "git status failed in {s} (exit {d}): not a git repository?",
                .{ dir, st.code },
            ),
        } };
    }
    var branch: []const u8 = "";
    var upstream: []const u8 = "";
    var oid: []const u8 = "";
    var ahead: i64 = -1;
    var behind: i64 = -1;
    var status: std.ArrayList(StateItem) = .empty;
    var has_tracked_change = false;
    var st_lines: Lines = .{ .rest = st.output };
    // The output is at most STATE_OUTPUT_MAX bytes: the loop ends at its last line.
    while (st_lines.next()) |line| {
        if (line.len < 2) continue;
        switch (line[0]) {
            '#' => {
                const key, const val = std.mem.cutScalar(u8, line[2..], ' ') orelse .{ line[2..], "" };
                const Key = enum { @"branch.oid", @"branch.head", @"branch.upstream", @"branch.ab" };
                const known = std.meta.stringToEnum(Key, key) orelse continue;
                switch (known) {
                    .@"branch.oid" => oid = if (std.mem.eql(u8, val, "(initial)")) "" else val,
                    .@"branch.head" => branch = if (std.mem.eql(u8, val, "(detached)"))
                        "HEAD (no branch)"
                    else
                        val,
                    .@"branch.upstream" => upstream = val,
                    .@"branch.ab" => {
                        const a, const b = std.mem.cutScalar(u8, val, ' ') orelse .{ val, "" };
                        ahead = parse_int(if (std.mem.startsWith(u8, a, "+")) a[1..] else a);
                        behind = parse_int(if (std.mem.startsWith(u8, b, "-")) b[1..] else b);
                    },
                }
            },
            '?' => try status.append(arena, .{ .code = "??", .path = try v1_path(arena, line[2..]) }),
            '1', '2', 'u' => {
                const n: usize = switch (line[0]) {
                    '1' => 9,
                    '2' => 10,
                    else => 11,
                };
                var fields: [11][]const u8 = undefined;
                var count: usize = 0;
                var rest = line;
                while (count < n - 1) : (count += 1) {
                    const field, rest = std.mem.cutScalar(u8, rest, ' ') orelse break;
                    fields[count] = field;
                }
                if (count < n - 1) continue;
                fields[n - 1] = rest;
                if (line[0] == 'u' or !o.staged or (fields[1].len > 0 and fields[1][0] != '.')) {
                    has_tracked_change = true;
                }
                const xy = try arena.dupe(u8, fields[1]);
                std.mem.replaceScalar(u8, xy, '.', ' ');
                var path = try v1_path(arena, fields[n - 1]);
                if (line[0] == '2') {
                    const to, const orig = std.mem.cutScalar(u8, fields[n - 1], '\t') orelse
                        .{ fields[n - 1], "" };
                    path = try std.mem.concat(arena, u8, &.{
                        try v1_path(arena, orig), " -> ", try v1_path(arena, to),
                    });
                }
                try status.append(arena, .{ .code = trimmed(xy), .path = path });
            },
            else => {},
        }
    }
    if (upstream.len == 0 or o.base.len > 0) {
        ahead = -1;
        behind = -1;
    } else if (ahead < 0) {
        // The upstream is gone.
        ahead = 0;
        behind = 0;
    }
    const up_ahead = ahead;
    const up_behind = behind;

    var head: []const u8 = "";
    var from: []const u8 = if (oid.len > 0) "HEAD" else EMPTY_TREE;
    var fork: []const u8 = "";
    var message: []const u8 = "";
    var to: []const u8 = "";
    var rev_msg_h: ?Git.Handle = null;
    if (o.rev.len > 0) {
        const full_r = try wait_git(Git, git, arena, &rev_verify_h);
        if (full_r.code != 0) return .{ .refused = try arena.print(
            "unknown commit {f}",
            .{std.json.fmt(o.rev, .{})},
        ) };
        const full = trimmed(full_r.output);
        rev_msg_h = try git.start(arena, &.{
            "log", "-1", "--format=%h %an %ad%n%n%B", "--date=short", full,
        });
        const parent = try std.mem.concat(arena, u8, &.{ full, "^" });
        var pc_h: ?Git.Handle = try git.start(
            arena,
            &.{ "rev-parse", "--verify", "--quiet", parent },
        );
        const pc = try wait_git(Git, git, arena, &pc_h);
        from = if (pc.code == 0) parent else EMPTY_TREE;
        to = full;
        nlog = 0;
    } else if (o.base.len > 0) {
        const mb = try wait_git(Git, git, arena, &base_mb_h);
        if (mb.code != 0) {
            _ = try wait_git(Git, git, arena, &base_lr_h);
            return .{ .refused = try arena.print(
                "no fork point of {f} and HEAD (unknown ref?)",
                .{std.json.fmt(o.base, .{})},
            ) };
        }
        fork = trimmed(mb.output);
        from = fork;
        try log_args.append(arena, try std.mem.concat(arena, u8, &.{ fork, "..HEAD" }));
    } else if (o.range.len > 0) {
        const ra = try wait_git(Git, git, arena, &range_a_h);
        if (ra.code != 0) {
            for ([_]*?Git.Handle{ &range_b_h, &range_mb_h, &range_lr_h }) |h| {
                _ = try wait_git(Git, git, arena, h);
            }
            return .{ .refused = try arena.print(
                "unknown commit {f}",
                .{std.json.fmt(range_a, .{})},
            ) };
        }
        const rb = try wait_git(Git, git, arena, &range_b_h);
        if (rb.code != 0) {
            for ([_]*?Git.Handle{ &range_mb_h, &range_lr_h }) |h| {
                _ = try wait_git(Git, git, arena, h);
            }
            return .{ .refused = try arena.print(
                "unknown commit {f}",
                .{std.json.fmt(range_b, .{})},
            ) };
        }
        from = range_a;
        to = range_b;
        if (three) {
            const mb = try wait_git(Git, git, arena, &range_mb_h);
            if (mb.code != 0) {
                _ = try wait_git(Git, git, arena, &range_lr_h);
                return .{ .refused = try arena.print(
                    "no fork point of {f} and {f}",
                    .{ std.json.fmt(range_a, .{}), std.json.fmt(range_b, .{}) },
                ) };
            }
            fork = trimmed(mb.output);
            from = fork;
        }
        try log_args.append(arena, try std.mem.concat(arena, u8, &.{ range_a, "..", range_b }));
    }
    if (plain) {
        // Share the single worktree scan from `git status`: when no tracked file changed,
        // `git diff` and `git diff --check` are both empty.
        if (has_tracked_change) {
            ns_h = try git.start(
                arena,
                try diff_args(arena, with_patch, false, o.staged, context, from, to, spec),
            );
            ck_h = try git.start(
                arena,
                try diff_args(arena, with_patch, true, o.staged, context, from, to, spec),
            );
            if (with_patch and o.finder != null) {
                full_h = try start_full_diff(Git, git, arena, from, to, spec);
            }
        }
    } else {
        if (nlog > 0 and oid.len > 0) {
            try log_args.appendSlice(arena, spec);
            log_h = try git.start(arena, log_args.items);
        }
        ns_h = try git.start(
            arena,
            try diff_args(arena, with_patch, false, false, context, from, to, spec),
        );
        ck_h = try git.start(
            arena,
            try diff_args(arena, with_patch, true, false, context, from, to, spec),
        );
    }
    if (rev_msg_h != null) {
        message = trimmed((try wait_git(Git, git, arena, &rev_msg_h)).output);
    }
    if (base_lr_h != null) {
        const lr = try wait_git(Git, git, arena, &base_lr_h);
        left_right(lr.output, &behind, &ahead);
    }
    if (range_lr_h != null) {
        const lr = try wait_git(Git, git, arena, &range_lr_h);
        left_right(lr.output, &behind, &ahead);
    }
    const lg = (try wait_git(Git, git, arena, &log_h)).output;
    var commits: std.ArrayList(StateCommit) = .empty;
    var log_more = false;
    if (nlog > 0 and oid.len > 0) {
        var records = std.mem.splitScalar(u8, lg, 1);
        // The output is at most STATE_OUTPUT_MAX bytes: the loop ends at its last record.
        while (records.next()) |rec| {
            if (rec.len == 0) continue;
            var rec_lines: Lines = .{ .rest = trimmed(rec) };
            const first = rec_lines.next() orelse "";
            const hash, const subject = std.mem.cutScalar(u8, first, '\t') orelse .{ first, "" };
            var files: std.ArrayList([]const u8) = .empty;
            while (rec_lines.next()) |l| {
                if (l.len > 0) try files.append(arena, l);
            }
            if (commits.items.len == nlog) {
                log_more = true;
                break;
            }
            try commits.append(arena, .{ .hash = hash, .subject = subject, .files = files.items });
        }
    }
    if (commits.items.len > 0 and commits.items[0].hash.len > 0 and
        std.mem.startsWith(u8, oid, commits.items[0].hash))
    {
        head = commits.items[0].hash;
    } else if (oid.len > 0) {
        const h = try run_git(Git, git, arena, &.{ "rev-parse", "--short", "HEAD" });
        if (h.code == 0) head = trimmed(h.output);
    }

    var ns = (try wait_git(Git, git, arena, &ns_h)).output;
    var patch: []const u8 = "";
    if (with_patch) {
        if (std.mem.find(u8, ns, "\n\n")) |i| {
            patch = ns[i + 2 ..];
            ns = ns[0 .. i + 1];
        }
    }
    if (with_patch and patch.len > 0 and o.finder != null and full_h == null) {
        full_h = try start_full_diff(Git, git, arena, from, to, spec);
    }
    var stat: std.ArrayList(StateItem) = .empty;
    var adds: i64 = 0;
    var dels: i64 = 0;
    var ns_lines: Lines = .{ .rest = ns };
    while (ns_lines.next()) |line| {
        const a, const rest = std.mem.cutScalar(u8, line, '\t') orelse continue;
        const d, const path = std.mem.cutScalar(u8, rest, '\t') orelse continue;
        const add = parse_int(a);
        const del = parse_int(d);
        adds += add;
        dels += del;
        const binary = std.mem.eql(u8, a, "-");
        try stat.append(arena, .{ .path = path, .add = add, .del = del, .code = if (binary) "bin" else "" });
    }
    const ck = (try wait_git(Git, git, arena, &ck_h)).output;
    var check: std.ArrayList([]const u8) = .empty;
    var ck_lines: Lines = .{ .rest = ck };
    while (ck_lines.next()) |line| {
        if (line.len == 0 or line[0] == '+' or line[0] == '-' or line[0] == ' ') continue;
        try check.append(arena, line);
    }
    var hunks: std.ArrayList(StateHunk) = .empty;
    var tally: HunkTally = .{};
    const full_res = try wait_git(Git, git, arena, &full_h);
    if (with_patch) {
        var heads: git_symbols.HeadLookup = .{};
        if (patch.len > 0 and full_res.success) {
            heads = try .init(arena, full_res.output);
        }
        var path: []const u8 = "";
        var cur: StateHunk = .{ .path = "", .head = "" };
        var in_hunk = false;
        var body: std.ArrayList(u8) = .empty;
        var patch_lines: Lines = .{ .rest = patch };
        while (patch_lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                try flush(arena, &cur, &body, &in_hunk, o, &hunks, &tally, &heads);
                heads.select(line["diff --git ".len..]);
                path = "";
            } else if (!in_hunk and std.mem.startsWith(u8, line, "index ")) {
                heads.check_index(line);
            } else if (!in_hunk and std.mem.startsWith(u8, line, "--- a/")) {
                path = line[6..];
            } else if (!in_hunk and std.mem.startsWith(u8, line, "+++ b/")) {
                path = line[6..];
            } else if (std.mem.startsWith(u8, line, "@@")) {
                try flush(arena, &cur, &body, &in_hunk, o, &hunks, &tally, &heads);
                cur = .{ .path = path, .head = line };
                in_hunk = true;
            } else if (in_hunk and (line.len == 0 or std.mem.findScalar(u8, " +-\\", line[0]) != null)) {
                try body.appendSlice(arena, line);
                try body.append(arena, '\n');
                cur.lines += 1;
            } else if (in_hunk) {
                try flush(arena, &cur, &body, &in_hunk, o, &hunks, &tally, &heads);
            }
        }
        try flush(arena, &cur, &body, &in_hunk, o, &hunks, &tally, &heads);
    }

    // The short form.
    var t: std.ArrayList(u8) = .empty;
    try t.print(arena, "{s} @ {s}", .{
        if (branch.len > 0) branch else "(detached)", if (head.len > 0) head else "(no commits)",
    });
    if (upstream.len > 0 and o.base.len == 0) {
        try t.print(arena, ", upstream {s}: {d} ahead, {d} behind", .{ upstream, up_ahead, up_behind });
    }
    if (o.base.len > 0) try t.print(arena, ", base {s} (fork {s}): {d} ahead, {d} behind", .{
        o.base, fork[0..@min(fork.len, 7)], ahead, behind,
    });
    if (o.range.len > 0) try t.print(
        arena,
        ", range {s}: {s} has {d} commits not in {s}, {s} has {d} not in {s}",
        .{ o.range, range_b, ahead, range_a, range_a, behind, range_b },
    );
    try t.append(arena, '\n');
    if (o.range.len > 0) {} else if (o.rev.len > 0) {
        try t.print(arena, "commit {s}\n", .{message});
    } else {
        try t.print(arena, "status: {d}", .{status.items.len});
        for (status.items, 0..) |s, i| {
            if (i == STATE_STATUS_MAX) {
                try t.print(arena, " … {d} more (paths= narrows)", .{status.items.len - i});
                break;
            }
            try t.print(arena, "{s}{s} {s}", .{ if (i == 0) ": " else ", ", s.code, s.path });
        }
        try t.append(arena, '\n');
    }
    try state_log(arena, &t, commits.items, if (log_more) @min(nlog * 2, STATE_LOG_MAX) else 0);
    const what = if (plain)
        (if (o.staged) "staged" else "uncommitted")
    else if (o.rev.len > 0)
        "commit"
    else if (o.base.len > 0)
        "vs fork point"
    else
        try arena.print("{s} to {s}", .{ if (three) from[0..@min(from.len, 12)] else from, to });
    try t.print(arena, "diff ({s}): {d} file{s}, +{d} -{d}", .{
        what, stat.items.len, if (stat.items.len == 1) "" else "s", adds, dels,
    });
    for (stat.items, 0..) |s, i| {
        if (i == STATE_STAT_MAX) {
            try t.print(arena, " … {d} more (paths= narrows)", .{stat.items.len - i});
            break;
        }
        const sep = if (i == 0) ": " else ", ";
        if (std.mem.eql(u8, s.code, "bin")) {
            try t.print(arena, "{s}{s} (binary)", .{ sep, s.path });
        } else try t.print(arena, "{s}{s} +{d} -{d}", .{ sep, s.path, s.add, s.del });
    }
    var untracked: usize = 0;
    for (status.items) |s| {
        if (std.mem.eql(u8, s.code, "??")) untracked += 1;
    }
    if (untracked > 0 and o.rev.len == 0 and o.range.len == 0) {
        try t.print(arena, " (and {d} untracked, not in the diff)", .{untracked});
    }
    try t.append(arena, '\n');
    if (check.items.len == 0) {
        try t.appendSlice(arena, "check: clean\n");
    } else {
        try t.print(arena, "check: {d} problem{s}\n", .{
            check.items.len, if (check.items.len == 1) "" else "s",
        });
        for (check.items, 0..) |c, i| {
            if (i == STATE_CHECK_MAX) {
                try t.print(arena, "  … {d} more\n", .{check.items.len - i});
                break;
            }
            try t.print(arena, "  {s}\n", .{c});
        }
    }
    if (with_patch) {
        try t.appendSlice(arena, "hunks");
        if (o.names.len > 0) try t.print(arena, " with {s}", .{try std.mem.join(arena, " | ", o.names)});
        try t.print(arena, ": {d}", .{tally.total});
        if (hunks.items.len < tally.total) try t.print(
            arena,
            " ({d} shown, {d} of {d} lines; paths= or names= narrows)",
            .{ hunks.items.len, tally.shown_lines, tally.all_lines },
        );
        try t.append(arena, '\n');
        for (hunks.items) |h| try t.print(arena, "{s} {s}\n{s}", .{ h.path, h.head, h.text });
    }
    const text = std.mem.trimEnd(u8, t.items, "\n");

    // The structured form.
    var b: std.ArrayList(u8) = .empty;
    const q = std.json.fmt;
    try b.print(arena, "{{\"branch\":{f},\"head\":{f},\"upstream\":{f},\"base\":{f},\"fork\":{f}", .{
        q(branch, .{}), q(head, .{}), q(upstream, .{}), q(o.base, .{}), q(fork, .{}),
    });
    try b.print(arena, ",\"ahead\":{d},\"behind\":{d},\"rev\":{f},\"message\":{f}", .{
        ahead, behind, q(o.rev, .{}), q(message, .{}),
    });
    try b.print(arena, ",\"status\":{{\"total\":{d},\"items\":[", .{status.items.len});
    for (status.items[0..@min(status.items.len, STATE_STATUS_MAX)], 0..) |s, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"code\":{f},\"path\":{f}}}", .{ q(s.code, .{}), q(s.path, .{}) });
    }
    try b.appendSlice(arena, "]},\"log\":{\"items\":[");
    for (commits.items, 0..) |c, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"hash\":{f},\"subject\":{f},\"total_files\":{d},\"files\":[", .{
            q(c.hash, .{}), q(c.subject, .{}), c.files.len,
        });
        for (c.files[0..@min(c.files.len, STATE_FILES_MAX)], 0..) |f, k| {
            if (k > 0) try b.append(arena, ',');
            try b.print(arena, "{f}", .{q(f, .{})});
        }
        try b.appendSlice(arena, "]}");
    }
    try b.print(
        arena,
        "],\"more\":{}}},\"diff\":{{\"from\":{f},\"staged\":{}",
        .{ log_more, q(from, .{}), o.staged },
    );
    try b.print(arena, ",\"files\":{d},\"add\":{d},\"del\":{d},\"items\":[", .{
        stat.items.len, adds, dels,
    });
    for (stat.items[0..@min(stat.items.len, STATE_STAT_MAX)], 0..) |s, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"path\":{f},\"add\":{d},\"del\":{d},\"binary\":{}}}", .{
            q(s.path, .{}), s.add, s.del, std.mem.eql(u8, s.code, "bin"),
        });
    }
    try b.print(arena, "]}},\"check\":{{\"total\":{d},\"items\":[", .{check.items.len});
    for (check.items[0..@min(check.items.len, STATE_CHECK_MAX)], 0..) |c, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{f}", .{q(c, .{})});
    }
    try b.print(arena, "]}},\"hunks\":{{\"total\":{d},\"shown\":{d},\"lines\":{d},\"items\":[", .{
        tally.total, hunks.items.len, tally.all_lines,
    });
    for (hunks.items, 0..) |h, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"path\":{f},\"head\":{f},\"text\":{f}}}", .{
            q(h.path, .{}), q(h.head, .{}), q(h.text, .{}),
        });
    }
    try b.print(arena, "]}},\"text\":{f}}}", .{q(text, .{})});
    return .{ .report = .{ .json = b.items, .text = text } };
}

/// Lines one show gives.
pub const SHOW_LINES = 400;
/// Bytes of a file that show reads.
pub const SHOW_BYTES = 8 << 20;
/// The first bytes of a shown file where a NUL makes it binary.
const SHOW_BINARY_PROBE = 8000;

/// The two parts of a show spec "REV:PATH"; an empty REV is HEAD.
pub const ShowSpec = struct { rev: []const u8, path: []const u8 };

pub const ShowParse = union(enum) { spec: ShowSpec, refused: []const u8 };

/// The parts of `spec`, or why show refuses it before git runs: no ":PATH", or a ref that git
/// reads as an option.
pub fn show_spec(arena: Allocator, spec: []const u8) Allocator.Error!ShowParse {
    const rev, const path = std.mem.cutScalar(u8, spec, ':') orelse .{ spec, "" };
    if (path.len == 0) return .{ .refused = try arena.print(
        "show {f}: give REV:PATH, as in show=\"HEAD~1:src/a.odin\"",
        .{std.json.fmt(spec, .{})},
    ) };
    const ref = if (rev.len == 0) "HEAD" else rev;
    if (!safe_ref(ref)) {
        return .{ .refused = try arena.print("bad ref {f}", .{std.json.fmt(ref, .{})}) };
    }
    return .{ .spec = .{ .rev = ref, .path = path } };
}

/// git{show="REV:PATH", from=N}: the file at a commit with line numbers, at most SHOW_LINES lines
/// from line `from` (1 when 0). One `git show`; a failure asks rev-parse whether the commit is
/// known. JSON {show{rev, path, line, last, total}, text}.
pub fn show(
    comptime Git: type,
    git: *Git,
    arena: Allocator,
    spec: []const u8,
    s: ShowSpec,
    from: i64,
) Allocator.Error!StateAnswer {
    const q = std.json.fmt;
    const object = try std.mem.concat(arena, u8, &.{ s.rev, ":", s.path });
    const r = try run_git(Git, git, arena, &.{ "show", "--no-color", "--no-textconv", object });
    if (!r.success) {
        const commit = try std.mem.concat(arena, u8, &.{ s.rev, "^{commit}" });
        const known = try run_git(Git, git, arena, &.{ "rev-parse", "--verify", "--quiet", commit });
        if (!known.success) {
            return .{ .refused = try arena.print("unknown commit {f}", .{q(s.rev, .{})}) };
        }
        return .{ .refused = try arena.print(
            "{s} is not in {s} (paths are from the repo root; git{{rev={f}, files=true}} lists " ++
                "its changes)",
            .{ s.path, s.rev, q(s.rev, .{}) },
        ) };
    }
    const body = r.output;
    if (std.mem.findScalar(u8, body[0..@min(body.len, SHOW_BINARY_PROBE)], 0) != null) {
        return .{ .refused = try arena.print("{s}:{s} is a binary file ({d} bytes)", .{
            s.rev, s.path, body.len,
        }) };
    }
    const content = if (std.mem.endsWith(u8, body, "\n")) body[0 .. body.len - 1] else body;
    const total: i64 = @intCast(std.mem.count(u8, content, "\n") + 1);
    const first = std.math.clamp(if (from > 0) from else 1, 1, total);
    const last = @min(total, first + SHOW_LINES - 1);
    var t: List = .empty;
    try t.print(arena, "{s}:{s} lines {d}-{d} of {d}\n", .{ s.rev, s.path, first, last, total });
    var rows = std.mem.splitScalar(u8, content, '\n');
    var n: i64 = 0;
    // At most SHOW_BYTES of lines: the loop ends at the last shown line.
    while (rows.next()) |row| {
        n += 1;
        if (n < first) continue;
        if (n > last) break;
        const line = if (std.mem.endsWith(u8, row, "\r")) row[0 .. row.len - 1] else row;
        try t.print(arena, "{d:>6}\t{s}\n", .{ @as(u64, @intCast(n)), line });
    }
    if (last < total) {
        try t.print(arena, "… git{{show={f}, from={d}}} reads on", .{ q(spec, .{}), last + 1 });
    }
    const text = std.mem.trimEnd(u8, t.items, "\n");
    const json = try arena.print(
        "{{\"show\":{{\"rev\":{f},\"path\":{f},\"line\":{d},\"last\":{d},\"total\":{d}}}," ++
            "\"text\":{f}}}",
        .{ q(s.rev, .{}), q(s.path, .{}), first, last, total, q(text, .{}) },
    );
    return .{ .report = .{ .json = json, .text = text } };
}

fn run_git(comptime Git: type, git: *Git, arena: Allocator, args: []const []const u8) Allocator.Error!git_run.Result {
    var h: ?Git.Handle = try git.start(arena, args);
    return wait_git(Git, git, arena, &h);
}

fn start_full_diff(
    comptime Git: type,
    git: *Git,
    arena: Allocator,
    from: []const u8,
    to: []const u8,
    spec: []const []const u8,
) Allocator.Error!Git.Handle {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        "diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U2147483647", from,
    });
    if (to.len > 0) try args.append(arena, to);
    try args.appendSlice(arena, spec);
    return git.start(arena, args.items);
}

/// The result of a started git; an empty one when none started.
fn wait_git(comptime Git: type, git: *Git, arena: Allocator, h: *?Git.Handle) Allocator.Error!git_run.Result {
    const handle = if (h.*) |*handle| handle else return .{};
    defer h.* = null;
    return git.wait(arena, handle);
}

/// `rev-list --left-right --count` output: "behind<TAB>ahead".
fn left_right(output: []const u8, behind: *i64, ahead: *i64) void {
    var words = std.mem.tokenizeAny(u8, output, " \t\r\n");
    const left = words.next() orelse return;
    const right = words.next() orelse return;
    if (words.next() != null) return;
    behind.* = parse_int(left);
    ahead.* = parse_int(right);
}

const HunkTally = struct { total: usize = 0, all_lines: usize = 0, shown_lines: usize = 0 };

fn flush(
    arena: Allocator,
    cur: *StateHunk,
    body: *std.ArrayList(u8),
    in_hunk: *bool,
    options: StateOptions,
    hunks: *std.ArrayList(StateHunk),
    tally: *HunkTally,
    heads: *git_symbols.HeadLookup,
) Allocator.Error!void {
    if (!in_hunk.*) return;
    in_hunk.* = false;
    const text = try arena.dupe(u8, body.items);
    body.clearRetainingCapacity();
    if (options.finder) |finder| cur.head = try heads.head(arena, finder, cur.head, text);
    if (options.names.len > 0) {
        const hit = for (options.names) |n| {
            if (n.len == 0) continue;
            if (std.mem.find(u8, text, n) != null or std.mem.find(u8, cur.head, n) != null) break true;
        } else false;
        if (!hit) return;
    }
    tally.total += 1;
    tally.all_lines += cur.lines;
    if (tally.shown_lines + cur.lines > STATE_HUNK_LINES and hunks.items.len > 0) return;
    cur.text = text;
    tally.shown_lines += cur.lines;
    try hunks.append(arena, cur.*);
}

/// The log in plain TOON: `shown: N newest (log=M shows more)` when more commits exist, then
/// `commits[N]{hash,subject}:` with a files column when a commit has files.
fn state_log(arena: Allocator, b: *std.ArrayList(u8), commits: []const StateCommit, more_log: i64) Allocator.Error!void {
    if (commits.len == 0) return;
    if (more_log > 0) try b.print(arena, "shown: {d} newest (log={d} shows more)\n", .{ commits.len, more_log });
    const with_files = for (commits) |c| {
        if (c.files.len > 0) break true;
    } else false;
    try b.print(arena, "commits[{d}]{{hash,subject{s}}}:\n", .{ commits.len, if (with_files) ",files" else "" });
    const model_text = @import("../harness/model_text.zig");
    var cells: std.Io.Writer.Allocating = .init(arena);
    var files: List = .empty;
    for (commits) |c| {
        cells.clearRetainingCapacity();
        model_text.cell(&cells.writer, c.hash) catch return error.OutOfMemory;
        cells.writer.writeByte(',') catch return error.OutOfMemory;
        model_text.cell(&cells.writer, c.subject) catch return error.OutOfMemory;
        if (with_files) {
            files.clearRetainingCapacity();
            for (c.files, 0..) |f, i| {
                if (i == STATE_FILES_MAX) {
                    try files.print(arena, " … {d} more", .{c.files.len - i});
                    break;
                }
                if (i > 0) try files.appendSlice(arena, ", ");
                try files.appendSlice(arena, f);
            }
            cells.writer.writeByte(',') catch return error.OutOfMemory;
            model_text.cell(&cells.writer, files.items) catch return error.OutOfMemory;
        }
        try b.print(arena, "  {s}\n", .{cells.written()});
    }
}

test "codemode helpers: git refuses missing report records and bounded reads" {
    const t = std.testing;
    var owner: std.heap.ArenaAllocator = .init(t.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const section = BREAK ++ "\n";
    const prefix = "main\na123456\n" ++ section ++ section ++ section ++ section;
    try t.expectError(error.IncompleteReport, render(arena, prefix, null, false, null));
    try t.expectError(error.IncompleteReport, render(arena, prefix ++ END, null, true, null));
    const partial_patch = prefix ++ BREAK ++ "\ndiff --git a/f b/f\n";
    try t.expectError(error.IncompleteReport, render(arena, partial_patch, null, true, null));
    const too_large = try arena.alloc(u8, BYTES_MAX + 1);
    @memset(too_large, 'x');
    try t.expectError(error.ReportLimit, render(arena, too_large, null, false, null));
    const records = too_large[0 .. RECORDS_MAX + 1];
    @memset(records, '\n');
    try t.expectError(error.ReportLimit, render(arena, records, null, false, null));
    var patch: List = .empty;
    try patch.appendSlice(arena, prefix ++ BREAK ++ "\n");
    for (0..PATCH_LINES_MAX + 1) |_| try patch.appendSlice(arena, "+x\n");
    try patch.appendSlice(arena, END);
    try t.expectError(error.ReportLimit, render(arena, patch.items, null, true, null));
}

/// A git for `state` tests: each launch gives a fixed output by its sub-command, and adds its
/// arguments as one line to `launches`.
const FakeGit = struct {
    status: []const u8 = "",
    log: []const u8 = "",
    numstat: []const u8 = "",
    check: []const u8 = "",
    show: []const u8 = "",
    merge_base: []const u8 = "",
    rev_list: []const u8 = "",
    rev_parse: []const u8 = "",
    /// The status git does not end within its time limit.
    status_timed_out: bool = false,
    launches: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    in_flight: u32 = 0,
    max_in_flight: u32 = 0,

    pub const Handle = struct { output: []const u8, timed_out: bool = false };

    pub fn start(git: *FakeGit, arena: Allocator, args: []const []const u8) Allocator.Error!Handle {
        git.count += 1;
        git.in_flight += 1;
        if (git.in_flight > git.max_in_flight) git.max_in_flight = git.in_flight;
        for (args, 0..) |arg, i| {
            if (i > 0) try git.launches.append(arena, ' ');
            try git.launches.appendSlice(arena, arg);
        }
        try git.launches.append(arena, '\n');
        const Sub = enum { status, log, diff, show, @"merge-base", @"rev-list", @"rev-parse" };
        const sub = std.meta.stringToEnum(Sub, args[0]) orelse return .{ .output = "" };
        if (sub == .status and git.status_timed_out) return .{ .output = "", .timed_out = true };
        return .{ .output = switch (sub) {
            .status => git.status,
            .log => git.log,
            .show => git.show,
            .@"merge-base" => git.merge_base,
            .@"rev-list" => git.rev_list,
            .@"rev-parse" => git.rev_parse,
            .diff => for (args) |arg| {
                if (std.mem.eql(u8, arg, "--check")) break git.check;
            } else git.numstat,
        } };
    }

    pub fn wait(git: *FakeGit, arena: Allocator, h: *Handle) Allocator.Error!git_run.Result {
        _ = arena;
        git.in_flight -= 1;
        if (h.timed_out) return .{ .end = .timed_out };
        return .{ .output = h.output, .success = true, .code = 0, .end = .exited };
    }
};

test "git state: a git status past its time limit says so, not that there is no repository" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git: FakeGit = .{ .status_timed_out = true };
    const answer = try state(FakeGit, &git, arena, "/repo", .{});
    try std.testing.expectEqualStrings(
        "git status did not end within 10 s in /repo (the machine may be busy): " ++
            "no state was read. Run git{} again.",
        answer.refused,
    );
    try std.testing.expectEqual(@as(u32, 0), git.in_flight);
}

test "git state: show starts one git show with no textconv and numbers the lines from `from`" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git: FakeGit = .{ .show = "a\r\nb\nc\n" };
    const spec = (try show_spec(arena, ":src/a.txt")).spec;
    const answer = try show(FakeGit, &git, arena, ":src/a.txt", spec, 2);
    try std.testing.expectEqualStrings(
        "show --no-color --no-textconv HEAD:src/a.txt\n",
        git.launches.items,
    );
    try std.testing.expectEqual(@as(u32, 1), git.count);
    const text = "HEAD:src/a.txt lines 2-3 of 3\n     2\tb\n     3\tc";
    try std.testing.expectEqualStrings(text, answer.report.text);
    try std.testing.expectEqualStrings(
        "{\"show\":{\"rev\":\"HEAD\",\"path\":\"src/a.txt\",\"line\":2,\"last\":3,\"total\":3}," ++
            "\"text\":\"HEAD:src/a.txt lines 2-3 of 3\\n     2\\tb\\n     3\\tc\"}",
        answer.report.json,
    );
}

test "git state: a show spec with no path or an option-like ref is refused before git runs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "show \"HEAD\": give REV:PATH, as in show=\"HEAD~1:src/a.odin\"",
        (try show_spec(arena, "HEAD")).refused,
    );
    try std.testing.expectEqualStrings(
        "show \"HEAD:\": give REV:PATH, as in show=\"HEAD~1:src/a.odin\"",
        (try show_spec(arena, "HEAD:")).refused,
    );
    try std.testing.expectEqualStrings("bad ref \"-x\"", (try show_spec(arena, "-x:a")).refused);
}

test "git state: plain form runs status first and diffs only on tracked changes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git: FakeGit = .{
        .status = "# branch.oid a6aaaaa0000000000000000000000000000000000\n" ++
            "# branch.head main\n" ++
            "1 .M N... 100644 100644 100644 1111111 1111111 d1/f1.txt\n" ++
            "? new1.txt\n? d4/new2.txt\n",
        .log = "\x01a6aaaaa\tcommit 6\n\x01a5\tcommit 5\n\x01a4\tcommit 4\n" ++
            "\x01a3\tcommit 3\n\x01a2\tcommit 2\n\x01a1\tcommit 1\n",
        .numstat = "1\t0\td1/f1.txt\n",
    };
    const answer = try state(FakeGit, &git, arena, "/repo", .{});
    try std.testing.expectEqualStrings(
        "log --no-color -n6 --format=%x01%h%x09%s --\n" ++
            "status --porcelain=v2 --branch --untracked-files=normal --\n" ++
            "diff --no-color --no-ext-diff --no-textconv --numstat HEAD --\n" ++
            "diff --no-color --no-ext-diff --no-textconv --check HEAD --\n",
        git.launches.items,
    );
    try std.testing.expectEqual(@as(u32, 4), git.count);
    try std.testing.expectEqualStrings(
        "main @ a6aaaaa\n" ++
            "status: 3: M d1/f1.txt, ?? new1.txt, ?? d4/new2.txt\n" ++
            "shown: 5 newest (log=10 shows more)\n" ++
            "commits[5]{hash,subject}:\n" ++
            "  a6aaaaa,commit 6\n  a5,commit 5\n  a4,commit 4\n  a3,commit 3\n  a2,commit 2\n" ++
            "diff (uncommitted): 1 file, +1 -0: d1/f1.txt +1 -0 " ++
            "(and 2 untracked, not in the diff)\n" ++
            "check: clean",
        answer.report.text,
    );
}

test "git state: paths, log and the HEAD lookup skip redundant diffs when status is clean" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git: FakeGit = .{
        .status = "# branch.oid b000000000000000000000000000000000000000\n# branch.head main\n",
        .log = "\x01a1\tcommit 1\n",
    };
    _ = try state(FakeGit, &git, arena, "/repo", .{ .paths = &.{ "d1", "" }, .log = 10 });
    try std.testing.expectEqualStrings(
        "log --no-color -n11 --format=%x01%h%x09%s -- d1\n" ++
            "status --porcelain=v2 --branch --untracked-files=normal -- d1\n" ++
            "rev-parse --short HEAD\n",
        git.launches.items,
    );
    try std.testing.expectEqual(@as(u32, 3), git.count);
}

test "git state: an option-like ref is refused before any launch; paths go after --" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refs = [_]StateOptions{
        .{ .base = "-o" },
        .{ .rev = "--output=x" },
        .{ .range = "--output=x..HEAD" },
        .{ .range = "HEAD..--output=x" },
    };
    const texts = [_][]const u8{
        "bad ref \"-o\"", "bad ref \"--output=x\"", "bad ref \"--output=x\"", "bad ref \"--output=x\"",
    };
    for (refs, texts) |o, want| {
        var git: FakeGit = .{};
        const answer = try state(FakeGit, &git, arena, "/repo", o);
        try std.testing.expectEqualStrings(want, answer.refused);
        try std.testing.expectEqual(@as(u32, 0), git.count);
    }
    var git: FakeGit = .{ .status = "# branch.oid (initial)\n# branch.head main\n" };
    _ = try state(FakeGit, &git, arena, "/repo", .{ .paths = &.{"--output=x"} });
    var lines = std.mem.splitScalar(u8, git.launches.items, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.endsWith(u8, line, " -- --output=x"));
    }
}

test "git_report: base, range, and rev overlap git subprocesses and drain all handles" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // base mode starts status, merge-base, and rev-list concurrently (>= 3 in flight).
    var base_git: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n# branch.head feat\n",
        .merge_base = "b000000\n",
        .rev_list = "2\t3\n",
        .log = "\x01a111111\tfeat commit\n",
        .numstat = "4\t1\tsrc/a.zig\n",
    };
    const base_ans = try state(FakeGit, &base_git, arena, "/repo", .{ .base = "main" });
    try std.testing.expect(base_ans == .report);
    try std.testing.expect(base_git.max_in_flight >= 3);
    try std.testing.expectEqual(@as(u32, 0), base_git.in_flight);
    try std.testing.expect(
        std.mem.find(u8, base_ans.report.text, "base main (fork b000000): 3 ahead, 2 behind") !=
            null,
    );

    // range ... mode starts status, rev-parse x2, merge-base, and rev-list concurrently (>= 5).
    var range_git: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n# branch.head feat\n",
        .rev_parse = "c222222\n",
        .merge_base = "b000000\n",
        .rev_list = "1\t2\n",
        .log = "\x01a111111\trange commit\n",
    };
    const range_ans = try state(FakeGit, &range_git, arena, "/repo", .{ .range = "main...HEAD" });
    try std.testing.expect(range_ans == .report);
    try std.testing.expect(range_git.max_in_flight >= 5);
    try std.testing.expectEqual(@as(u32, 0), range_git.in_flight);

    // rev mode starts status + rev-parse concurrently, then log + parent rev-parse concurrently.
    var rev_git: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n# branch.head feat\n",
        .rev_parse = "deadbeef\n",
        .log = "deadbee Author 2026-12-08\n\nFix bug\n",
    };
    const rev_ans = try state(FakeGit, &rev_git, arena, "/repo", .{ .rev = "deadbeef" });
    try std.testing.expect(rev_ans == .report);
    try std.testing.expect(rev_git.max_in_flight >= 2);
    try std.testing.expectEqual(@as(u32, 0), rev_git.in_flight);
}

test "git state: staged-only unstaged changes and untracked-only skip diffs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var unstaged_only: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n" ++
            "# branch.head main\n" ++
            "1 .M N... 100644 100644 100644 1111111 1111111 src/a.zig\n",
        .log = "\x01a111111\tcommit 1\n",
    };
    const staged_ans = try state(FakeGit, &unstaged_only, arena, "/repo", .{ .staged = true });
    try std.testing.expect(staged_ans == .report);
    try std.testing.expect(std.mem.find(u8, unstaged_only.launches.items, "diff ") == null);
    try std.testing.expectEqual(@as(u32, 0), unstaged_only.in_flight);

    var untracked_only: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n" ++
            "# branch.head main\n" ++
            "? new.txt\n",
        .log = "\x01a111111\tcommit 1\n",
    };
    const untracked_ans = try state(FakeGit, &untracked_only, arena, "/repo", .{});
    try std.testing.expect(untracked_ans == .report);
    try std.testing.expect(std.mem.find(u8, untracked_only.launches.items, "diff ") == null);
    try std.testing.expectEqual(@as(u32, 0), untracked_only.in_flight);
}

test "git_report: non-plain hunks skip full diff when patch is empty and keep main args" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const LineFinder = @import("../scout/line_finder.zig").LineFinder;
    var lf: LineFinder = .{};

    // Empty patch in range mode: -U2147483647 must not run.
    var empty_range: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n# branch.head feat\n",
        .rev_parse = "c222222\n",
        .merge_base = "b000000\n",
        .rev_list = "0\t0\n",
        .log = "",
        .numstat = "",
    };
    const empty_ans = try state(FakeGit, &empty_range, arena, "/repo", .{
        .range = "main...HEAD",
        .hunks = true,
        .finder = lf.finder(),
    });
    try std.testing.expect(empty_ans == .report);
    try std.testing.expect(std.mem.find(u8, empty_range.launches.items, "-U2147483647") == null);
    try std.testing.expectEqual(@as(u32, 0), empty_range.in_flight);

    // Non-empty patch in range mode: -U2147483647 runs after numstat+patch.
    var nonempty_range: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n# branch.head feat\n",
        .rev_parse = "c222222\n",
        .merge_base = "b000000\n",
        .rev_list = "0\t1\n",
        .log = "\x01a111111\tfeat commit\n",
        .numstat = "1\t0\ta.zig\n\ndiff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n" ++
            "@@ -1,1 +1,2 @@\n const x = 1;\n+const y = 2;\n",
    };
    const nonempty_ans = try state(FakeGit, &nonempty_range, arena, "/repo", .{
        .range = "main...HEAD",
        .hunks = true,
        .finder = lf.finder(),
    });
    try std.testing.expect(nonempty_ans == .report);
    try std.testing.expect(
        std.mem.find(u8, nonempty_range.launches.items, "-U2147483647") != null,
    );
    try std.testing.expectEqual(@as(u32, 0), nonempty_range.in_flight);

    // Plain staged hunks: full diff keeps main args (no --cached added to -U2147483647).
    var staged_hunks: FakeGit = .{
        .status = "# branch.oid a111111000000000000000000000000000000000\n" ++
            "# branch.head main\n" ++
            "1 M. N... 100644 100644 100644 1111111 2222222 a.zig\n",
        .log = "\x01a111111\tcommit 1\n",
        .numstat = "1\t0\ta.zig\n\ndiff --git a/a.zig b/a.zig\n--- a/a.zig\n+++ b/a.zig\n" ++
            "@@ -1,1 +1,2 @@\n const x = 1;\n+const y = 2;\n",
    };
    const staged_ans = try state(FakeGit, &staged_hunks, arena, "/repo", .{
        .staged = true,
        .hunks = true,
        .finder = lf.finder(),
    });
    try std.testing.expect(staged_ans == .report);
    try std.testing.expect(
        std.mem.find(u8, staged_hunks.launches.items, "-U2147483647 HEAD --") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, staged_hunks.launches.items, "-U2147483647 --cached") == null,
    );
    try std.testing.expectEqual(@as(u32, 0), staged_hunks.in_flight);
}
