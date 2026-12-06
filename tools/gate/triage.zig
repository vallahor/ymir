//! Gate failure triage with git blame: `zig build gate_triage -- OUT/gate-SHA`.
//!
//! Reads summary.txt and the failed STEP.log files in a gate output folder, extracts failing
//! test names, error lines with file:line, leaks, blames each file:line at REV, finds the merge
//! commit on main that brought it, groups by suspected lane branch, and writes triage.txt and
//! triage.json.
const std = @import("std");
const common = @import("common.zig");
const failure_lines = @import("failure_lines");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const USAGE = "usage: gate_triage [--repo DIR] [--rev REV] OUT_DIR\n";

/// Most bytes read from a single step log.
pub const LOG_BYTES_MAX: usize = 16 << 20;
/// Most lines scanned per step log when extracting leaks and locations.
pub const SCAN_LINES_MAX: usize = failure_lines.SCAN_LINES_MAX;
/// Most failure lines kept per step.
pub const LINES_PER_STEP_MAX: usize = failure_lines.FAILURE_LINES_MAX;
/// Most failing test names kept per step.
pub const TESTS_PER_STEP_MAX: usize = 40;
/// Most error lines kept per step.
pub const ERRORS_PER_STEP_MAX: usize = 40;
/// Most leak lines kept per step.
pub const LEAKS_PER_STEP_MAX: usize = 20;
/// Most file:line locations kept per step.
pub const LOCATIONS_PER_STEP_MAX: usize = 24;
/// Most git blame runs per triage invocation.
pub const BLAMES_MAX: usize = 24;
/// Most steps parsed from summary.txt.
pub const STEPS_MAX: usize = 32;
/// Timeout in seconds for each git command.
pub const GIT_TIMEOUT_SECONDS: u32 = 30;
/// Most bytes written to triage.txt or triage.json.
pub const OUTPUT_BYTES_MAX: usize = 256 << 10;

pub const LANE_MAIN_DIRECT = "main (direct)";
pub const LANE_UNBLAMED = "unblamed";

pub const StepStatusKind = enum {
    passed,
    exited,
    crashed,
    not_started,
    unknown,
};

pub const SummaryEntry = struct {
    name: []const u8,
    status: []const u8,
    kind: StepStatusKind,
};

pub const BlameInfo = struct {
    commit: []const u8,
    author: []const u8,
    summary: []const u8,
    merge_commit: ?[]const u8,
    merge_subject: ?[]const u8,
    lane: []const u8,
};

pub const LocationReport = struct {
    path: []const u8,
    line: u32,
    commit: ?[]const u8 = null,
    author: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    merge_commit: ?[]const u8 = null,
    merge_subject: ?[]const u8 = null,
    lane: []const u8 = LANE_UNBLAMED,
};

pub const StepReport = struct {
    name: []const u8,
    status: []const u8,
    status_kind: StepStatusKind,
    log_missing: bool = false,
    log_truncated: bool = false,
    failing_tests: []const []const u8 = &.{},
    errors: []const []const u8 = &.{},
    leaks: []const []const u8 = &.{},
    locations: []const LocationReport = &.{},
};

pub const LaneLocation = struct {
    path: []const u8,
    line: u32,
    commit: ?[]const u8,
    author: ?[]const u8,
    summary: ?[]const u8,
    step: []const u8,
};

pub const LaneGroup = struct {
    lane: []const u8,
    merge_commit: ?[]const u8,
    merge_subject: ?[]const u8,
    locations: []const LaneLocation,
};

pub const TriageReport = struct {
    out_dir: []const u8,
    rev: []const u8,
    failed_steps: []const StepReport,
    lanes: []const LaneGroup,
    blames_count: usize,
    blames_capped: bool,
};

pub const TriageOptions = struct {
    out_dir: []const u8,
    repo: ?[]const u8 = null,
    rev: ?[]const u8 = null,
};

pub const TriageError = error{
    MissingSummary,
    WriteFailed,
    OutOfMemory,
};

const CliOptions = struct {
    out_dir: []const u8 = "",
    repo: ?[]const u8 = null,
    rev: ?[]const u8 = null,
};

fn parse_cli_options(args: []const []const u8) error{Usage}!CliOptions {
    const Flag = enum {
        @"--repo",
        @"--rev",
    };
    var o: CliOptions = .{};
    var positional: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const flag = std.meta.stringToEnum(Flag, arg) orelse {
            if (positional != 0) return error.Usage;
            o.out_dir = arg;
            positional += 1;
            continue;
        };
        i += 1;
        if (i >= args.len) return error.Usage;
        switch (flag) {
            .@"--repo" => o.repo = args[i],
            .@"--rev" => o.rev = args[i],
        }
    }
    if (o.out_dir.len == 0) return error.Usage;
    return o;
}

const MainError = Allocator.Error || Io.Writer.Error || error{Unexpected};

pub fn main(init: std.process.Init) MainError!u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const cli = parse_cli_options(args) catch {
        try output.print_err(USAGE, .{});
        return 2;
    };
    triage_dir(arena, io, .{
        .out_dir = cli.out_dir,
        .repo = cli.repo,
        .rev = cli.rev,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSummary => {
            try output.print_err("gate_triage: {s}/summary.txt not found\n", .{cli.out_dir});
            return 1;
        },
        error.WriteFailed => {
            try output.print_err("gate_triage: failed to write triage output in {s}\n", .{
                cli.out_dir,
            });
            return 1;
        },
    };
    const txt_path = try common.join(arena, &.{ cli.out_dir, "triage.txt" });
    try output.print("gate_triage: {s}\n", .{txt_path});
    return 0;
}

