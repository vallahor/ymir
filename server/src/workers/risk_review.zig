//! The risk review of a worker's result. At done{}, with the setting `review_risky` on, the
//! worker classifies the diff of its checkout since the fork point (`classify`, `reasons`). A
//! risky diff puts a pending review on its run. The scheduler's notice hook (`hook`) then holds
//! the run's end notice; the host's `step` starts a read-only reviewer on the review model and
//! releases the notice with the verdict, or with "review failed: <why>" when the reviewer fails
//! or the review's timeout passes. A failure never holds the end longer than the timeout.
//! A verdict covers one head: when the checkout's HEAD moved while the reviewer ran, the next
//! round reviews the new head, at most `ROUNDS_MAX` rounds; the notice names the reviewed head.
//! The host reads the head with git off its loop (`HeadReads`, on the host's pool): a slow git
//! holds only its own review, never the loop's replies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const run_module = @import("run.zig");
const scheduler_module = @import("scheduler.zig");
const prep_module = @import("prep.zig");
const Token = @import("../loop/loop.zig").Token;

const Run = run_module.Run;
const Scheduler = scheduler_module;

/// Changed lines (added and removed) over this: a large diff.
pub const LINES_MAX: u32 = 400;
/// Changed files over this: a large diff.
pub const FILES_MAX: u32 = 20;
/// The default of the setting `review_timeout`, in minutes.
pub const TIMEOUT_MINUTES_DEFAULT: u32 = 15;
/// Bytes of the reviewer's answer kept as the verdict.
pub const VERDICT_MAX = 6000;
/// Bytes of `git diff --stat` kept: the last ones, where the summary line is.
pub const STAT_MAX = 4000;
/// Bytes of the worker's report line and summary given to the reviewer.
pub const REPORT_MAX = 2000;
/// Lines read of each git list.
const DIFF_LINES_MAX = 10_000;
/// Paths shown per reason kind; the rest are counted.
const SHOWN_MAX = 3;
const GIT_OUTPUT_MAX = 1 << 20;
const GIT_TIMEOUT_MS = 10_000;
const GIT_ARGS_MAX = 8;
/// Review rounds of one report: a head that moved during a round starts the next one.
pub const ROUNDS_MAX: u32 = 3;
/// Head reads at once of one project's held reviews; more reviews wait for a free read.
pub const HEAD_READS_MAX = 4;
/// Bytes of a git object name: a SHA-256 name has 64 hex digits.
const HEAD_MAX = 64;

/// The text a parent's wait{} gets while the review of a done run runs.
pub const HELD = "Its work is done; its risk review is running. The end comes with the verdict " ++
    "as a message: wait for it before you merge.";

/// One changed file of a diff: its path (a rename's "a => b" text as git gives it), its line
/// counts and whether the diff deletes it.
pub const DiffFile = struct {
    path: []const u8,
    added: u32 = 0,
    removed: u32 = 0,
    deleted: bool = false,
};

/// The review settings of the layers (`review_risky`, `review_model`, `review_timeout`).
pub const Settings = struct {
    on: bool = false,
    /// Empty: unset; the worker picks the reviewer's model (`reviewer_model`).
    model: []const u8 = "",
    timeout_ms: i64 = @as(i64, TIMEOUT_MINUTES_DEFAULT) * 60_000,
};

/// A run's risk review (`Run.risk_review`, JSON). Its state is `Run.risk_review_state`.
pub const Review = struct {
    reasons: []const []const u8 = &.{},
    /// `git diff --stat` against `fork`, its last `STAT_MAX` bytes.
    stat: []const u8 = "",
    /// The fork point the diff is taken from.
    fork: []const u8 = "",
    /// The checkout's HEAD that the current round reviews: the range is fork..head.
    head: []const u8 = "",
    model: []const u8 = "",
    /// `model` is the worker's own model: its provider lists no other.
    same_model: bool = false,
    /// The review round, from 1.
    round: u32 = 1,
    /// The checkout's HEAD after the last round, when it moved past `head`; empty: it did not.
    moved: []const u8 = "",
    timeout_ms: i64 = 0,
    /// The worker's report line and summary.
    report: []const u8 = "",
    /// The reviewer run; empty before its start.
    run: []const u8 = "",
    started_ms: i64 = 0,
    /// The reviewer's answer, or "review failed: <why>".
    verdict: []const u8 = "",

    /// An unknown member is skipped; a bad shape is an error.
    pub fn decode(arena: Allocator, text: []const u8) error{ OutOfMemory, BadReview }!Review {
        return std.json.parseFromSliceLeaky(
            Review,
            arena,
            text,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadReview,
        };
    }

    pub fn encode(review: *const Review, arena: Allocator) error{OutOfMemory}![]u8 {
        return std.json.Stringify.valueAlloc(arena, review.*, .{});
    }
};

/// The files of a diff: `numstat` is `git diff --numstat` ("added\tremoved\tpath"; "-" for a
/// binary file), `deleted` is `git diff --name-only --diff-filter=D` (one path per line). At
/// most `DIFF_LINES_MAX` lines of each are read.
pub fn diff_files_parse(
    arena: Allocator,
    numstat: []const u8,
    deleted: []const u8,
) error{OutOfMemory}![]DiffFile {
    var gone: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, deleted, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count >= DIFF_LINES_MAX) break;
        const path = std.mem.trim(u8, line, " \t\r");
        if (path.len != 0) try gone.put(arena, path, {});
    }
    var out: std.ArrayList(DiffFile) = .empty;
    var rows = std.mem.splitScalar(u8, numstat, '\n');
    count = 0;
    while (rows.next()) |raw| : (count += 1) {
        if (count >= DIFF_LINES_MAX) break;
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\r"), '\t');
        const added = parts.next() orelse continue;
        const removed = parts.next() orelse continue;
        const path = parts.rest();
        if (path.len == 0) continue;
        try out.append(arena, .{
            .path = path,
            .added = std.fmt.parseInt(u32, added, 10) catch 0,
            .removed = std.fmt.parseInt(u32, removed, 10) catch 0,
            .deleted = gone.contains(path),
        });
    }
    return out.items;
}

/// The kinds of risk a path can have, in the order of the reasons.
const Kind = enum {
    security,
    schema,
    settings,
    deleted_test,
    gate,

    fn label(kind: Kind) []const u8 {
        return switch (kind) {
            .security => "security",
            .schema => "schema or migration",
            .settings => "settings",
            .deleted_test => "deleted test",
            .gate => "gate or CI",
        };
    }
};

pub const Limits = struct { lines_max: u32 = LINES_MAX, files_max: u32 = FILES_MAX };

/// Why a diff is risky (none: not risky), one reason per kind with up to 3 of its paths:
/// security (locks, policy, sandbox, secrets, auth, credentials, permissions), schema or
/// migration, settings code, a deleted test, the gate or CI files, and the size (lines,
/// files) over the limits.
pub fn reasons(
    arena: Allocator,
    files: []const DiffFile,
    limits: Limits,
) error{OutOfMemory}![]const []const u8 {
    var hits: std.EnumArray(Kind, std.ArrayList([]const u8)) = .initFill(.empty);
    var lines: u64 = 0;
    for (files) |file| {
        lines += @as(u64, file.added) + file.removed;
        const low = try std.ascii.allocLowerString(arena, file.path);
        if (is_security(low)) try hits.getPtr(.security).append(arena, file.path);
        if (is_schema(low)) try hits.getPtr(.schema).append(arena, file.path);
        if (any_prefix(low, &.{"settings"})) try hits.getPtr(.settings).append(arena, file.path);
        if (file.deleted and is_test(low)) try hits.getPtr(.deleted_test).append(arena, file.path);
        if (is_gate(low)) try hits.getPtr(.gate).append(arena, file.path);
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(Kind)) |kind| {
        const paths = hits.get(kind).items;
        if (paths.len == 0) continue;
        const shown = try std.mem.join(arena, ", ", paths[0..@min(SHOWN_MAX, paths.len)]);
        if (paths.len > SHOWN_MAX) {
            try out.append(arena, try arena.print(
                "{s}: {s} (+{d} more)",
                .{ kind.label(), shown, paths.len - SHOWN_MAX },
            ));
        } else {
            try out.append(arena, try arena.print("{s}: {s}", .{ kind.label(), shown }));
        }
    }
    if (lines > limits.lines_max) try out.append(arena, try arena.print(
        "size: {d} changed lines (over {d})",
        .{ lines, limits.lines_max },
    ));
    if (files.len > limits.files_max) try out.append(arena, try arena.print(
        "size: {d} changed files (over {d})",
        .{ files.len, limits.files_max },
    ));
    return out.items;
}

