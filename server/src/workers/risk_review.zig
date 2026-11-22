//! The risk review of a worker's result. At done{}, with the setting `review_risky` on, the
//! worker classifies the diff of its checkout since the fork point (`classify`, `reasons`). A
//! risky diff puts a pending review on its run. The scheduler's notice hook (`hook`) then holds
//! the run's end notice; the host's `step` starts a read-only reviewer on the review model and
//! releases the notice with the verdict, or with "review failed: <why>" when the reviewer fails
//! or the review's timeout passes. A failure never holds the end longer than the timeout.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const run_module = @import("run.zig");
const scheduler_module = @import("scheduler.zig");

const Run = run_module.Run;
const Scheduler = scheduler_module.Scheduler;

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

/// The text a parent's wait{} gets while the review of a done run runs.
pub const HELD = "Its work is done; its risk review is running. The end comes with the verdict as a message: wait for it before you merge.";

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
    /// Empty: the host's default model for the reviewer run.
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
    /// The checkout's HEAD at done{}: the reviewed range is fork..head.
    head: []const u8 = "",
    model: []const u8 = "",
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
        return std.json.parseFromSliceLeaky(Review, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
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
pub fn diff_files_parse(arena: Allocator, numstat: []const u8, deleted: []const u8) error{OutOfMemory}![]DiffFile {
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
pub fn reasons(arena: Allocator, files: []const DiffFile, limits: Limits) error{OutOfMemory}![]const []const u8 {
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
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}: {s} (+{d} more)", .{ kind.label(), shown, paths.len - SHOWN_MAX }));
        } else {
            try out.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ kind.label(), shown }));
        }
    }
    if (lines > limits.lines_max) try out.append(arena, try std.fmt.allocPrint(arena, "size: {d} changed lines (over {d})", .{ lines, limits.lines_max }));
    if (files.len > limits.files_max) try out.append(arena, try std.fmt.allocPrint(arena, "size: {d} changed files (over {d})", .{ files.len, limits.files_max }));
    return out.items;
}

/// The words of a lower-case path: its runs of letters and digits.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(words: *Words) ?[]const u8 {
        while (words.at < words.text.len and !std.ascii.isAlphanumeric(words.text[words.at])) words.at += 1;
        if (words.at == words.text.len) return null;
        const start = words.at;
        while (words.at < words.text.len and std.ascii.isAlphanumeric(words.text[words.at])) words.at += 1;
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
        if (std.mem.startsWith(u8, word, "auth") and !std.mem.startsWith(u8, word, "author")) return true;
    }
    return any_prefix(low, &.{ "lock", "polic", "sandbox", "secret", "oauth", "credential", "permission", "keychain" });
}

fn is_schema(low: []const u8) bool {
    if (any_prefix(low, &.{ "schema", "migrat" })) return true;
    var words: Words = .{ .text = low };
    var last: []const u8 = "";
    while (words.next()) |word| last = word;
    return std.mem.eql(u8, last, "sql");
}

const TEST_WORDS = std.StaticStringMap(void).initComptime(.{ .{"test"}, .{"tests"}, .{"testdata"}, .{"spec"}, .{"specs"} });

fn is_test(low: []const u8) bool {
    var words: Words = .{ .text = low };
    while (words.next()) |word| if (TEST_WORDS.has(word)) return true;
    return false;
}