/// Runs triage at the end of a failed gate run while the gate clone is still present.
pub fn run_for_gate(
    arena: Allocator,
    io: Io,
    output: common.Output,
    out_dir: []const u8,
    repo: []const u8,
    rev: []const u8,
) (TriageError || Io.Writer.Error)!void {
    try triage_dir(arena, io, .{
        .out_dir = out_dir,
        .repo = repo,
        .rev = rev,
    });
    const txt_path = try common.join(arena, &.{ out_dir, "triage.txt" });
    try output.print("gate: {s}\n", .{txt_path});
}

/// Reads summary.txt and failed STEP.log files in `options.out_dir`, runs git blame and merge
/// commit lookups when a repo is available, and writes triage.txt and triage.json.
pub fn triage_dir(
    arena: Allocator,
    io: Io,
    options: TriageOptions,
) TriageError!void {
    const cwd = Io.Dir.cwd();
    const summary_path = try common.join(arena, &.{ options.out_dir, "summary.txt" });
    const summary_data = (try read_bounded(arena, io, cwd, summary_path, LOG_BYTES_MAX)) orelse
        return error.MissingSummary;

    const entries = try parse_summary(arena, summary_data.data);
    const root_src = try read_root_src(arena, io, cwd, options.out_dir);
    const repo = try resolve_repo(arena, io, cwd, options.repo, root_src);
    const raw_rev = try resolve_raw_rev(arena, io, cwd, options.out_dir, options.rev);
    const resolved_rev = if (repo) |r|
        (try git_rev_parse(arena, io, r, raw_rev)) orelse raw_rev
    else
        raw_rev;

    var strip_prefixes: std.ArrayList([]const u8) = .empty;
    if (repo) |r| {
        try strip_prefixes.append(arena, r);
        if (cwd.realPathFileAlloc(io, r, arena)) |abs| {
            try strip_prefixes.append(arena, abs);
        } else |_| {}
    }
    if (root_src) |rs| {
        try strip_prefixes.append(arena, rs);
    }

    var blame_cache: std.StringHashMapUnmanaged(?BlameInfo) = .empty;
    var merge_cache: std.StringHashMapUnmanaged(MergeLookup) = .empty;
    var blames_count: usize = 0;
    var blames_capped = false;

    var failed_steps: std.ArrayList(StepReport) = .empty;
    for (entries) |entry| {
        if (entry.kind == .passed) continue;
        const log_name = try arena.print("{s}.log", .{entry.name});
        const log_path = try common.join(arena, &.{ options.out_dir, log_name });
        const log_read = try read_bounded(arena, io, cwd, log_path, LOG_BYTES_MAX);
        if (log_read == null) {
            try failed_steps.append(arena, .{
                .name = entry.name,
                .status = entry.status,
                .status_kind = entry.kind,
                .log_missing = true,
            });
            continue;
        }
        const parsed = try parse_step_log(arena, log_read.?.data, strip_prefixes.items);
        var loc_reports: std.ArrayList(LocationReport) = .empty;
        for (parsed.locations) |loc| {
            var report: LocationReport = .{
                .path = loc.path,
                .line = loc.line,
            };
            if (repo) |r| {
                const key = try arena.print("{s}:{d}", .{ loc.path, loc.line });
                const cached = blame_cache.get(key);
                const info: ?BlameInfo = if (cached) |hit| hit else blk: {
                    if (blames_count >= BLAMES_MAX) {
                        blames_capped = true;
                        break :blk null;
                    }
                    blames_count += 1;
                    const looked = try blame_location(
                        arena,
                        io,
                        r,
                        resolved_rev,
                        loc.path,
                        loc.line,
                        &merge_cache,
                    );
                    try blame_cache.put(arena, key, looked);
                    break :blk looked;
                };
                if (info) |b| {
                    report.commit = b.commit;
                    report.author = b.author;
                    report.summary = b.summary;
                    report.merge_commit = b.merge_commit;
                    report.merge_subject = b.merge_subject;
                    report.lane = b.lane;
                }
            }
            try loc_reports.append(arena, report);
        }
        try failed_steps.append(arena, .{
            .name = entry.name,
            .status = entry.status,
            .status_kind = entry.kind,
            .log_truncated = log_read.?.truncated,
            .failing_tests = parsed.failing_tests,
            .errors = parsed.errors,
            .leaks = parsed.leaks,
            .locations = loc_reports.items,
        });
    }

    const lanes = try group_by_lane(arena, failed_steps.items);
    const report: TriageReport = .{
        .out_dir = options.out_dir,
        .rev = resolved_rev,
        .failed_steps = failed_steps.items,
        .lanes = lanes,
        .blames_count = blames_count,
        .blames_capped = blames_capped,
    };

    const txt = try format_triage_txt(arena, report);
    const json_bytes = try format_triage_json(arena, report);

    const txt_path = try common.join(arena, &.{ options.out_dir, "triage.txt" });
    const json_path = try common.join(arena, &.{ options.out_dir, "triage.json" });
    cwd.writeFile(io, .{ .sub_path = txt_path, .data = txt }) catch return error.WriteFailed;
    cwd.writeFile(io, .{ .sub_path = json_path, .data = json_bytes }) catch
        return error.WriteFailed;
}