/// The words of a lower-case path: its runs of letters and digits.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(words: *Words) ?[]const u8 {
        while (words.at < words.text.len and
            !std.ascii.isAlphanumeric(words.text[words.at])) words.at += 1;
        if (words.at == words.text.len) return null;
        const start = words.at;
        while (words.at < words.text.len and
            std.ascii.isAlphanumeric(words.text[words.at])) words.at += 1;
        return words.text[start..words.at];
    }
};

fn any_prefix(low: []const u8, prefixes: []const []const u8) bool {
    var words: Words = .{ .text = low };
    while (words.next()) |word| {
        for (prefixes) |prefix| if (std.mem.startsWith(u8, word, prefix)) return true;
    }
    return false;
}

fn is_security(low: []const u8) bool {
    var words: Words = .{ .text = low };
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "auth") and
            !std.mem.startsWith(u8, word, "author")) return true;
    }
    return any_prefix(
        low,
        &.{ "lock", "polic", "sandbox", "secret", "oauth", "credential", "permission", "keychain" },
    );
}

fn is_schema(low: []const u8) bool {
    if (any_prefix(low, &.{ "schema", "migrat" })) return true;
    var words: Words = .{ .text = low };
    var last: []const u8 = "";
    while (words.next()) |word| last = word;
    return std.mem.eql(u8, last, "sql");
}

const TEST_WORDS = std.StaticStringMap(void).initComptime(.{
    .{"test"},
    .{"tests"},
    .{"testdata"},
    .{"spec"},
    .{"specs"},
});

fn is_test(low: []const u8) bool {
    var words: Words = .{ .text = low };
    while (words.next()) |word| if (TEST_WORDS.has(word)) return true;
    return false;
}

const GATE_DIRS = [_][]const u8{ ".github/", ".circleci/", ".gitlab-ci", ".buildkite/" };
/// The build, test and check files of a project. `build.zig` is the gate of a Zig project.
const GATE_FILES = std.StaticStringMap(void).initComptime(.{
    .{"build.sh"},    .{"test.sh"},  .{"headless_check.sh"}, .{"gate_env.sh"},    .{"xcheck.sh"},
    .{
        "names_check.sh",
    },
    .{"checks.json"}, .{"makefile"}, .{"jenkinsfile"},       .{".gitlab-ci.yml"}, .{"build.zig"},
});

/// The gate and CI: CI configuration folders and files, and the project's build, test and
/// check scripts.
fn is_gate(low: []const u8) bool {
    const path = if (std.mem.startsWith(u8, low, "./")) low[2..] else low;
    for (GATE_DIRS) |dir| if (std.mem.startsWith(u8, path, dir)) return true;
    const base = path[if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0..];
    return GATE_FILES.has(base);
}

/// The review of the checkout `cwd` at done{}; null when the setting is off, `cwd` is no
/// worktree of a repository, a git command fails or the diff gives no reasons. The fork
/// point is the merge base of HEAD and the HEAD of the repository's main checkout; the diff
/// covers the commits and the uncommitted changes of tracked files.
pub fn classify(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    settings: Settings,
    report: []const u8,
) error{OutOfMemory}!?Review {
    if (!settings.on or cwd.len == 0) return null;
    const common = trimmed(try git(
        arena,
        io,
        cwd,
        &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" },
    )) orelse return null;
    const git_dir = try arena.print("--git-dir={s}", .{common});
    const main_head = trimmed(try git(
        arena,
        io,
        cwd,
        &.{ git_dir, "rev-parse", "HEAD" },
    )) orelse return null;
    const fork = trimmed(try git(
        arena,
        io,
        cwd,
        &.{ "merge-base", main_head, "HEAD" },
    )) orelse return null;
    const numstat = (try git(arena, io, cwd, &.{ "diff", "--numstat", fork })) orelse return null;
    const deleted = (try git(
        arena,
        io,
        cwd,
        &.{ "diff", "--name-only", "--diff-filter=D", fork },
    )) orelse "";
    const found = try reasons(arena, try diff_files_parse(arena, numstat, deleted), .{});
    if (found.len == 0) return null;
    const stat = (try git(arena, io, cwd, &.{ "diff", "--stat", fork })) orelse "";
    return .{
        .reasons = found,
        .stat = stat[stat.len - @min(stat.len, STAT_MAX) ..],
        .fork = fork,
        .head = trimmed(try git(arena, io, cwd, &.{ "rev-parse", "HEAD" })) orelse "",
        .model = settings.model,
        .timeout_ms = settings.timeout_ms,
        .report = report[0..cut_len(report, REPORT_MAX)],
    };
}

/// The choice of `reviewer_model`. `same`: the worker's own model.
pub const ModelChoice = struct { model: []const u8, same: bool = false };

/// The reviewer's model when `review_model` is unset: the first model of the worker's
/// provider after the worker's own in `listed` (`provider/id`, the agent's list order, from
/// its start when the worker's model is not listed, wrapping around). When the provider lists
/// no other model, the worker's own. An empty `worker` (no model known) gives empty: the
/// host's default model.
pub fn reviewer_model(worker: []const u8, listed: []const []const u8) ModelChoice {
    if (worker.len == 0) return .{ .model = "" };
    const slash = std.mem.findScalar(u8, worker, '/') orelse return .{
        .model = worker,
        .same = true,
    };
    const provider = worker[0 .. slash + 1];
    var start: usize = 0;
    for (listed, 0..) |name, i| {
        if (!std.mem.eql(u8, name, worker)) continue;
        start = i + 1;
        break;
    }
    for (0..listed.len) |k| {
        const name = listed[(start + k) % listed.len];
        if (std.mem.startsWith(u8, name, provider) and
            !std.mem.eql(u8, name, worker)) return .{ .model = name };
    }
    return .{ .model = worker, .same = true };
}

/// The HEAD of `checkout`; null when there is no checkout or git does not read it.
fn head_now(arena: Allocator, io: Io, checkout: []const u8) error{OutOfMemory}!?[]const u8 {
    if (checkout.len == 0) return null;
    return trimmed(try git(arena, io, checkout, &.{ "rev-parse", "HEAD" }));
}

/// True when `head` is known and differs from the reviewed head `reviewed`.
fn head_moved(reviewed: []const u8, head: ?[]const u8) bool {
    const now = head orelse return false;
    return reviewed.len != 0 and !std.mem.eql(u8, reviewed, now);
}

/// The checkout's HEAD of now, and its diff stat against the fork when the head moved past
/// the reviewed head. Null head: git did not read it; null stat: none was read.
const HeadNow = struct { head: ?[]const u8 = null, stat: ?[]const u8 = null };

/// Moves the review to the head that `read` gives when it moved: the head and the diff stat.
fn head_follow(review: *Review, read: HeadNow) void {
    if (!head_moved(review.head, read.head)) return;
    review.head = read.head.?;
    if (read.stat) |stat| review.stat = stat;
}

/// One head read of a held run. Its fields other than `state` belong to the executor's thread
/// while it runs; `state` changes on the loop thread only.
const HeadRead = struct {
    state: enum { free, running, ready } = .free,
    gpa: Allocator = undefined,
    io: Io = undefined,
    /// The held run.
    index: u32 = 0,
    checkout_buffer: [prep_module.PATH_MAX]u8 = undefined,
    checkout_len: u32 = 0,
    reviewed_buffer: [HEAD_MAX]u8 = undefined,
    reviewed_len: u32 = 0,
    fork_buffer: [HEAD_MAX]u8 = undefined,
    fork_len: u32 = 0,
    /// The result: the head (`head_len` 0: not read) and the last `STAT_MAX` bytes of the stat.
    head_buffer: [HEAD_MAX]u8 = undefined,
    head_len: u32 = 0,
    stat_buffer: [STAT_MAX]u8 = undefined,
    stat_len: u32 = 0,
    stat_read: bool = false,
    /// The host's stop cancelled git: the result is not the head's.
    canceled: bool = false,

    fn checkout(read: *const HeadRead) []const u8 {
        return read.checkout_buffer[0..read.checkout_len];
    }

    fn reviewed(read: *const HeadRead) []const u8 {
        return read.reviewed_buffer[0..read.reviewed_len];
    }

    fn fork(read: *const HeadRead) []const u8 {
        return read.fork_buffer[0..read.fork_len];
    }

    /// The read was made for this checkout and review: the reviewed head and the fork match.
    fn matches(read: *const HeadRead, path: []const u8, review: *const Review) bool {
        return std.mem.eql(u8, read.checkout(), path) and
            std.mem.eql(u8, read.reviewed(), review.head) and
            std.mem.eql(u8, read.fork(), review.fork);
    }
};