const GATE_DIRS = [_][]const u8{ ".github/", ".circleci/", ".gitlab-ci", ".buildkite/" };
/// The build, test and check files of a project. `build.zig` is the gate of a Zig project.
const GATE_FILES = std.StaticStringMap(void).initComptime(.{
    .{"build.sh"},       .{"test.sh"},     .{"headless_check.sh"}, .{"gate_env.sh"}, .{"xcheck.sh"},
    .{"names_check.sh"}, .{"checks.json"}, .{"makefile"},          .{"jenkinsfile"}, .{".gitlab-ci.yml"},
    .{"build.zig"},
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
pub fn classify(arena: Allocator, io: Io, cwd: []const u8, settings: Settings, report: []const u8) error{OutOfMemory}!?Review {
    if (!settings.on or cwd.len == 0) return null;
    const common = trimmed(try git(arena, io, cwd, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" })) orelse return null;
    const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{common});
    const main_head = trimmed(try git(arena, io, cwd, &.{ git_dir, "rev-parse", "HEAD" })) orelse return null;
    const fork = trimmed(try git(arena, io, cwd, &.{ "merge-base", main_head, "HEAD" })) orelse return null;
    const numstat = (try git(arena, io, cwd, &.{ "diff", "--numstat", fork })) orelse return null;
    const deleted = (try git(arena, io, cwd, &.{ "diff", "--name-only", "--diff-filter=D", fork })) orelse "";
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

fn trimmed(text: ?[]const u8) ?[]const u8 {
    const value = std.mem.trim(u8, text orelse return null, " \t\r\n");
    return if (value.len == 0) null else value;
}

/// The output of one git command in `cwd`; null when it fails, does not start or takes too long.
fn git(arena: Allocator, io: Io, cwd: []const u8, args: []const []const u8) error{OutOfMemory}!?[]const u8 {
    var argv: [GIT_ARGS_MAX + 3][]const u8 = undefined;
    assert(args.len <= GIT_ARGS_MAX);
    argv[0..3].* = .{ "git", "-C", cwd };
    @memcpy(argv[3..][0..args.len], args);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(GIT_TIMEOUT_MS), .clock = .awake } };
    const result = std.process.run(arena, io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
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

fn brief_write(w: *std.Io.Writer, worker: []const u8, review: *const Review) std.Io.Writer.Error!void {
    try w.print("Risk review of worker {s}'s change: an independent, read-only review before its parent sees the result. Do not edit or write files, do not commit and do not start workers.\n\n", .{worker});
    try w.writeAll("Why this diff is risky:\n");
    for (review.reasons) |reason| try w.print("- {s}\n", .{reason});
    try w.print("\nDiff stat (git diff --stat {s}, this checkout):\n{s}\n", .{ review.fork, std.mem.trim(u8, review.stat, " \t\r\n") });
    const report = std.mem.trim(u8, review.report, " \t\r\n");
    if (report.len != 0) try w.print("\nThe worker's report: {s}\n", .{report});
    try w.writeAll("\nRead the diff (git diff ");
    try w.writeAll(review.fork);
    if (review.head.len != 0) try w.print(" {s}", .{review.head});
    try w.writeAll(": the reviewed range, later commits are not part of it) and the code it touches, first where the reasons point. List each finding as `path:line · severity (high, medium or low) · what is wrong and why`, the most severe first; say \"no findings\" when there are none. End with one line: `Verdict: approve` or `Verdict: changes`. Your final answer is the review: it is attached to the worker's result.");
}

/// The end notice's part of a review: "Risk review (reasons) by model:\nverdict".
pub fn notice_text(arena: Allocator, state: run_module.RiskReview, review: *const Review) error{OutOfMemory}![]u8 {
    const by = if (review.model.len != 0) try std.fmt.allocPrint(arena, " by {s}", .{review.model}) else "";
    const verdict = if (review.verdict.len != 0) review.verdict else try std.fmt.allocPrint(arena, "review {t}", .{state});
    return std.fmt.allocPrint(arena, "Risk review ({s}){s}:\n{s}", .{ try std.mem.join(arena, "; ", review.reasons), by, verdict });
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
    return std.fmt.allocPrint(arena, "{s}...", .{text[0..cut_len(text, VERDICT_MAX - 3)]});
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
/// its reviewer; a running one takes the reviewer's answer, its failure or the timeout, and
/// the notice goes with the verdict. A notice held with no review to wait for goes at once.
pub fn step(scheduler: *Scheduler) void {
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    // From the end: a release removes its own item only, and a start appends no held item.
    var i: usize = scheduler.held.items.len;
    while (i > 0) {
        i -= 1;
        if (i >= scheduler.held.items.len) continue;
        _ = arena_state.reset(.retain_capacity);
        const index = scheduler.held.items[i];
        step_one(scheduler, arena_state.allocator(), index) catch |err| {
            std.log.warn("workers: the risk review of run {s} did not move on: {t}", .{ scheduler.actor.get(index).id, err });
        };
    }
}

fn step_one(scheduler: *Scheduler, arena: Allocator, index: u32) Scheduler.Error!void {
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
    var review = Review.decode(arena, run.risk_review) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadReview => Review{},
    };
    const outcome: Outcome = if (review.reasons.len == 0)
        .{ .failed = "its record did not read" }
    else if (state == .pending)
        try start_reviewer(scheduler, arena, index, &review)
    else
        try check_reviewer(scheduler, arena, &review, now);
    switch (outcome) {
        .wait => return,
        .started => |id| {
            review.run = id;
            review.started_ms = now;
            try save(scheduler, arena, index, &review, .running);
        },
        .done => |verdict| {
            review.verdict = verdict;
            try save(scheduler, arena, index, &review, .done);
            _ = try scheduler.release(index);
        },
        .failed => |why| {
            review.verdict = try std.fmt.allocPrint(arena, "review failed: {s}", .{why});
            try save(scheduler, arena, index, &review, .failed);
            _ = try scheduler.release(index);
        },
    }
}

/// Starts the reviewer: a read-only child of the run in its checkout, on the review's model,
/// never restarted.
fn start_reviewer(scheduler: *Scheduler, arena: Allocator, index: u32, review: *const Review) Scheduler.Error!Outcome {
    const run = scheduler.actor.get(index);
    var hasher: std.hash.Wyhash = .init(@bitCast(scheduler.clock.wall_ms()));
    hasher.update(run.id);
    hasher.update(std.mem.asBytes(&run.attempts));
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
        error.LimitRefused => return .{ .failed = try std.fmt.allocPrint(arena, "a limit refused the reviewer: {s}", .{scheduler.refused()}) },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(arena, "the reviewer did not start: {t}", .{err}) },
    };
    return .{ .started = id };
}

/// The reviewer's answer, its end without one, or the timeout (the reviewer is cancelled).
fn check_reviewer(scheduler: *Scheduler, arena: Allocator, review: *const Review, now: i64) Scheduler.Error!Outcome {
    const reviewer = scheduler.actor.find(review.run) orelse return .{ .failed = "its run is gone" };
    const run = scheduler.actor.get(reviewer);
    if (run.state == .done) {
        const answer = (try scheduler.answer_read(arena, reviewer)) orelse "";
        const verdict = try verdict_clip(arena, answer);
        if (verdict.len == 0) return .{ .failed = "the reviewer gave no answer" };
        return .{ .done = verdict };
    }
    if (run.state.terminal()) {
        if (run.@"error".len == 0) return .{ .failed = try std.fmt.allocPrint(arena, "the reviewer ended ({t})", .{run.state}) };
        return .{ .failed = try std.fmt.allocPrint(arena, "the reviewer ended ({t}): {s}", .{ run.state, run.@"error" }) };
    }
    if (review.timeout_ms > 0 and now - review.started_ms >= review.timeout_ms) {
        try scheduler.send(.{ .cancel = .{ .run = reviewer } });
        return .{ .failed = try std.fmt.allocPrint(arena, "timed out after {d} min", .{@divTrunc(review.timeout_ms, 60_000)}) };
    }
    return .wait;
}

/// Puts the review on the run and writes its row. A failed write is written again on a later
/// tick; the step goes on.
fn save(scheduler: *Scheduler, arena: Allocator, index: u32, review: *const Review, state: run_module.RiskReview) Scheduler.Error!void {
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
        .{ .file = .{ .path = "src/agent/locks_shell.zig", .added = 1 }, .reason = "security: src/agent/locks_shell.zig" },
        .{ .file = .{ .path = "src/agent/policy.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/agent/sandbox_policy.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/agent/secret_grant.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/llm/oauth_refresh.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/auth/login.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/store/credentials.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/x/permissions.zig", .added = 1 }, .reason = "security: " },
        .{ .file = .{ .path = "src/store/schema.zig", .added = 1 }, .reason = "schema or migration: " },
        .{ .file = .{ .path = "src/store/migrate_v3.zig", .added = 1 }, .reason = "schema or migration: " },
        .{ .file = .{ .path = "db/0001_init.sql", .added = 1 }, .reason = "schema or migration: " },
        .{ .file = .{ .path = "src/settings_layers/files.zig", .added = 1 }, .reason = "settings: " },
        .{ .file = .{ .path = "src/x/x_test.zig", .removed = 40, .deleted = true }, .reason = "deleted test: src/x/x_test.zig" },
        .{ .file = .{ .path = "tests/old.py", .removed = 4, .deleted = true }, .reason = "deleted test: " },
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
    try testing.expectEqual(0, (try reasons(arena, &.{.{ .path = "src/x/x_test.zig", .added = 9, .removed = 9 }}, .{})).len);
}

test "risk review: size over the line and file limits; more than 3 paths of one kind are counted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big = try reasons(arena, &.{.{ .path = "src/a.zig", .added = 300, .removed = 101 }}, .{});
    try testing.expectEqual(1, big.len);
    try testing.expectEqualStrings("size: 401 changed lines (over 400)", big[0]);
    try testing.expectEqual(0, (try reasons(arena, &.{.{ .path = "src/a.zig", .added = 300, .removed = 100 }}, .{})).len);
    const many: [21]DiffFile = @splat(.{ .path = "src/a.zig", .added = 1 });
    try testing.expect(has_reason(try reasons(arena, &many, .{}), "size: 21 changed files (over 20)"));
    try testing.expectEqual(0, (try reasons(arena, many[0..20], .{})).len);
    try testing.expect(has_reason(try reasons(arena, &.{.{ .path = "src/a.zig", .added = 5 }}, .{ .lines_max = 4 }), "size: 5 changed lines"));
    const locks = [_]DiffFile{ .{ .path = "a/lock1" }, .{ .path = "a/lock2" }, .{ .path = "a/lock3" }, .{ .path = "a/lock4" } };
    const found = try reasons(arena, &locks, .{});
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("security: a/lock1, a/lock2, a/lock3 (+1 more)", found[0]);
}

test "risk review: numstat and the deleted list parse; a deleted test is a reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try diff_files_parse(arena, "3\t1\tsrc/a.zig\n-\t-\timg.png\n0\t12\tsrc/a_test.zig\r\nbad line\n", "src/a_test.zig\n");
    try testing.expectEqual(3, files.len);
    try testing.expectEqualDeep(DiffFile{ .path = "src/a.zig", .added = 3, .removed = 1 }, files[0]);
    try testing.expectEqualDeep(DiffFile{ .path = "img.png" }, files[1]);
    try testing.expectEqualDeep(DiffFile{ .path = "src/a_test.zig", .removed = 12, .deleted = true }, files[2]);
    try testing.expect(has_reason(try reasons(arena, files, .{}), "deleted test: src/a_test.zig"));
}