const BoundedRead = struct {
    data: []u8,
    truncated: bool,
};

fn read_bounded(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    max_bytes: usize,
) Allocator.Error!?BoundedRead {
    const file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    var truncated = false;
    while (true) {
        const remaining = (max_bytes + 1) - out.items.len;
        const to_read = @min(chunk.len, remaining);
        const n = reader.interface.readSliceShort(chunk[0..to_read]) catch break;
        if (n == 0) break;
        try out.appendSlice(arena, chunk[0..n]);
        if (out.items.len > max_bytes) {
            out.items.len = max_bytes;
            truncated = true;
            break;
        }
    }
    return .{ .data = out.items, .truncated = truncated };
}

pub fn parse_summary(arena: Allocator, text: []const u8) Allocator.Error![]const SummaryEntry {
    var entries: std.ArrayList(SummaryEntry) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (entries.items.len >= STEPS_MAX) break;
        const line = std.mem.trim(u8, raw, "\r \t");
        if (line.len == 0 or std.mem.eql(u8, line, "DONE")) continue;
        const name, const rest = std.mem.cutScalar(u8, line, ' ') orelse continue;
        const status = std.mem.trim(u8, rest, " \t");
        const kind: StepStatusKind = if (std.mem.eql(u8, status, "exit 0"))
            .passed
        else if (std.mem.startsWith(u8, status, "exit "))
            .exited
        else if (std.mem.startsWith(u8, status, "crashed "))
            .crashed
        else if (std.mem.startsWith(u8, status, "not started:"))
            .not_started
        else
            .unknown;
        try entries.append(arena, .{
            .name = name,
            .status = status,
            .kind = kind,
        });
    }
    return entries.items;
}

fn read_root_src(
    arena: Allocator,
    io: Io,
    cwd: Io.Dir,
    out_dir: []const u8,
) Allocator.Error!?[]const u8 {
    const root_path = try common.join(arena, &.{ out_dir, "root" });
    const raw = (try common.read_or_null(arena, io, cwd, root_path)) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try common.join(arena, &.{ trimmed, "src" });
}

fn resolve_repo(
    arena: Allocator,
    io: Io,
    cwd: Io.Dir,
    explicit_repo: ?[]const u8,
    root_src: ?[]const u8,
) Allocator.Error!?[]const u8 {
    if (explicit_repo) |r| {
        if (r.len > 0) return r;
    }
    if (root_src) |rs| {
        const git_marker = try common.join(arena, &.{ rs, ".git" });
        if (common.exists(io, cwd, git_marker)) return rs;
    }
    const r = try common.run(arena, io, &.{ "git", "rev-parse", "--show-toplevel" }, .{
        .timeout_seconds = GIT_TIMEOUT_SECONDS,
    });
    if (r.ok()) {
        const top = std.mem.trim(u8, r.stdout, " \t\r\n");
        if (top.len > 0) return top;
    }
    return null;
}

fn resolve_raw_rev(
    arena: Allocator,
    io: Io,
    cwd: Io.Dir,
    out_dir: []const u8,
    explicit_rev: ?[]const u8,
) Allocator.Error![]const u8 {
    if (explicit_rev) |rev| {
        if (rev.len > 0) return rev;
    }
    const env_path = try common.join(arena, &.{ out_dir, "env.txt" });
    if (try common.read_or_null(arena, io, cwd, env_path)) |env_text| {
        if (parse_rev_from_env(env_text)) |rev| return rev;
    }
    const base = std.fs.path.basename(std.mem.trimEnd(u8, out_dir, "/\\"));
    if (std.mem.startsWith(u8, base, "gate-") and base.len > "gate-".len) {
        return base["gate-".len..];
    }
    return "HEAD";
}

pub fn parse_rev_from_env(env_text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, env_text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r \t");
        if (std.mem.find(u8, line, " rev ")) |pos| {
            const after = std.mem.trim(u8, line[pos + " rev ".len ..], " \t");
            const tok = if (std.mem.findScalar(u8, after, ' ')) |sp| after[0..sp] else after;
            if (tok.len > 0) return tok;
        }
    }
    return null;
}

fn git_rev_parse(
    arena: Allocator,
    io: Io,
    repo: []const u8,
    rev: []const u8,
) Allocator.Error!?[]const u8 {
    const spec = try arena.print("{s}^{{commit}}", .{rev});
    const r = try common.run(arena, io, &.{ "git", "-C", repo, "rev-parse", "--verify", spec }, .{
        .timeout_seconds = GIT_TIMEOUT_SECONDS,
    });
    if (!r.ok()) return null;
    const sha = std.mem.trim(u8, r.stdout, " \t\r\n");
    return if (sha.len > 0) sha else null;
}

const ParsedStepLog = struct {
    failing_tests: []const []const u8,
    errors: []const []const u8,
    leaks: []const []const u8,
    locations: []const failure_lines.FileLine,
};