/// The git head reads of one project's held reviews, off the loop thread: at most
/// `HEAD_READS_MAX` run at once on the executor. Each read's token comes back to the owner,
/// who calls `finish`; the next `step` takes the result.
pub const HeadReads = struct {
    gpa: Allocator,
    io: Io,
    executor: prep_module.Executor,
    /// Tokens `token_base + slot` come back from the executor.
    token_base: Token,
    reads: [HEAD_READS_MAX]HeadRead = @splat(.{}),

    pub fn init(
        gpa: Allocator,
        io: Io,
        executor: prep_module.Executor,
        token_base: Token,
    ) HeadReads {
        return .{ .gpa = gpa, .io = io, .executor = executor, .token_base = token_base };
    }

    /// A read runs on the executor: its slot must stay until its token comes back.
    pub fn busy(reads: *const HeadReads) bool {
        for (reads.reads) |read| if (read.state == .running) return true;
        return false;
    }

    pub fn owns(reads: *const HeadReads, token: Token) bool {
        return token >= reads.token_base and token < reads.token_base + HEAD_READS_MAX;
    }

    /// On the loop thread, after the executor gave `token` back: the result is ready. False:
    /// the host's stop cancelled the read; its result is dropped and the slot is free.
    pub fn finish(reads: *HeadReads, token: Token) bool {
        assert(reads.owns(token));
        const read = &reads.reads[@intCast(token - reads.token_base)];
        assert(read.state == .running);
        if (read.canceled) {
            read.* = .{};
            return false;
        }
        read.state = .ready;
        return true;
    }

    /// The head of now of held run `index` for `review`, in `arena`; null while its read runs
    /// or waits for a free slot. A missing result starts a read; a result made for another
    /// review is dropped and read again.
    fn take(
        reads: *HeadReads,
        arena: Allocator,
        index: u32,
        checkout: []const u8,
        review: *const Review,
    ) error{OutOfMemory}!?HeadNow {
        // Nothing to read, or texts no git name has: as when git does not read the head.
        if (checkout.len == 0 or checkout.len > prep_module.PATH_MAX) return .{};
        if (review.head.len > HEAD_MAX or review.fork.len > HEAD_MAX) return .{};
        for (&reads.reads) |*read| {
            if (read.state == .free or read.index != index) continue;
            if (read.state == .running) return null;
            defer read.* = .{};
            if (!read.matches(checkout, review)) break;
            const head = read.head_buffer[0..read.head_len];
            const stat = read.stat_buffer[0..read.stat_len];
            return .{
                .head = if (read.head_len == 0) null else try arena.dupe(u8, head),
                .stat = if (read.stat_read) try arena.dupe(u8, stat) else null,
            };
        }
        reads.begin(index, checkout, review);
        return null;
    }

    fn begin(reads: *HeadReads, index: u32, checkout: []const u8, review: *const Review) void {
        const slot: u32 = for (reads.reads, 0..) |read, s| {
            if (read.state == .free) break @intCast(s);
        } else return;
        const read = &reads.reads[slot];
        read.* = .{ .state = .running, .gpa = reads.gpa, .io = reads.io, .index = index };
        read.checkout_len = @intCast(copy_into(&read.checkout_buffer, checkout).len);
        read.reviewed_len = @intCast(copy_into(&read.reviewed_buffer, review.head).len);
        read.fork_len = @intCast(copy_into(&read.fork_buffer, review.fork).len);
        // A full or stopping executor frees the read: the next step tries again.
        reads.executor.submit(.{
            .run = head_read_run,
            .context = read,
            .token = reads.token_base + slot,
        }) catch |err| switch (err) {
            error.QueueFull, error.Stopping => read.* = .{},
        };
    }

    /// Frees the results of runs that are no longer held (released, resumed or cancelled).
    fn drop_stale(reads: *HeadReads, held: []const u32) void {
        for (&reads.reads) |*read| {
            if (read.state != .ready) continue;
            if (std.mem.findScalar(u32, held, read.index) == null) read.* = .{};
        }
    }
};

fn copy_into(buffer: []u8, text: []const u8) []const u8 {
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// Runs on the executor's thread: touches only its read, git and the files.
fn head_read_run(context: *anyopaque) void {
    const read: *HeadRead = @ptrCast(@alignCast(context));
    read.head_len = 0;
    read.stat_len = 0;
    read.stat_read = false;
    read.canceled = false;
    // `git` keeps a stop's cancelation armed: it is seen here once git ended.
    defer read.io.checkCancel() catch |err| switch (err) {
        error.Canceled => read.canceled = true,
    };
    var arena_state: std.heap.ArenaAllocator = .init(read.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = (head_now(arena, read.io, read.checkout()) catch |err| switch (err) {
        error.OutOfMemory => return,
    }) orelse return;
    if (head.len > HEAD_MAX) return;
    read.head_len = @intCast(copy_into(&read.head_buffer, head).len);
    if (!head_moved(read.reviewed(), head) or read.fork_len == 0) return;
    const diff = git(arena, read.io, read.checkout(), &.{ "diff", "--stat", read.fork() });
    const stat = (diff catch |err| switch (err) {
        error.OutOfMemory => return,
    }) orelse return;
    const tail = stat[stat.len - @min(stat.len, STAT_MAX) ..];
    read.stat_len = @intCast(copy_into(&read.stat_buffer, tail).len);
    read.stat_read = true;
}

fn trimmed(text: ?[]const u8) ?[]const u8 {
    const value = std.mem.trim(u8, text orelse return null, " \t\r\n");
    return if (value.len == 0) null else value;
}

/// The output of one git command in `cwd`; null when it fails, does not start or takes too long.
pub fn git(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    var argv: [GIT_ARGS_MAX + 3][]const u8 = undefined;
    assert(args.len <= GIT_ARGS_MAX);
    argv[0..3].* = .{ "git", "-C", cwd };
    @memcpy(argv[3..][0..args.len], args);
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            // Keep the request: the task's next cancelation point sees it too.
            io.recancel();
            return null;
        },
        else => return null,
    };
    return if (result.term.success()) result.stdout else null;
}

/// The length of the first `max` bytes of `text`, cut back to the start of a character.
fn cut_len(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var len = max;
    while (len > 0 and (text[len] & 0xC0) == 0x80) len -= 1;
    return len;
}

/// The reviewer's task: the reasons, the diff stat, the worker's report and how to answer.
pub fn brief(arena: Allocator, worker: []const u8, review: *const Review) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    brief_write(&out.writer, worker, review) catch return error.OutOfMemory;
    return out.written();
}

fn brief_write(
    w: *std.Io.Writer,
    worker: []const u8,
    review: *const Review,
) std.Io.Writer.Error!void {
    try w.print("Risk review of worker {s}'s change: an independent, read-only review before " ++
        "its parent sees the result. Do not edit or write files, do not commit and do not start " ++
        "workers.\n\n", .{worker});
    if (review.round > 1) try w.print("Round {d} of {d}: the worker's head moved after the last " ++
        "review, so this review covers the new head.\n\n", .{ review.round, ROUNDS_MAX });
    try w.writeAll("Why this diff is risky:\n");
    for (review.reasons) |reason| try w.print("- {s}\n", .{reason});
    try w.print(
        "\nDiff stat (git diff --stat {s}, this checkout):\n{s}\n",
        .{ review.fork, std.mem.trim(u8, review.stat, " \t\r\n") },
    );
    const report = std.mem.trim(u8, review.report, " \t\r\n");
    if (report.len != 0) try w.print("\nThe worker's report: {s}\n", .{report});
    try w.writeAll("\nRead the diff (git diff ");
    try w.writeAll(review.fork);
    if (review.head.len != 0) try w.print(" {s}", .{review.head});
    try w.writeAll(": the reviewed range, later commits are not part of it) and the code it " ++
        "touches, first where the reasons point. List each finding as `path:line · severity " ++
        "(high, medium or low) · what is wrong and why`, the most severe first; say \"no " ++
        "findings\" when there are none. End with one line: `Verdict: approve` or " ++
        "`Verdict: changes`. Your final answer is the review: it is attached to the " ++
        "worker's result.");
}

/// The end notice's part of a review: "Risk review (reasons) by model:\nverdict", then,
/// when the head moved after the last round, the line that says to review again.
pub fn notice_text(
    arena: Allocator,
    state: run_module.RiskReview,
    review: *const Review,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    notice_write(&out.writer, state, review) catch return error.OutOfMemory;
    return out.written();
}