test "risk review: the brief names the reviewed range fork..head, or the fork alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var review: Review = .{ .reasons = &.{"security: src/locks.zig"}, .fork = "abc123", .head = "def456", .report = "pass: 2 checks" };
    const text = try brief(arena, "w1", &review);
    try testing.expect(std.mem.find(u8, text, "git diff abc123 def456:") != null);
    try testing.expect(std.mem.find(u8, text, "- security: src/locks.zig\n") != null);
    try testing.expect(std.mem.find(u8, text, "The worker's report: pass: 2 checks") != null);
    try testing.expect(std.mem.find(u8, text, "Do not edit or write files") != null);
    review.head = "";
    try testing.expect(std.mem.find(u8, try brief(arena, "w1", &review), "git diff abc123:") != null);
}

test "risk review: the verdict is trimmed and cut at 6000 bytes on a character" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Verdict: approve", try verdict_clip(arena, "  Verdict: approve \n"));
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
    const review = (try classify(arena, io, tree, on, "pass: 1 check")) orelse return error.NoReview;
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
    const review: Review = .{ .reasons = &.{"security: src/policy.zig"}, .fork = "f0", .head = "h1", .model = "other-model", .timeout_ms = 60_000, .report = "pass: 1 check" };
    _ = try requests.send(s.db, testing.allocator, id, .{ .kind = .report, .status = .pass, .review = try review.encode(arena) }, 2);
    _ = try requests.serve(s);
}