fn parse_step_log(
    arena: Allocator,
    text: []const u8,
    strip_prefixes: []const []const u8,
) Allocator.Error!ParsedStepLog {
    var failing_tests: std.ArrayList([]const u8) = .empty;
    var errors: std.ArrayList([]const u8) = .empty;
    var leaks: std.ArrayList([]const u8) = .empty;
    var locations: std.ArrayList(failure_lines.FileLine) = .empty;
    var seen_locs: std.StringHashMapUnmanaged(void) = .empty;

    const block = try failure_lines.parse_block(arena, text);
    const lines = if (block.lines.len > 0)
        block.lines
    else
        try failure_lines.failure_lines_of_text(arena, text);

    for (lines) |line| {
        if (std.mem.startsWith(u8, line, "FAIL ")) {
            const name = line["FAIL ".len..];
            if (failing_tests.items.len < TESTS_PER_STEP_MAX) {
                try failing_tests.append(arena, name);
            }
            continue;
        }
        if (errors.items.len < ERRORS_PER_STEP_MAX) {
            try errors.append(arena, line);
        }
        const trimmed = std.mem.trim(u8, line, " \t");
        if (failure_lines.parse_file_line(trimmed)) |fl| {
            try add_location(arena, &locations, &seen_locs, fl, strip_prefixes);
        }
    }

    var it = std.mem.splitScalar(u8, text, '\n');
    var scanned: usize = 0;
    while (it.next()) |raw| {
        if (scanned >= SCAN_LINES_MAX) break;
        scanned += 1;
        const trimmed = std.mem.trim(u8, raw, "\r \t");
        if (trimmed.len == 0) continue;

        if (leaks.items.len < LEAKS_PER_STEP_MAX and is_leak_line(trimmed)) {
            try leaks.append(arena, trimmed);
        }
        if (locations.items.len < LOCATIONS_PER_STEP_MAX) {
            if (failure_lines.parse_file_line(trimmed)) |fl| {
                try add_location(arena, &locations, &seen_locs, fl, strip_prefixes);
            }
        }
    }

    return .{
        .failing_tests = failing_tests.items,
        .errors = errors.items,
        .leaks = leaks.items,
        .locations = locations.items,
    };
}

fn is_leak_line(trimmed: []const u8) bool {
    if (std.mem.find(u8, trimmed, "leaked:") != null) return true;
    if (std.mem.find(u8, trimmed, "leaked memory") != null) return true;
    if (std.mem.find(u8, trimmed, " leaked") != null) {
        if (std.mem.find(u8, trimmed, "0 leaked") == null) return true;
    }
    return false;
}

fn normalize_repo_path(
    path: []const u8,
    strip_prefixes: []const []const u8,
) ?[]const u8 {
    var p = path;
    for (strip_prefixes) |prefix| {
        if (prefix.len == 0) continue;
        const clean_prefix = std.mem.trimEnd(u8, prefix, "/\\");
        if (std.mem.startsWith(u8, p, clean_prefix) and p.len > clean_prefix.len) {
            const sep = p[clean_prefix.len];
            if (sep == '/' or sep == '\\') {
                p = p[clean_prefix.len + 1 ..];
                break;
            }
        }
    }
    while (std.mem.startsWith(u8, p, "./")) {
        p = p[2..];
    }
    if (p.len == 0) return null;
    if (p[0] == '/' or p[0] == '\\') return null;
    if (p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':') return null;
    if (std.mem.startsWith(u8, p, "../")) return null;
    return p;
}

fn add_location(
    arena: Allocator,
    locations: *std.ArrayList(failure_lines.FileLine),
    seen: *std.StringHashMapUnmanaged(void),
    fl: failure_lines.FileLine,
    strip_prefixes: []const []const u8,
) Allocator.Error!void {
    if (locations.items.len >= LOCATIONS_PER_STEP_MAX) return;
    const rel = normalize_repo_path(fl.path, strip_prefixes) orelse return;
    const key = try arena.print("{s}:{d}", .{ rel, fl.line });
    if (seen.contains(key)) return;
    try seen.put(arena, key, {});
    try locations.append(arena, .{ .path = rel, .line = fl.line });
}

const MergeLookup = struct {
    merge_commit: ?[]const u8,
    merge_subject: ?[]const u8,
    lane: []const u8,
};

fn blame_location(
    arena: Allocator,
    io: Io,
    repo: []const u8,
    rev: []const u8,
    path: []const u8,
    line: u32,
    merge_cache: *std.StringHashMapUnmanaged(MergeLookup),
) Allocator.Error!?BlameInfo {
    const line_spec = try arena.print("{d},{d}", .{ line, line });
    const r = try common.run(arena, io, &.{
        "git", "-C", repo, "blame", "-L", line_spec, "--porcelain", rev, "--", path,
    }, .{ .timeout_seconds = GIT_TIMEOUT_SECONDS });
    if (!r.ok()) return null;

    const parsed = parse_blame_porcelain(r.stdout) orelse return null;
    const merge_info = if (merge_cache.get(parsed.commit)) |hit| hit else blk: {
        const looked = try lookup_merge_commit(arena, io, repo, parsed.commit, rev);
        try merge_cache.put(arena, parsed.commit, looked);
        break :blk looked;
    };
    return .{
        .commit = parsed.commit,
        .author = parsed.author,
        .summary = parsed.summary,
        .merge_commit = merge_info.merge_commit,
        .merge_subject = merge_info.merge_subject,
        .lane = merge_info.lane,
    };
}