fn notice_write(
    w: *std.Io.Writer,
    state: run_module.RiskReview,
    review: *const Review,
) std.Io.Writer.Error!void {
    try w.writeAll("Risk review (");
    for (review.reasons, 0..) |reason, i| {
        if (i > 0) try w.writeAll("; ");
        try w.writeAll(reason);
    }
    try w.writeAll(")");
    if (review.model.len != 0) try w.print(" by {s}", .{review.model});
    if (review.same_model) try w.writeAll(" (the worker's own model: its provider lists no other)");
    if (review.round > 1) try w.print(", round {d} of {d}", .{ review.round, ROUNDS_MAX });
    try w.writeAll(":\n");
    if (review.verdict.len != 0)
        try w.writeAll(review.verdict)
    else
        try w.print("review {t}", .{state});
    if (!moved_after(review)) return;
    try w.print(
        "\nRisk review covers {s}; the branch moved to {s} after it: review again before merging",
        .{ head_short(review.head), head_short(review.moved) },
    );
}

/// The hex digits of a commit in the line that says the branch moved.
const HEAD_SHORT = 8;

fn head_short(head: []const u8) []const u8 {
    return head[0..@min(head.len, HEAD_SHORT)];
}

fn moved_after(review: *const Review) bool {
    return review.head.len != 0 and review.moved.len != 0 and
        !std.mem.eql(u8, review.head, review.moved);
}

/// True when the branch of `run` moved after its finished review: the parent must review
/// again before it merges.
pub fn moved_of(arena: Allocator, run: *const Run) error{OutOfMemory}!bool {
    switch (run.risk_review_state) {
        .none, .pending, .running => return false,
        .done, .failed => {},
    }
    const review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => return false,
    };
    return moved_after(&review);
}

/// What the parent merges of `run`: its reviewed head when a done review has one, else its
/// branch.
pub fn merge_text(arena: Allocator, run: *const Run) error{OutOfMemory}![]const u8 {
    const branch = try arena.print("its branch {s}", .{run.wt_branch});
    if (run.risk_review_state != .done) return branch;
    const review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => return branch,
    };
    if (review.head.len == 0) return branch;
    return arena.print(
        "its reviewed head {s} (branch {s}; a later commit is not reviewed)",
        .{ review.head, run.wt_branch },
    );
}

/// The review part of the end notice of `run`; empty when it has no finished review.
pub fn notice_of(arena: Allocator, run: *const Run) error{OutOfMemory}![]const u8 {
    switch (run.risk_review_state) {
        .none, .pending, .running => return "",
        .done, .failed => {},
    }
    const review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => return "Risk review: its record did not read",
    };
    return notice_text(arena, run.risk_review_state, &review);
}

/// The reviewer's answer as a verdict: trimmed, cut at `VERDICT_MAX` bytes with "..." at a
/// character boundary.
pub fn verdict_clip(arena: Allocator, answer: []const u8) error{OutOfMemory}![]const u8 {
    const text = std.mem.trim(u8, answer, " \t\r\n");
    if (text.len <= VERDICT_MAX) return text;
    return arena.print("{s}...", .{text[0..cut_len(text, VERDICT_MAX - 3)]});
}

/// A risk reviewer: a reviewer run whose target is its parent. Its end mail is its parent's
/// verdict, not news.
pub fn is_reviewer(run: *const Run) bool {
    return run.agent == .reviewer and run.of.len != 0 and std.mem.eql(u8, run.of, run.parent);
}

var hook_context: u8 = 0;

/// The scheduler's notice hook: a done run whose review is pending or running is held.
pub fn hook() scheduler_module.NoticeHook {
    return .{ .context = &hook_context, .decide_fn = decide };
}

fn decide(_: *anyopaque, run: *const Run) scheduler_module.NoticeHook.Decision {
    if (run.state != .done) return .send;
    return switch (run.risk_review_state) {
        .pending, .running => .hold,
        .none, .done, .failed => .send,
    };
}

/// What one step does with a held review.
const Outcome = union(enum) {
    wait,
    started: []const u8,
    done: []const u8,
    failed: []const u8,
};

/// Moves each held review on (on the host's loop, after the requests): a pending one starts
/// its reviewer on the checkout's HEAD of now; a running one takes the reviewer's answer, its
/// failure or the timeout, and the notice goes with the verdict. An answer whose head moved
/// meanwhile starts the next round instead, up to `ROUNDS_MAX`. A notice held with no review
/// to wait for goes at once. The head comes from `reads`: a review whose read runs waits for
/// a later step, and the loop never waits for git.
pub fn step(scheduler: *Scheduler, reads: *HeadReads) void {
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    reads.drop_stale(scheduler.held.items);
    // From the end: a release removes its own item only, and a start appends no held item.
    var i: usize = scheduler.held.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= scheduler.held.items.len) continue;
        _ = arena_state.reset(.retain_capacity);
        const index = scheduler.held.items[i];
        step_one(scheduler, arena_state.allocator(), reads, index) catch |err| {
            std.log.warn(
                "workers: the risk review of run {s} did not move on: {t}",
                .{ scheduler.actor.get(index).id, err },
            );
        };
    }
}

fn step_one(
    scheduler: *Scheduler,
    arena: Allocator,
    reads: *HeadReads,
    index: u32,
) Scheduler.Error!void {
    const now = scheduler.clock.wall_ms();
    const run = scheduler.actor.get(index);
    if (run.state != .done) {
        // Resumed while held: its next end gives the notice.
        for (scheduler.held.items, 0..) |held, i| {
            if (held != index) continue;
            _ = scheduler.held.orderedRemove(i);
            break;
        }
        return;
    }
    const state = run.risk_review_state;
    switch (state) {
        .none, .done, .failed => {
            _ = try scheduler.release(index);
            return;
        },
        .pending, .running => {},
    }
    // `run` may move once a reviewer starts.
    const checkout = try arena.dupe(u8, if (run.wt_path.len != 0) run.wt_path else run.cwd);
    var review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => Review{},
    };
    const outcome: Outcome = if (review.reasons.len == 0)
        .{ .failed = "its record did not read" }
    else if (state == .pending) pending: {
        const read = (try reads.take(arena, index, checkout, &review)) orelse return;
        head_follow(&review, read);
        break :pending try start_reviewer(scheduler, arena, index, &review);
    } else try check_reviewer(scheduler, arena, &review, now);
    switch (outcome) {
        .wait => return,
        .started => |id| {
            review.run = id;
            review.started_ms = now;
            try save(scheduler, arena, index, &review, .running);
        },
        .done => |verdict| {
            const read = (try reads.take(arena, index, checkout, &review)) orelse return;
            review.verdict = verdict;
            if (head_moved(review.head, read.head)) {
                if (review.round < ROUNDS_MAX) {
                    // The verdict covers an older head: the next step starts the next round.
                    review.round += 1;
                    review.run = "";
                    review.verdict = "";
                    head_follow(&review, read);
                    try save(scheduler, arena, index, &review, .pending);
                    return;
                }
                review.moved = read.head.?;
            }
            try save(scheduler, arena, index, &review, .done);
            _ = try scheduler.release(index);
        },
        .failed => |why| {
            review.verdict = try arena.print("review failed: {s}", .{why});
            try save(scheduler, arena, index, &review, .failed);
            _ = try scheduler.release(index);
        },
    }
}

/// Starts the reviewer: a read-only child of the run in its checkout, on the review's model,
/// never restarted.
fn start_reviewer(
    scheduler: *Scheduler,
    arena: Allocator,
    index: u32,
    review: *const Review,
) Scheduler.Error!Outcome {
    const run = scheduler.actor.get(index);
    var hasher: std.hash.Wyhash = .init(@bitCast(scheduler.clock.wall_ms()));
    hasher.update(run.id);
    hasher.update(std.mem.asBytes(&run.attempts));
    // Each round's reviewer is a new run, also within one millisecond.
    hasher.update(std.mem.asBytes(&review.round));
    var id_buffer: [19]u8 = undefined;
    const id = try arena.dupe(u8, run_module.new_id(&id_buffer, hasher.final()));
    const draft: Run = .{
        .id = id,
        .parent = run.id,
        .cwd = if (run.wt_path.len != 0) run.wt_path else run.cwd,
        .task = try brief(arena, run.id, review),
        .agent = .reviewer,
        .model = review.model,
        .policy = run.policy,
        .security = .read_only,
        .restart = .temporary,
        .of = run.id,
    };
    // `run` may move from here: the start appends an entry.
    _ = scheduler.start(try draft.clone(scheduler.gpa)) catch |err| switch (err) {
        error.LimitRefused => return .{ .failed = try arena.print(
            "a limit refused the reviewer: {s}",
            .{scheduler.refused()},
        ) },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try arena.print("the reviewer did not start: {t}", .{err}) },
    };
    return .{ .started = id };
}