fn reviewer_of(s: *Scheduler, arena: Allocator, index: u32) !u32 {
    const review = try Review.decode(arena, s.actor.get(index).risk_review);
    return s.actor.find(review.run) orelse error.NoReviewer;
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
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const c = try s.start(try test_run("yw_c", "yw_p"));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .worker, .arg = "yw_c" } } } });
    try report_risky(&s, arena, "yw_c");
    try testing.expectEqual(run_module.RiskReview.pending, s.actor.get(c).risk_review_state);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "worker answer" } } });
    // Held: the parent hears nothing yet.
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    step(&s);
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
    step(&s);
    try testing.expectEqual(0, try db_module.mail_unread(t.db, "yw_p"));
    const unread_before = try db_module.mail_unread(t.db, "yw_c");
    try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "  no findings\nVerdict: approve\n" } } });
    // The reviewer's own end mail is its parent's verdict, not news.
    // (The one unread row is the host's reply to the report request.)
    try testing.expectEqual(unread_before, try db_module.mail_unread(t.db, "yw_c"));
    step(&s);
    try testing.expectEqual(run_module.RiskReview.done, s.actor.get(c).risk_review_state);
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(1, mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "Risk review (security: src/policy.zig) by other-model:\nno findings\nVerdict: approve") != null);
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
    const p = try s.start(try test_run("yw_p", "sup:s1"));
    const slow = try s.start(try test_run("yw_slow", "yw_p"));
    const dies = try s.start(try test_run("yw_dies", "yw_p"));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    try report_risky(&s, arena, "yw_slow");
    try report_risky(&s, arena, "yw_dies");
    try s.send(.{ .turn_ended = .{ .run = slow, .end = .{ .done = "slow answer" } } });
    try s.send(.{ .turn_ended = .{ .run = dies, .end = .{ .done = "dies answer" } } });
    step(&s);
    const slow_reviewer = try reviewer_of(&s, arena, slow);
    const dies_reviewer = try reviewer_of(&s, arena, dies);
    try s.send(.{ .exited = .{ .run = dies_reviewer, .why = "signal 9" } });
    step(&s);
    try testing.expectEqual(run_module.RiskReview.failed, s.actor.get(dies).risk_review_state);
    try testing.expectEqual(run_module.RiskReview.running, s.actor.get(slow).risk_review_state);
    fake_clock.wall += 60_000;
    step(&s);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(slow_reviewer).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    const mails = try db_module.mail_take(t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(2, mails.len);
    for (mails) |mail| {
        if (std.mem.find(u8, mail.text, "yw_dies") != null) {
            try testing.expect(std.mem.find(u8, mail.text, "review failed: the reviewer ended (died)") != null);
        } else {
            try testing.expect(std.mem.find(u8, mail.text, "review failed: timed out after 1 min") != null);
        }
    }
}