const PorcelainBlame = struct {
    commit: []const u8,
    author: []const u8,
    summary: []const u8,
};

pub fn parse_blame_porcelain(stdout: []const u8) ?PorcelainBlame {
    var it = std.mem.splitScalar(u8, stdout, '\n');
    const first = std.mem.trim(u8, it.next() orelse return null, "\r");
    const commit, _ = std.mem.cutScalar(u8, first, ' ') orelse return null;
    if (commit.len < 8) return null;
    if (all_zeros(commit)) return null;

    var author: []const u8 = "";
    var summary: []const u8 = "";
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "author ")) {
            author = line["author ".len..];
        } else if (std.mem.startsWith(u8, line, "summary ")) {
            summary = line["summary ".len..];
        }
    }
    return .{
        .commit = commit,
        .author = author,
        .summary = summary,
    };
}

fn all_zeros(s: []const u8) bool {
    for (s) |c| {
        if (c != '0') return false;
    }
    return s.len > 0;
}

fn lookup_merge_commit(
    arena: Allocator,
    io: Io,
    repo: []const u8,
    commit: []const u8,
    rev: []const u8,
) Allocator.Error!MergeLookup {
    const range = try arena.print("{s}..{s}", .{ commit, rev });
    const r = try common.run(arena, io, &.{
        "git",
        "-C",
        repo,
        "log",
        "--ancestry-path",
        "--merges",
        "--first-parent",
        "--reverse",
        "--format=%H%x09%s",
        range,
    }, .{ .timeout_seconds = GIT_TIMEOUT_SECONDS });
    if (!r.ok()) {
        return .{ .merge_commit = null, .merge_subject = null, .lane = LANE_MAIN_DIRECT };
    }
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        const merge_sha, const subject = std.mem.cutScalar(u8, line, '\t') orelse continue;
        // Verify commit was NOT already on the first parent before this merge.
        const first_parent = try arena.print("{s}^1", .{merge_sha});
        const anc = try common.run(arena, io, &.{
            "git", "-C", repo, "merge-base", "--is-ancestor", commit, first_parent,
        }, .{ .timeout_seconds = GIT_TIMEOUT_SECONDS });
        if (anc.ok()) {
            return .{ .merge_commit = null, .merge_subject = null, .lane = LANE_MAIN_DIRECT };
        }
        const lane = try parse_lane_from_merge_subject(arena, merge_sha, subject);
        return .{
            .merge_commit = merge_sha,
            .merge_subject = subject,
            .lane = lane,
        };
    }
    return .{ .merge_commit = null, .merge_subject = null, .lane = LANE_MAIN_DIRECT };
}

pub fn parse_lane_from_merge_subject(
    arena: Allocator,
    merge_sha: []const u8,
    subject: []const u8,
) Allocator.Error![]const u8 {
    if (extract_single_quoted_after(subject, "Merge branch '")) |name| return name;
    if (extract_single_quoted_after(subject, "Merge remote-tracking branch '")) |name| return name;
    if (extract_single_quoted_after(subject, "Merge commit '")) |name| return name;
    if (std.mem.startsWith(u8, subject, "Merge commit ")) {
        const rest = subject["Merge commit ".len..];
        const tok = if (std.mem.findScalar(u8, rest, ' ')) |sp| rest[0..sp] else rest;
        if (tok.len > 0) return tok;
    }
    if (std.mem.startsWith(u8, subject, "Merge pull request #")) {
        if (std.mem.find(u8, subject, " from ")) |pos| {
            const rest = subject[pos + " from ".len ..];
            const tok = if (std.mem.findScalar(u8, rest, ' ')) |sp| rest[0..sp] else rest;
            if (tok.len > 0) return tok;
        }
    }
    const short_len = @min(merge_sha.len, 8);
    return try arena.print("merge {s}", .{merge_sha[0..short_len]});
}

fn extract_single_quoted_after(subject: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, subject, prefix)) return null;
    const rest = subject[prefix.len..];
    const end = std.mem.findScalar(u8, rest, '\'') orelse return null;
    return if (end > 0) rest[0..end] else null;
}

fn group_by_lane(
    arena: Allocator,
    steps: []const StepReport,
) Allocator.Error![]const LaneGroup {
    const GroupBuilder = struct {
        lane: []const u8,
        merge_commit: ?[]const u8,
        merge_subject: ?[]const u8,
        locations: std.ArrayList(LaneLocation) = .empty,
    };
    var groups: std.ArrayList(GroupBuilder) = .empty;
    var index_by_lane: std.StringHashMapUnmanaged(usize) = .empty;

    for (steps) |step| {
        for (step.locations) |loc| {
            const g_idx = if (index_by_lane.get(loc.lane)) |idx| idx else blk: {
                const idx = groups.items.len;
                try groups.append(arena, .{
                    .lane = loc.lane,
                    .merge_commit = loc.merge_commit,
                    .merge_subject = loc.merge_subject,
                });
                try index_by_lane.put(arena, loc.lane, idx);
                break :blk idx;
            };
            try groups.items[g_idx].locations.append(arena, .{
                .path = loc.path,
                .line = loc.line,
                .commit = loc.commit,
                .author = loc.author,
                .summary = loc.summary,
                .step = step.name,
            });
        }
    }

    var out: std.ArrayList(LaneGroup) = .empty;
    for (groups.items) |g| {
        try out.append(arena, .{
            .lane = g.lane,
            .merge_commit = g.merge_commit,
            .merge_subject = g.merge_subject,
            .locations = g.locations.items,
        });
    }
    return out.items;
}