/// The reviewer's answer, its end without one, or the timeout (the reviewer is cancelled).
/// A cancel of a done run whose end notice a review holds: its reviewer stops, and the notice
/// goes at once with "review failed: cancelled". False: the run's notice is not held.
pub fn cancel(scheduler: *Scheduler, arena: Allocator, index: u32) Scheduler.Error!bool {
    const run = scheduler.actor.get(index);
    if (run.state != .done) return false;
    switch (run.risk_review_state) {
        .pending, .running => {},
        .none, .done, .failed => return false,
    }
    if (std.mem.findScalar(u32, scheduler.held.items, index) == null) return false;
    var review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => Review{},
    };
    if (review.run.len != 0) {
        if (scheduler.actor.find(review.run)) |reviewer|
            try scheduler.send(.{ .cancel = .{ .run = reviewer } });
    }
    review.verdict = "review failed: cancelled";
    try save(scheduler, arena, index, &review, .failed);
    return scheduler.release(index);
}

fn check_reviewer(
    scheduler: *Scheduler,
    arena: Allocator,
    review: *const Review,
    now: i64,
) Scheduler.Error!Outcome {
    const reviewer = scheduler.actor.find(review.run) orelse
        return .{ .failed = "its run is gone" };
    const run = scheduler.actor.get(reviewer);
    if (run.state == .done) {
        const answer = (try scheduler.answer_read(arena, reviewer)) orelse "";
        const verdict = try verdict_clip(arena, answer);
        if (verdict.len == 0) return .{ .failed = "the reviewer gave no answer" };
        return .{ .done = verdict };
    }
    if (run.state.terminal()) {
        if (run.@"error".len == 0)
            return .{ .failed = try arena.print("the reviewer ended ({t})", .{run.state}) };
        return .{ .failed = try arena.print(
            "the reviewer ended ({t}): {s}",
            .{ run.state, run.@"error" },
        ) };
    }
    if (review.timeout_ms > 0 and now - review.started_ms >= review.timeout_ms) {
        try scheduler.send(.{ .cancel = .{ .run = reviewer } });
        return .{ .failed = try arena.print(
            "timed out after {d} min",
            .{@divTrunc(review.timeout_ms, 60_000)},
        ) };
    }
    return .wait;
}

/// Puts the review on the run and writes its row. A failed write is written again on a later
/// tick; the step goes on.
fn save(
    scheduler: *Scheduler,
    arena: Allocator,
    index: u32,
    review: *const Review,
    state: run_module.RiskReview,
) Scheduler.Error!void {
    const run = scheduler.actor.get(index);
    try run.set(scheduler.gpa, "risk_review", try review.encode(arena));
    run.risk_review_state = state;
    scheduler.persist(index) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `persist` logged it and marked the run unsaved.
        else => {},
    };
}

const testing = std.testing;
const db_module = @import("db.zig");
const requests = @import("requests.zig");
const clock_module = @import("../clock.zig");
const Pool = @import("../loop/pool.zig");

fn has_reason(found: []const []const u8, prefix: []const u8) bool {
    for (found) |reason| if (std.mem.startsWith(u8, reason, prefix)) return true;
    return false;
}

test "risk review: a safe diff gives no reasons; each risky path gives its kind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const safe = [_]DiffFile{
        .{ .path = "src/gui/app_panel.zig", .added = 10, .removed = 2 },
        .{ .path = "docs/ui.md", .added = 3 },
        .{ .path = "src/clock/block_author.zig", .added = 1 },
        .{ .path = "src/x/x_test.zig", .added = 5 },
    };
    try testing.expectEqual(0, (try reasons(arena, &safe, .{})).len);
    const cases = [_]struct { file: DiffFile, reason: []const u8 }{
        .{ .file = .{
            .path = "src/agent/locks_shell.zig",
            .added = 1,
        }, .reason = "security: src/agent/locks_shell.zig" },
        .{ .file = .{ .path = "src/agent/policy.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{
            .path = "src/agent/sandbox_policy.zig",
            .added = 1,
        }, .reason = "security: " },
        .{ .file = .{ .path = "src/agent/secret_grant.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/llm/oauth_refresh.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/auth/login.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/store/credentials.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/x/permissions.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{
            .path = "src/store/schema.zig",
            .added = 1,
        }, .reason = "schema or migration: " },
        .{ .file = .{
            .path = "src/store/migrate_v3.zig",
            .added = 1,
        }, .reason = "schema or migration: " },
        .{ .file = .{ .path = "db/0001_init.sql", .added = 1 }, .reason = "schema or migration: " },
        .{ .file = .{
            .path = "src/settings_layers/files.zig",
            .added = 1,
        }, .reason = "settings: " },
        .{
            .file = .{ .path = "src/x/x_test.zig", .removed = 40, .deleted = true },
            .reason = "deleted test: src/x/x_test.zig",
        },
        .{
            .file = .{ .path = "tests/old.py", .removed = 4, .deleted = true },
            .reason = "deleted test: ",
        },
        .{ .file = .{ .path = "build.sh", .added = 1 }, .reason = "gate or CI: build.sh" },
        .{ .file = .{ .path = "tools/headless_check.sh", .added = 1 }, .reason = "gate or CI: " },
        .{ .file = .{ .path = ".github/workflows/ci.yml", .added = 1 }, .reason = "gate or CI: " },
        .{ .file = .{ .path = ".ymir/checks.json", .added = 1 }, .reason = "gate or CI: " },
        .{ .file = .{ .path = "build.zig", .added = 1 }, .reason = "gate or CI: build.zig" },
    };
    for (cases) |case| {
        const found = try reasons(arena, &.{case.file}, .{});
        testing.expectEqual(1, found.len) catch |err| {
            std.debug.print("{s}: {d} reasons\n", .{ case.file.path, found.len });
            return err;
        };
        try testing.expectStringStartsWith(found[0], case.reason);
    }
    // A test file that only changes is no reason.
    try testing.expectEqual(0, (try reasons(
        arena,
        &.{.{ .path = "src/x/x_test.zig", .added = 9, .removed = 9 }},
        .{},
    )).len);
}

test "risk review: size over the line and file limits; more than 3 paths of one kind are counted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big = try reasons(arena, &.{.{ .path = "src/a.zig", .added = 300, .removed = 101 }}, .{});
    try testing.expectEqual(1, big.len);
    try testing.expectEqualStrings("size: 401 changed lines (over 400)", big[0]);
    try testing.expectEqual(
        0,
        (try reasons(arena, &.{.{ .path = "src/a.zig", .added = 300, .removed = 100 }}, .{})).len,
    );
    const many: [21]DiffFile = @splat(.{ .path = "src/a.zig", .added = 1 });
    try testing.expect(has_reason(
        try reasons(arena, &many, .{}),
        "size: 21 changed files (over 20)",
    ));
    try testing.expectEqual(0, (try reasons(arena, many[0..20], .{})).len);
    try testing.expect(has_reason(
        try reasons(arena, &.{.{ .path = "src/a.zig", .added = 5 }}, .{ .lines_max = 4 }),
        "size: 5 changed lines",
    ));
    const locks = [_]DiffFile{
        .{ .path = "a/lock1" },
        .{ .path = "a/lock2" },
        .{ .path = "a/lock3" },
        .{ .path = "a/lock4" },
    };
    const found = try reasons(arena, &locks, .{});
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("security: a/lock1, a/lock2, a/lock3 (+1 more)", found[0]);
}

test "risk review: numstat and the deleted list parse; a deleted test is a reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try diff_files_parse(
        arena,
        "3\t1\tsrc/a.zig\n-\t-\timg.png\n0\t12\tsrc/a_test.zig\r\nbad line\n",
        "src/a_test.zig\n",
    );
    try testing.expectEqual(3, files.len);
    try testing.expectEqualDeep(
        DiffFile{ .path = "src/a.zig", .added = 3, .removed = 1 },
        files[0],
    );
    try testing.expectEqualDeep(DiffFile{ .path = "img.png" }, files[1]);
    try testing.expectEqualDeep(
        DiffFile{ .path = "src/a_test.zig", .removed = 12, .deleted = true },
        files[2],
    );
    try testing.expect(has_reason(try reasons(arena, files, .{}), "deleted test: src/a_test.zig"));
}

test "risk review: the brief names the reviewed range fork..head, or the fork alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var review: Review = .{
        .reasons = &.{"security: src/locks.zig"},
        .fork = "abc123",
        .head = "def456",
        .report = "pass: 2 checks",
    };
    const text = try brief(arena, "w1", &review);
    try testing.expect(std.mem.find(u8, text, "git diff abc123 def456:") != null);
    try testing.expect(std.mem.find(u8, text, "- security: src/locks.zig\n") != null);
    try testing.expect(std.mem.find(u8, text, "The worker's report: pass: 2 checks") != null);
    try testing.expect(std.mem.find(u8, text, "Do not edit or write files") != null);
    review.head = "";
    try testing.expect(std.mem.find(
        u8,
        try brief(arena, "w1", &review),
        "git diff abc123:",
    ) != null);
}