fn short_sha(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 8)];
}

fn format_triage_txt(arena: Allocator, report: TriageReport) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const base = std.fs.path.basename(std.mem.trimEnd(u8, report.out_dir, "/\\"));
    w.print("gate triage: {s} rev {s}\n", .{ base, short_sha(report.rev) }) catch
        return error.OutOfMemory;
    w.print("failed steps: {d}", .{report.failed_steps.len}) catch return error.OutOfMemory;
    if (report.failed_steps.len > 0) {
        w.writeAll(" (") catch return error.OutOfMemory;
        for (report.failed_steps, 0..) |step, i| {
            if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(step.name) catch return error.OutOfMemory;
        }
        w.writeAll(")") catch return error.OutOfMemory;
    }
    w.writeAll("\n") catch return error.OutOfMemory;
    if (report.blames_capped) {
        w.print("note: blame limit ({d}) reached\n", .{BLAMES_MAX}) catch
            return error.OutOfMemory;
    }

    if (report.lanes.len > 0) {
        w.writeAll("\n== Suspected lanes ==\n") catch return error.OutOfMemory;
        for (report.lanes) |lane| {
            w.print("lane: {s}\n", .{lane.lane}) catch return error.OutOfMemory;
            if (lane.merge_commit) |mc| {
                w.print("  merge: {s} {s}\n", .{
                    short_sha(mc),
                    lane.merge_subject orelse "",
                }) catch return error.OutOfMemory;
            }
            for (lane.locations) |loc| {
                if (loc.commit) |c| {
                    w.print("  {s}:{d} -> {s} ({s}): {s} [{s}]\n", .{
                        loc.path,
                        loc.line,
                        short_sha(c),
                        loc.author orelse "",
                        loc.summary orelse "",
                        loc.step,
                    }) catch return error.OutOfMemory;
                } else {
                    w.print("  {s}:{d} -> unblamed [{s}]\n", .{
                        loc.path,
                        loc.line,
                        loc.step,
                    }) catch return error.OutOfMemory;
                }
            }
        }
    }

    for (report.failed_steps) |step| {
        w.print("\n== Step: {s} ({s}) ==\n", .{ step.name, step.status }) catch
            return error.OutOfMemory;
        if (step.log_missing) {
            w.writeAll("  log missing\n") catch return error.OutOfMemory;
            continue;
        }
        if (step.log_truncated) {
            w.print("  note: log truncated at {d} bytes\n", .{LOG_BYTES_MAX}) catch
                return error.OutOfMemory;
        }
        if (step.failing_tests.len > 0) {
            w.print("failing tests ({d}):\n", .{step.failing_tests.len}) catch
                return error.OutOfMemory;
            for (step.failing_tests) |t| {
                w.print("  {s}\n", .{t}) catch return error.OutOfMemory;
            }
        }
        if (step.errors.len > 0) {
            w.print("errors ({d}):\n", .{step.errors.len}) catch return error.OutOfMemory;
            for (step.errors) |e| {
                w.print("  {s}\n", .{e}) catch return error.OutOfMemory;
            }
        }
        if (step.leaks.len > 0) {
            w.print("leaks ({d}):\n", .{step.leaks.len}) catch return error.OutOfMemory;
            for (step.leaks) |l| {
                w.print("  {s}\n", .{l}) catch return error.OutOfMemory;
            }
        }
        if (step.locations.len > 0) {
            w.print("locations ({d}):\n", .{step.locations.len}) catch return error.OutOfMemory;
            for (step.locations) |loc| {
                if (loc.commit) |c| {
                    if (loc.merge_commit) |mc| {
                        w.print("  {s}:{d} -> {s} {s} | merge {s} ({s})\n", .{
                            loc.path,
                            loc.line,
                            short_sha(c),
                            loc.summary orelse "",
                            short_sha(mc),
                            loc.lane,
                        }) catch return error.OutOfMemory;
                    } else {
                        w.print("  {s}:{d} -> {s} {s} ({s})\n", .{
                            loc.path,
                            loc.line,
                            short_sha(c),
                            loc.summary orelse "",
                            loc.lane,
                        }) catch return error.OutOfMemory;
                    }
                } else {
                    w.print("  {s}:{d} -> unblamed\n", .{ loc.path, loc.line }) catch
                        return error.OutOfMemory;
                }
            }
        }
    }

    const written = out.written();
    if (written.len <= OUTPUT_BYTES_MAX) return written;
    const suffix = "\n[truncated]\n";
    const keep = OUTPUT_BYTES_MAX - suffix.len;
    return try arena.print("{s}{s}", .{ written[0..keep], suffix });
}