test "risk review: the verdict is trimmed and cut at 6000 bytes on a character" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "Verdict: approve",
        try verdict_clip(arena, "  Verdict: approve \n"),
    );
    // Two-byte characters across the cut: the cut moves back to a character's start.
    var long: [VERDICT_MAX + 10]u8 = undefined;
    for (0..long.len / 2) |i| long[2 * i ..][0..2].* = "é".*;
    const clipped = try verdict_clip(arena, &long);
    try testing.expect(clipped.len <= VERDICT_MAX);
    try testing.expectStringEndsWith(clipped, "...");
    try testing.expect(std.unicode.utf8ValidateSlice(clipped));
}

fn git_test(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0..7].* = .{ "git", "-C", cwd, "-c", "user.email=t@t", "-c", "user.name=t" };
    @memcpy(argv[7..][0..args.len], args);
    const result = try std.process.run(testing.allocator, io, .{ .argv = argv[0 .. 7 + args.len] });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

test "risk review: classify reads a worktree's diff since the main checkout's HEAD; off or safe gives none" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try git_test(io, root, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.md", .data = "a\n" });
    try git_test(io, root, &.{ "add", "readme.md" });
    try git_test(io, root, &.{ "commit", "-q", "-m", "init" });
    const tree = try std.fs.path.join(arena, &.{ root, "wt" });
    try git_test(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/w", tree, "HEAD" });
    const on: Settings = .{ .on = true, .model = "other", .timeout_ms = 60_000 };
    // No change yet: no reasons.
    try testing.expectEqual(null, try classify(arena, io, tree, on, "pass"));
    try tmp.dir.createDirPath(io, "wt/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/src/policy.zig", .data = "const x = 1;\n" });
    try git_test(io, tree, &.{ "add", "src/policy.zig" });
    try git_test(io, tree, &.{ "commit", "-q", "-m", "policy" });
    // An uncommitted change of a tracked file counts too.
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/readme.md", .data = "b\n" });
    try testing.expectEqual(null, try classify(arena, io, tree, .{}, "pass"));
    const review = (try classify(
        arena,
        io,
        tree,
        on,
        "pass: 1 check",
    )) orelse return error.NoReview;
    try testing.expectEqual(1, review.reasons.len);
    try testing.expectEqualStrings("security: src/policy.zig", review.reasons[0]);
    try testing.expectEqual(40, review.fork.len);
    try testing.expectEqual(40, review.head.len);
    try testing.expect(!std.mem.eql(u8, review.fork, review.head));
    try testing.expect(std.mem.find(u8, review.stat, "readme.md") != null);
    try testing.expectEqualStrings("other", review.model);
    try testing.expectEqual(60_000, review.timeout_ms);
    try testing.expectEqualStrings("pass: 1 check", review.report);
}

const Fake = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

fn test_run(id: []const u8, parent: []const u8) !Run {
    var run: Run = .{ .report = .pass };
    errdefer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", parent);
    try run.set(testing.allocator, "task", "work");
    return run;
}

fn test_scheduler(t: *db_module.TestDb, clock: clock_module.Clock, context: *u8) Scheduler {
    return .init(testing.allocator, t.db, clock, .{
        .runners = .{ .context = context, .vtable = &.{ .spawn = Fake.spawn, .kill = Fake.kill } },
        .preparer = .{ .context = context, .begin_fn = Fake.begin },
        .notice = hook(),
    });
}

/// Writes the report request of a worker's done{} with a risky review and serves it.
fn report_risky(s: *Scheduler, arena: Allocator, id: []const u8) !void {
    const review: Review = .{
        .reasons = &.{"security: src/policy.zig"},
        .fork = "f0",
        .head = "h1",
        .model = "other-model",
        .timeout_ms = 60_000,
        .report = "pass: 1 check",
    };
    _ = try requests.send(
        s.db,
        testing.allocator,
        id,
        .{ .kind = .report, .status = .pass, .review = try review.encode(arena) },
        2,
    );
    _ = try requests.serve(s);
}

fn reviewer_of(s: *Scheduler, arena: Allocator, index: u32) !u32 {
    const review = try Review.decode(arena, s.actor.get(index).risk_review);
    return s.actor.find(review.run) orelse error.NoReviewer;
}

/// An executor that holds each job until the test runs it: a head read as slow as the test
/// wants.
const HoldExecutor = struct {
    jobs: [HEAD_READS_MAX * 2]Pool.Job = undefined,
    count: u32 = 0,

    fn reads(hold: *HoldExecutor) HeadReads {
        return .init(testing.allocator, testing.io, .{ .context = hold, .submit_fn = submit }, 100);
    }

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const hold: *HoldExecutor = @ptrCast(@alignCast(context));
        if (hold.count >= hold.jobs.len) return error.QueueFull;
        hold.jobs[hold.count] = job;
        hold.count += 1;
    }

    /// Runs the held jobs and gives their tokens back.
    fn run_all(hold: *HoldExecutor, head_reads: *HeadReads) void {
        for (hold.jobs[0..hold.count]) |job| {
            job.run(job.context);
            // No stop cancels these reads.
            assert(head_reads.finish(job.token));
        }
        hold.count = 0;
    }
};

/// Steps until no head read is held: each held read runs at once.
fn settle(s: *Scheduler, head_reads: *HeadReads, hold: *HoldExecutor) void {
    for (0..HEAD_READS_MAX) |_| {
        step(s, head_reads);
        if (hold.count == 0) return;
        hold.run_all(head_reads);
    }
}

/// A repository with a worktree `wt` whose branch changes `src/policy.zig`, and its review.
const RiskyTree = struct { tree: []const u8, review: Review };

fn risky_tree(arena: Allocator, io: Io, tmp: *testing.TmpDir) !RiskyTree {
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try git_test(io, root, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.md", .data = "a\n" });
    try git_test(io, root, &.{ "add", "readme.md" });
    try git_test(io, root, &.{ "commit", "-q", "-m", "init" });
    const tree = try std.fs.path.join(arena, &.{ root, "wt" });
    try git_test(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/w", tree, "HEAD" });
    try tmp.dir.createDirPath(io, "wt/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/src/policy.zig", .data = "const x = 0;\n" });
    try git_test(io, tree, &.{ "add", "src/policy.zig" });
    try git_test(io, tree, &.{ "commit", "-q", "-m", "policy" });
    const config: Settings = .{ .on = true, .model = "other", .timeout_ms = 60_000 };
    const review = (try classify(arena, io, tree, config, "pass")) orelse return error.NoReview;
    return .{ .tree = tree, .review = review };
}

test "risk review: a slow head read holds only its review; the step does not wait, and at most 4 reads run" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try risky_tree(arena, io, &tmp);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    var held: [HEAD_READS_MAX + 1]u32 = undefined;
    for (&held, 0..) |*index, i| {
        const id = try arena.print("yw_c{d}", .{i});
        var draft = try test_run(id, "sup:s1");
        draft.set(testing.allocator, "wt_path", fixture.tree) catch |err| {
            draft.deinit(testing.allocator);
            return err;
        };
        index.* = try s.start(draft);
        const report: requests.Request = .{
            .kind = .report,
            .status = .pass,
            .review = try fixture.review.encode(arena),
        };
        _ = try requests.send(s.db, testing.allocator, id, report, 2);
        _ = try requests.serve(&s);
        try s.send(.{ .turn_ended = .{ .run = index.*, .end = .{ .done = "worker answer" } } });
    }
    // No read ends while the step runs: the step returns at once all the same.
    const started = Io.Timestamp.now(io, .awake);
    step(&s, &reads);
    try testing.expect(started.untilNow(io, .awake).toMilliseconds() < 1_000);
    try testing.expectEqual(HEAD_READS_MAX, hold.count);
    for (held) |index| {
        const state = s.actor.get(index).risk_review_state;
        try testing.expectEqual(run_module.RiskReview.pending, state);
    }
    // A run whose read runs gets no second read.
    step(&s, &reads);
    try testing.expectEqual(HEAD_READS_MAX, hold.count);
    // The reads end: their reviewers start, and the review that waited gets its read.
    hold.run_all(&reads);
    step(&s, &reads);
    try testing.expectEqual(1, hold.count);
    var running: u32 = 0;
    for (held) |index| {
        if (s.actor.get(index).risk_review_state == .running) running += 1;
    }
    try testing.expectEqual(HEAD_READS_MAX, running);
    hold.run_all(&reads);
    step(&s, &reads);
    for (held) |index| {
        const state = s.actor.get(index).risk_review_state;
        try testing.expectEqual(run_module.RiskReview.running, state);
    }
    const first = try Review.decode(arena, s.actor.get(held[0]).risk_review);
    try testing.expectEqualStrings(fixture.review.head, first.head);
    try testing.expect(!reads.busy());
}

test "risk review: the host holds the end notice, runs a read-only reviewer and sends the verdict with it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const c = try s.start(try test_run("yw_c", "yw_p"));
    try s.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } },
    } });
    try report_risky(&s, arena, "yw_c");
    try testing.expectEqual(run_module.RiskReview.pending, s.actor.get(c).risk_review_state);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
    // Held: the parent hears nothing yet.
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    step(&s, &reads);
    try testing.expectEqual(run_module.RiskReview.running, s.actor.get(c).risk_review_state);
    const r = try reviewer_of(&s, arena, c);
    const reviewer = s.actor.get(r);
    try testing.expectEqual(run_module.Agent.reviewer, reviewer.agent);
    try testing.expectEqualStrings("yw_c", reviewer.parent);
    try testing.expectEqual(run_module.Security.read_only, reviewer.security);
    try testing.expectEqual(run_module.Restart.temporary, reviewer.restart);
    try testing.expectEqualStrings("other-model", reviewer.model);
    try testing.expect(std.mem.find(u8, reviewer.task, "git diff f0 h1") != null);
    // A step before the reviewer's end keeps the hold.
    step(&s, &reads);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    const unread_before = try db_module.mail_unread(t.db, "yw_c");
    try s.send(.{ .turn_ended = .{
        .run = r,
        .end = .{ .done = "  no findings\nVerdict: approve\n" },
    } });
    // The reviewer's own end mail is its parent's verdict, not news.
    // (The one unread row is the host's reply to the report request.)
    try testing.expectEqual(unread_before, try db_module.mail_unread(t.db, "yw_c"));
    step(&s, &reads);
    try testing.expectEqual(run_module.RiskReview.done, s.actor.get(c).risk_review_state);
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(1, mails.len);
    try testing.expect(std.mem.find(
        u8,
        mails[0].text,
        "Risk review (security: src/policy.zig) by other-model:\nno findings\nVerdict: approve",
    ) != null);
    try testing.expect(std.mem.find(u8, mails[0].text, "worker answer") != null);
}

test "risk review: a reviewer that dies or times out gives review failed, and the end still goes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const slow = try s.start(try test_run("yw_slow", "yw_p"));
    const dies = try s.start(try test_run("yw_dies", "yw_p"));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    try report_risky(&s, arena, "yw_slow");
    try report_risky(&s, arena, "yw_dies");
    try s.send(.{ .turn_ended = .{ .run = slow, .end = .{ .done = "slow answer" } } });
    try s.send(.{ .turn_ended = .{ .run = dies, .end = .{ .done = "dies answer" } } });
    step(&s, &reads);
    const slow_reviewer = try reviewer_of(&s, arena, slow);
    const dies_reviewer = try reviewer_of(&s, arena, dies);
    try s.send(.{ .exited = .{ .run = dies_reviewer, .why = "signal 9" } });
    step(&s, &reads);
    try testing.expectEqual(run_module.RiskReview.failed, s.actor.get(dies).risk_review_state);
    try testing.expectEqual(run_module.RiskReview.running, s.actor.get(slow).risk_review_state);
    fake_clock.wall += 60_000;
    step(&s, &reads);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(slow_reviewer).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(2, mails.len);
    for (mails) |mail| {
        if (std.mem.find(u8, mail.text, "yw_dies") != null) {
            try testing.expect(std.mem.find(
                u8,
                mail.text,
                "review failed: the reviewer ended (died)",
            ) != null);
        } else {
            try testing.expect(std.mem.find(
                u8,
                mail.text,
                "review failed: timed out after 1 min",
            ) != null);
        }
    }
}

test "risk review: a cancel of a held worker stops its reviewer and sends the notice at once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const c = try s.start(try test_run("yw_c", "yw_p"));
    try s.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } },
    } });
    try report_risky(&s, arena, "yw_c");
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
    step(&s, &reads);
    const r = try reviewer_of(&s, arena, c);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    _ = try requests.send(s.db, testing.allocator, "yw_p", .{ .kind = .cancel, .id = "yw_c" }, 2);
    _ = try requests.serve(&s);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(r).state);
    try testing.expectEqual(run_module.State.done, s.actor.get(c).state);
    try testing.expectEqual(run_module.RiskReview.failed, s.actor.get(c).risk_review_state);
    try testing.expectEqual(0, s.held.items.len);
    try testing.expect(s.actor.get(c).told);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    var notices: u32 = 0;
    for (mails) |mail| {
        if (std.mem.find(u8, mail.text, "worker answer") == null) continue;
        notices += 1;
        try testing.expect(std.mem.find(u8, mail.text, "review failed: cancelled") != null);
    }
    try testing.expectEqual(1, notices);
    // A later step sends no second notice.
    step(&s, &reads);
    const later = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, later);
    try testing.expectEqual(0, later.len);
}

test "risk review: a held notice survives a host restart; the review goes on and releases it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    {
        var s = test_scheduler(&t, fake_clock.clock(), &context);
        defer s.deinit();
        var hold: HoldExecutor = .{};
        var reads = hold.reads();
        const p = try s.start(try test_run("yw_p", "sup:s1"));
        const c = try s.start(try test_run("yw_c", "yw_p"));
        try s.send(.{ .turn_ended = .{
            .run = p,
            .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } },
        } });
        try report_risky(&s, arena, "yw_c");
        try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
        step(&s, &reads);
        try testing.expectEqual(run_module.RiskReview.running, s.actor.get(c).risk_review_state);
        try testing.expectEqual(1, s.held.items.len);
    }
    // The host restarts: the done run is held again, its reviewer runs again.
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    _ = try s.recover();
    const c = s.actor.find("yw_c") orelse return error.NotRecovered;
    try testing.expectEqualSlices(u32, &.{c}, s.held.items);
    try testing.expectEqual(run_module.State.done, s.actor.get(c).state);
    try testing.expect(!s.actor.get(c).told);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    const r = try reviewer_of(&s, arena, c);
    try testing.expectEqual(run_module.State.running, s.actor.get(r).state);
    try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "Verdict: approve" } } });
    step(&s, &reads);
    try testing.expectEqual(0, s.held.items.len);
    try testing.expect(s.actor.get(c).told);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(1, mails.len);
    try testing.expect(std.mem.find(
        u8,
        mails[0].text,
        "by other-model:\nVerdict: approve",
    ) != null);
    // A told run is not held again at the next restart.
    var again = test_scheduler(&t, fake_clock.clock(), &context);
    defer again.deinit();
    _ = try again.recover();
    try testing.expectEqual(0, again.held.items.len);
}

test "risk review: a crash between the held notice and its told mark sends the notice once after a restart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    {
        var s = test_scheduler(&t, fake_clock.clock(), &context);
        defer s.deinit();
        var hold: HoldExecutor = .{};
        var reads = hold.reads();
        const p = try s.start(try test_run("yw_p", "sup:s1"));
        const c = try s.start(try test_run("yw_c", "yw_p"));
        try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{
            .kind = .worker,
            .arg = "yw_c",
        } } } });
        try report_risky(&s, arena, "yw_c");
        try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
        step(&s, &reads);
        const r = try reviewer_of(&s, arena, c);
        try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "Verdict: approve" } } });
        // The host stops after the notice's mail row and before its told mark.
        scheduler_module.fail_points.armed = .notice_before_told;
        const level = testing.log_level;
        testing.log_level = .err;
        step(&s, &reads);
        testing.log_level = level;
        try testing.expectEqual(null, scheduler_module.fail_points.armed);
        try testing.expect(!s.actor.get(c).told);
        try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
        // The notice did not go: it stays held for the next step.
        try testing.expectEqualSlices(u32, &.{c}, s.held.items);
    }
    // The restart holds the notice again and sends it once.
    {
        var s = test_scheduler(&t, fake_clock.clock(), &context);
        defer s.deinit();
        var hold: HoldExecutor = .{};
        var reads = hold.reads();
        _ = try s.recover();
        const c = s.actor.find("yw_c") orelse return error.NotRecovered;
        try testing.expectEqualSlices(u32, &.{c}, s.held.items);
        step(&s, &reads);
        try testing.expect(s.actor.get(c).told);
        try testing.expectEqual(0, s.held.items.len);
    }
    // A later restart sends nothing more.
    var again = test_scheduler(&t, fake_clock.clock(), &context);
    defer again.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    _ = try again.recover();
    step(&again, &reads);
    try testing.expectEqual(0, again.held.items.len);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(1, mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "Verdict: approve") != null);
}