fn format_triage_json(arena: Allocator, report: TriageReport) Allocator.Error![]const u8 {
    const raw = std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 }) catch
        return error.OutOfMemory;
    if (raw.len <= OUTPUT_BYTES_MAX) return raw;
    // If oversized, drop verbose errors/locations so triage.json stays valid JSON under the cap.
    const compact: TriageReport = .{
        .out_dir = report.out_dir,
        .rev = report.rev,
        .failed_steps = &.{},
        .lanes = report.lanes,
        .blames_count = report.blames_count,
        .blames_capped = true,
    };
    const fallback = std.json.Stringify.valueAlloc(arena, compact, .{}) catch
        return error.OutOfMemory;
    return fallback[0..@min(fallback.len, OUTPUT_BYTES_MAX)];
}

fn run_git_checked(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    argv: []const []const u8,
) ![]const u8 {
    const r = try common.run(arena, io, argv, .{
        .cwd = cwd,
        .timeout_seconds = GIT_TIMEOUT_SECONDS,
    });
    if (!r.ok()) {
        std.debug.print("git failed: {s}\n{s}\n", .{ r.failure orelse "", r.stderr });
        return error.GitFailed;
    }
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

test "triage: fixture gate folder lists failing test, error file:line, leak and blamed lane" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try common.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const repo = try common.join(arena, &.{ root, "repo" });
    const gate_dir = try common.join(arena, &.{ root, "gate-deadbeef" });
    const src_dir = try common.join(arena, &.{ repo, "src" });

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);
    try cwd.createDirPath(io, gate_dir);

    _ = try run_git_checked(arena, io, repo, &.{ "git", "init", "-b", "main" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "config", "user.name", "Test User" });
    _ = try run_git_checked(arena, io, repo, &.{
        "git", "config", "user.email", "test@example.com",
    });

    const sample_path = try common.join(arena, &.{ src_dir, "sample.zig" });
    try cwd.writeFile(io, .{
        .sub_path = sample_path,
        .data = "pub fn add(a: u32, b: u32) u32 {\n    return a + b;\n}\n",
    });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "add", "src/sample.zig" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "commit", "-m", "Base commit" });

    _ = try run_git_checked(arena, io, repo, &.{ "git", "checkout", "-b", "ymir/lane-alpha" });
    try cwd.writeFile(io, .{
        .sub_path = sample_path,
        .data = "pub fn add(a: u32, b: u32) u32 {\n    return a + @as(usize, b);\n}\n",
    });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "add", "src/sample.zig" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "commit", "-m", "Break add signature" });
    const blamed_sha = try run_git_checked(arena, io, repo, &.{ "git", "rev-parse", "HEAD" });

    _ = try run_git_checked(arena, io, repo, &.{ "git", "checkout", "main" });
    _ = try run_git_checked(arena, io, repo, &.{
        "git", "merge", "--no-ff", "ymir/lane-alpha", "-m", "Merge branch 'ymir/lane-alpha'",
    });
    const merge_sha = try run_git_checked(arena, io, repo, &.{ "git", "rev-parse", "HEAD" });

    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ gate_dir, "summary.txt" }),
        .data = "fetch exit 0\ntest exit 1\nDONE\n",
    });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ gate_dir, "env.txt" }),
        .data = try arena.print("zig /bin/zig 0.17.1 rev {s}\n", .{merge_sha[0..8]}),
    });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ gate_dir, "test.log" }),
        .data = "src/sample.zig:2:16: error: expected type 'u32', found 'usize'\n" ++
            "    return a + b;\n" ++
            "               ^\n" ++
            "error: 'sample.test.adds two numbers' failed:\n" ++
            "error(gpa): memory address 0x100 leaked:\n" ++
            "Build Summary: 0/2 steps succeeded; 1 failed\n",
    });

    try triage_dir(arena, io, .{
        .out_dir = gate_dir,
        .repo = repo,
        .rev = merge_sha,
    });

    const txt_path = try common.join(arena, &.{ gate_dir, "triage.txt" });
    const txt = (try common.read_or_null(arena, io, cwd, txt_path)).?;

    try std.testing.expect(std.mem.find(u8, txt, "adds two numbers") != null);
    try std.testing.expect(std.mem.find(u8, txt, "src/sample.zig:2") != null);
    try std.testing.expect(std.mem.find(u8, txt, "memory address 0x100 leaked") != null);
    try std.testing.expect(std.mem.find(u8, txt, blamed_sha[0..8]) != null);
    try std.testing.expect(std.mem.find(u8, txt, merge_sha[0..8]) != null);
    try std.testing.expect(std.mem.find(u8, txt, "ymir/lane-alpha") != null);

    const json_path = try common.join(arena, &.{ gate_dir, "triage.json" });
    const json_bytes = (try common.read_or_null(arena, io, cwd, json_path)).?;
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, json_bytes, .{});
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 1), obj.get("failed_steps").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), obj.get("lanes").?.array.items.len);
}