test "risk review: a told mark that does not write keeps the notice held; a crash and a restart send it once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    {
        var s = test_scheduler(&t, fake_clock.clock(), &context);
        defer s.deinit();
        var hold: HoldExecutor = .{};
        var reads = hold.reads();
        const p = try s.start(try test_run("yw_p", "sup:s1"));
        const c = try s.start(try test_run("yw_c", "yw_p"));
        try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{
            .kind = .worker,
            .arg = "yw_c",
        } } } });
        try report_risky(&s, arena, "yw_c");
        try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
        step(&s, &reads);
        const r = try reviewer_of(&s, arena, c);
        try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "Verdict: approve" } } });
        // The told mark fails as a row write: the notice rolls back with it and stays held,
        // so a crash before the next run row write cannot send it a second time.
        scheduler_module.fail_points.armed = .told_write;
        const level = testing.log_level;
        testing.log_level = .err;
        step(&s, &reads);
        testing.log_level = level;
        try testing.expectEqual(null, scheduler_module.fail_points.armed);
        try testing.expect(!s.actor.get(c).told);
        try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
        try testing.expectEqualSlices(u32, &.{c}, s.held.items);
        // The host crashes here: no later row write and no later step.
    }
    // The restart holds the notice again and sends it once.
    {
        var s = test_scheduler(&t, fake_clock.clock(), &context);
        defer s.deinit();
        var hold: HoldExecutor = .{};
        var reads = hold.reads();
        _ = try s.recover();
        const c = s.actor.find("yw_c") orelse return error.NotRecovered;
        try testing.expectEqualSlices(u32, &.{c}, s.held.items);
        step(&s, &reads);
        try testing.expect(s.actor.get(c).told);
        try testing.expectEqual(0, s.held.items.len);
        try testing.expectEqual(1, try db_module.mail_unread(t.db, "yw_p"));
    }
    // A later restart sends nothing more.
    var again = test_scheduler(&t, fake_clock.clock(), &context);
    defer again.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    _ = try again.recover();
    step(&again, &reads);
    try testing.expectEqual(0, again.held.items.len);
    try testing.expectEqual(1, try db_module.mail_unread(t.db, "yw_p"));
}

test "risk review: a told mark that does not write once goes with the notice at the next step" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const c = try s.start(try test_run("yw_c", "yw_p"));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{
        .kind = .worker,
        .arg = "yw_c",
    } } } });
    try report_risky(&s, arena, "yw_c");
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
    step(&s, &reads);
    const r = try reviewer_of(&s, arena, c);
    try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "Verdict: approve" } } });
    scheduler_module.fail_points.armed = .told_write;
    const level = testing.log_level;
    testing.log_level = .err;
    step(&s, &reads);
    testing.log_level = level;
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    // The next step sends the notice with its told mark, once.
    step(&s, &reads);
    try testing.expect(s.actor.get(c).told);
    try testing.expectEqual(0, s.held.items.len);
    step(&s, &reads);
    try testing.expectEqual(1, try db_module.mail_unread(t.db, "yw_p"));
}

test "risk review: the reviewer's model is the next listed model of the worker's provider, else the worker's own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = [_][]const u8{ "a/x", "a/y", "b/z" };
    try testing.expectEqualDeep(ModelChoice{ .model = "a/y" }, reviewer_model("a/x", &listed));
    // The list wraps around.
    try testing.expectEqualDeep(ModelChoice{ .model = "a/x" }, reviewer_model("a/y", &listed));
    // A worker model that is not listed: the provider's first listed model.
    try testing.expectEqualDeep(ModelChoice{ .model = "a/x" }, reviewer_model("a/q", &listed));
    // No other model of the provider: the worker's own.
    try testing.expectEqualDeep(
        ModelChoice{ .model = "b/z", .same = true },
        reviewer_model("b/z", &listed),
    );
    try testing.expectEqualDeep(
        ModelChoice{ .model = "c/w", .same = true },
        reviewer_model("c/w", &listed),
    );
    // No model known: the host's default.
    try testing.expectEqualDeep(ModelChoice{ .model = "" }, reviewer_model("", &listed));
    // The notice says when the reviewer ran on the worker's own model.
    const review: Review = .{
        .reasons = &.{"security: a"},
        .model = "b/z",
        .same_model = true,
        .verdict = "Verdict: approve",
    };
    try testing.expectEqualStrings("Risk review (security: a) by b/z (the worker's own model: " ++
        "its provider lists no other):\nVerdict: approve", try notice_text(arena, .done, &review));
}

test "risk review: a head that moves during a round starts the next one; after the last the notice says review again" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fixture = try risky_tree(arena, io, &tmp);
    const tree = fixture.tree;
    const found = fixture.review;

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var context: u8 = 0;
    var s = test_scheduler(&t, fake_clock.clock(), &context);
    defer s.deinit();
    var hold: HoldExecutor = .{};
    var reads = hold.reads();
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    var draft = try test_run("yw_c", "yw_p");
    draft.set(testing.allocator, "wt_path", tree) catch |err| {
        draft.deinit(testing.allocator);
        return err;
    };
    draft.set(testing.allocator, "wt_branch", "ymir/w") catch |err| {
        draft.deinit(testing.allocator);
        return err;
    };
    const c = try s.start(draft);
    try s.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } },
    } });
    _ = try requests.send(
        s.db,
        testing.allocator,
        "yw_c",
        .{ .kind = .report, .status = .pass, .review = try found.encode(arena) },
        2,
    );
    _ = try requests.serve(&s);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });

    // Each round: the reviewer reads fork..head, and a commit lands while it runs.
    var heads: [ROUNDS_MAX + 1][]const u8 = undefined;
    heads[0] = found.head;
    for (1..ROUNDS_MAX + 1) |round| {
        settle(&s, &reads, &hold);
        const review = try Review.decode(arena, s.actor.get(c).risk_review);
        try testing.expectEqual(run_module.RiskReview.running, s.actor.get(c).risk_review_state);
        try testing.expectEqual(round, review.round);
        try testing.expectEqualStrings(heads[round - 1], review.head);
        const r = s.actor.find(review.run) orelse return error.NoReviewer;
        const task = s.actor.get(r).task;
        try testing.expect(std.mem.find(u8, task, try arena.print(
            "git diff {s} {s}:",
            .{ found.fork, heads[round - 1] },
        )) != null);
        if (round > 1) try testing.expect(std.mem.find(u8, task, try arena.print(
            "Round {d} of {d}:",
            .{ round, ROUNDS_MAX },
        )) != null);
        try tmp.dir.writeFile(io, .{
            .sub_path = "wt/src/policy.zig",
            .data = try arena.print("const x = {d};\n", .{round}),
        });
        try git_test(io, tree, &.{ "commit", "-q", "-a", "-m", "more" });
        heads[round] = (try head_now(arena, io, tree)) orelse return error.NoHead;
        try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "Verdict: approve" } } });
        settle(&s, &reads, &hold);
        if (round < ROUNDS_MAX) {
            // The verdict covers an older head: the notice stays held for the next round.
            try testing.expectEqual(
                run_module.RiskReview.pending,
                s.actor.get(c).risk_review_state,
            );
            try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
        }
    }
    try testing.expectEqual(run_module.RiskReview.done, s.actor.get(c).risk_review_state);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(1, mails.len);
    const last = heads[ROUNDS_MAX - 1];
    try testing.expect(std.mem.find(
        u8,
        mails[0].text,
        "by other, round 3 of 3:\nVerdict: approve",
    ) != null);
    const tail = try arena.print(
        "\n\nRisk review (security: src/policy.zig) by other, round 3 of 3:\nVerdict: approve\n" ++
            "Risk review covers {s}; the branch moved to {s} after it: review again before " ++
            "merging\n\nworker answer",
        .{ last[0..8], heads[ROUNDS_MAX][0..8] },
    );
    const text = mails[0].text;
    try testing.expectEqualStrings(tail, text[text.len - @min(text.len, tail.len) ..]);
    // The parent must act on it.
    try testing.expect(mails[0].urgent);
    // The merge step names the reviewed head, not the branch's later head.
    try testing.expectEqualStrings(try arena.print(
        "its reviewed head {s} (branch ymir/w; a later commit is not reviewed)",
        .{last},
    ), try merge_text(arena, s.actor.get(c)));
}