test "triage: direct commit on main is not attributed to a later merge" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try common.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const repo = try common.join(arena, &.{ root, "repo" });
    const gate_dir = try common.join(arena, &.{ root, "gate-11223344" });
    const src_dir = try common.join(arena, &.{ repo, "src" });

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, src_dir);
    try cwd.createDirPath(io, gate_dir);

    _ = try run_git_checked(arena, io, repo, &.{ "git", "init", "-b", "main" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "config", "user.name", "Test User" });
    _ = try run_git_checked(arena, io, repo, &.{
        "git", "config", "user.email", "test@example.com",
    });

    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ src_dir, "direct.zig" }),
        .data = "pub const x: u32 = 1;\n",
    });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "add", "src/direct.zig" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "commit", "-m", "Direct on main" });
    const direct_sha = try run_git_checked(arena, io, repo, &.{ "git", "rev-parse", "HEAD" });

    _ = try run_git_checked(arena, io, repo, &.{ "git", "checkout", "-b", "ymir/other-lane" });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ src_dir, "other.zig" }),
        .data = "pub const y: u32 = 2;\n",
    });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "add", "src/other.zig" });
    _ = try run_git_checked(arena, io, repo, &.{ "git", "commit", "-m", "Unrelated lane" });

    _ = try run_git_checked(arena, io, repo, &.{ "git", "checkout", "main" });
    _ = try run_git_checked(arena, io, repo, &.{
        "git", "merge", "--no-ff", "ymir/other-lane", "-m", "Merge branch 'ymir/other-lane'",
    });
    const head_sha = try run_git_checked(arena, io, repo, &.{ "git", "rev-parse", "HEAD" });

    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ gate_dir, "summary.txt" }),
        .data = "test exit 1\nDONE\n",
    });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ gate_dir, "test.log" }),
        .data = "src/direct.zig:1:20: error: bad value\n",
    });

    try triage_dir(arena, io, .{
        .out_dir = gate_dir,
        .repo = repo,
        .rev = head_sha,
    });

    const txt = (try common.read_or_null(
        arena,
        io,
        cwd,
        try common.join(arena, &.{ gate_dir, "triage.txt" }),
    )).?;
    try std.testing.expect(std.mem.find(u8, txt, direct_sha[0..8]) != null);
    try std.testing.expect(std.mem.find(u8, txt, LANE_MAIN_DIRECT) != null);
    try std.testing.expect(std.mem.find(u8, txt, "ymir/other-lane") == null);
}

test "triage: lane name extraction and summary parsing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "ymir/yw_9836926922597e3d",
        try parse_lane_from_merge_subject(
            arena,
            "42cb75d9b",
            "Merge branch 'ymir/yw_9836926922597e3d' (KEEP-S9)",
        ),
    );
    try std.testing.expectEqualStrings(
        "refs/lanes/diffstale",
        try parse_lane_from_merge_subject(
            arena,
            "8aa57dca2",
            "Merge commit refs/lanes/diffstale into main",
        ),
    );
    try std.testing.expectEqualStrings(
        "refs/lanes/orch3",
        try parse_lane_from_merge_subject(
            arena,
            "38da06fcb",
            "Merge commit 'refs/lanes/orch3' into int/1203-w8",
        ),
    );
    try std.testing.expectEqualStrings(
        "merge 12345678",
        try parse_lane_from_merge_subject(arena, "1234567890abcdef", "Custom merge message"),
    );

    const entries = try parse_summary(
        arena,
        "fetch exit 0\ntest exit 1\n" ++
            "doc_check crashed 0xC0000005\nfmt not started: FileNotFound\nDONE\n",
    );
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqual(StepStatusKind.passed, entries[0].kind);
    try std.testing.expectEqual(StepStatusKind.exited, entries[1].kind);
    try std.testing.expectEqual(StepStatusKind.crashed, entries[2].kind);
    try std.testing.expectEqual(StepStatusKind.not_started, entries[3].kind);
}

test "triage: cli options parse flags and reject invalid usage" {
    const ok = try parse_cli_options(&.{
        "gate_triage", "--repo", "/tmp/r", "--rev", "abc12345", "/tmp/gate-abc",
    });
    try std.testing.expectEqualStrings("/tmp/gate-abc", ok.out_dir);
    try std.testing.expectEqualStrings("/tmp/r", ok.repo.?);
    try std.testing.expectEqualStrings("abc12345", ok.rev.?);

    try std.testing.expectError(error.Usage, parse_cli_options(&.{"gate_triage"}));
    try std.testing.expectError(error.Usage, parse_cli_options(&.{ "gate_triage", "a", "b" }));
    try std.testing.expectError(error.Usage, parse_cli_options(&.{ "gate_triage", "--repo" }));
}

test "triage: passing summary and missing log stay valid" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try common.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const pass_dir = try common.join(arena, &.{ root, "gate-00001111" });
    const miss_dir = try common.join(arena, &.{ root, "gate-22223333" });

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, pass_dir);
    try cwd.createDirPath(io, miss_dir);

    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ pass_dir, "summary.txt" }),
        .data = "fetch exit 0\nfmt exit 0\nDONE\n",
    });
    try triage_dir(arena, io, .{ .out_dir = pass_dir, .repo = "", .rev = "00001111" });
    const pass_txt = (try common.read_or_null(
        arena,
        io,
        cwd,
        try common.join(arena, &.{ pass_dir, "triage.txt" }),
    )).?;
    try std.testing.expect(std.mem.find(u8, pass_txt, "failed steps: 0") != null);

    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ miss_dir, "summary.txt" }),
        .data = "doc_check exit 1\nDONE\n",
    });
    try triage_dir(arena, io, .{ .out_dir = miss_dir, .repo = "", .rev = "22223333" });
    const miss_txt = (try common.read_or_null(
        arena,
        io,
        cwd,
        try common.join(arena, &.{ miss_dir, "triage.txt" }),
    )).?;
    try std.testing.expect(std.mem.find(u8, miss_txt, "log missing") != null);
}
