//! Lane-check planning for `steps{}`: resolves the project check, changed files against the
//! merge base for formatting checks, filtered test commands, and structured failure lines.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const checks_config = @import("checks_config.zig");
const check_config = @import("../checks/config.zig");
const test_report = @import("test_report.zig");
const risk_review = @import("../subagent/risk_review.zig");
const failure_lines = @import("../harness/failure_lines.zig");
const build_gate = @import("../harness/build_gate.zig");

const SPACE = " \t\r\n\x0b\x0c";
/// Most changed files collected for formatting checks.
pub const CHANGED_FILES_MAX: usize = 512;
/// Most failure lines extracted from a failed step's output.
pub const FAILURE_LINES_MAX: usize = failure_lines.FAILURE_LINES_MAX;
/// Maximum byte length accepted from a `.ymir/checks.json` `"plan"` command's JSON output.
pub const PLAN_BYTES_MAX: usize = 64 * 1024;
/// Maximum number of derived test filter names (filters + contracts) accepted from a plan.
pub const PLAN_FILTERS_MAX: usize = 128;
/// Maximum byte length of a single derived test filter name.
pub const PLAN_FILTER_NAME_MAX: usize = 256;

pub const PlanFiltersResult = union(enum) {
    filters: []const []const u8,
    err: []const u8,
};

pub const ChangedResult = union(enum) {
    files: []const []const u8,
    err: []const u8,
};

pub const CheckPlan = union(enum) {
    command: []const u8,
    tool_check,
    missing: []const u8,
};

pub const FmtPlan = union(enum) {
    command: struct {
        cmd: []const u8,
        files: u32,
    },
    clean: struct {
        cmd: []const u8,
        files: u32,
    },
    err: []const u8,
};

pub const TestsPlan = union(enum) {
    runner: struct {
        cmd: []const u8,
    },
    zig_command: []const u8,
    missing: []const u8,
};

pub fn has_file(io: ?Io, root: []const u8, sub_path: []const u8) bool {
    const io_val = io orelse return false;
    if (root.len == 0) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, sub_path }) catch return false;
    _ = Io.Dir.cwd().statFile(io_val, full, .{}) catch return false;
    return true;
}

/// Resolves the project check step in priority order:
/// 1. Caller's string override (`check="cmd"`)
/// 2. `.ymir/checks.json` runner `"check"`
/// 3. `.ymir/checks.json` `"checks"` enabled entry with a non-empty `run` command
/// 4. `zig build check` when `build.zig` is present
/// 5. Catalog `check` tool when available
pub fn resolve_check(
    arena: Allocator,
    io: ?Io,
    root: []const u8,
    cfg: checks_config.Config,
    override: ?[]const u8,
    has_check_tool: bool,
) Allocator.Error!CheckPlan {
    if (override) |cmd| {
        const trimmed = std.mem.trim(u8, cmd, SPACE);
        if (trimmed.len > 0) return .{ .command = trimmed };
    }
    if (cfg.runner("check")) |r| {
        if (r.run.len > 0) {
            return .{ .command = try checks_config.words(arena, r, &.{}, &.{}) };
        }
    }
    if (io) |io_val| {
        if (cfg.files.len > 0) {
            const empty_lang: @import("../settings/languages.zig").Table = .{};
            const checkers = try check_config.load(arena, io_val, &empty_lang, cfg.files);
            for (checkers) |checker| {
                if (!checker.enabled or checker.run.len == 0) continue;
                var has_placeholder = false;
                for (checker.run) |word| {
                    if (std.mem.findScalar(u8, word, '{') != null) {
                        has_placeholder = true;
                        break;
                    }
                }
                if (has_placeholder) continue;
                const synth: checks_config.Runner = .{ .id = checker.id, .run = checker.run };
                return .{ .command = try checks_config.words(arena, &synth, &.{}, &.{}) };
            }
        }
    }
    if (has_file(io, root, "build.zig")) {
        return .{ .command = "zig build check" };
    }
    if (has_check_tool) return .tool_check;
    return .{ .missing = "steps: no project check configured " ++
        "(no build.zig and no \"check\" runner in .ymir/checks.json)" };
}

/// Resolves the format-check step on changed files against the merge base.
pub fn resolve_fmt(
    arena: Allocator,
    io: ?Io,
    root: []const u8,
    cfg: checks_config.Config,
    override: ?[]const u8,
    base_override: []const u8,
    subagent_base: []const u8,
) Allocator.Error!FmtPlan {
    if (override) |cmd| {
        const trimmed = std.mem.trim(u8, cmd, SPACE);
        if (trimmed.len > 0) return .{ .command = .{ .cmd = trimmed, .files = 0 } };
    }
    const changed = switch (try changed_files(arena, io, root, base_override, subagent_base)) {
        .files => |files| files,
        .err => |why| return .{ .err = why },
    };
    if (cfg.runner("fmt")) |r| {
        if (r.run.len > 0) {
            var takes_args = false;
            for (r.run) |w| {
                if (std.mem.eql(u8, w, "{args}")) {
                    takes_args = true;
                    break;
                }
            }
            if (takes_args and changed.len == 0) {
                const base_cmd = try checks_config.words(arena, r, &.{}, &.{});
                return .{ .clean = .{
                    .cmd = try arena.print("{s} (no changed files)", .{base_cmd}),
                    .files = 0,
                } };
            }
            return .{ .command = .{
                .cmd = try checks_config.words(arena, r, changed, &.{}),
                .files = @intCast(changed.len),
            } };
        }
    }
    var zig_files: std.ArrayList([]const u8) = .empty;
    for (changed) |path| {
        if (std.mem.endsWith(u8, path, ".zig")) {
            try zig_files.append(arena, path);
        }
    }
    const is_zig = has_file(io, root, "build.zig") or zig_files.items.len > 0;
    if (!is_zig) {
        return .{ .clean = .{ .cmd = "fmt (no formatter configured)", .files = 0 } };
    }
    if (zig_files.items.len == 0) {
        return .{ .clean = .{ .cmd = "zig fmt --check (no changed .zig files)", .files = 0 } };
    }
    var cmd: std.ArrayList(u8) = .empty;
    try cmd.appendSlice(arena, "zig fmt --check");
    for (zig_files.items) |path| {
        try cmd.append(arena, ' ');
        try cmd.appendSlice(arena, try checks_config.shell_quote(arena, path));
    }
    return .{ .command = .{
        .cmd = cmd.items,
        .files = @intCast(zig_files.items.len),
    } };
}

/// Resolves the tests step: configured `.ymir/checks.json` `"tests"` runner, or `zig build test`
/// with `--summary all` and `-Dfilter=...` for each caller filter.
pub fn resolve_tests(
    arena: Allocator,
    io: ?Io,
    root: []const u8,
    cfg: checks_config.Config,
    packages: []const []const u8,
    filters: []const []const u8,
) Allocator.Error!TestsPlan {
    if (cfg.runner("tests")) |r| {
        if (r.run.len > 0) {
            return .{ .runner = .{ .cmd = try checks_config.words(arena, r, packages, filters) } };
        }
    }
    if (has_file(io, root, "build.zig")) {
        var cmd: std.ArrayList(u8) = .empty;
        try cmd.appendSlice(arena, "zig build test --summary all");
        for (filters) |filter| {
            const trimmed = std.mem.trim(u8, filter, SPACE);
            if (trimmed.len == 0) continue;
            try cmd.appendSlice(arena, " -Dfilter=");
            try cmd.appendSlice(arena, try checks_config.shell_quote(arena, trimmed));
        }
        return .{ .zig_command = cmd.items };
    }
    return .{ .missing = "steps: no tests runner configured " ++
        "(no build.zig and no \"tests\" runner in .ymir/checks.json)" };
}

/// Parses the JSON output of a project `"plan"` command and returns deduplicated filters and
/// contract filters, enforcing `PLAN_BYTES_MAX`, `PLAN_FILTERS_MAX` and `PLAN_FILTER_NAME_MAX`.
pub fn parse_plan_json(
    arena: Allocator,
    raw: []const u8,
) Allocator.Error!PlanFiltersResult {
    if (raw.len > PLAN_BYTES_MAX) {
        return .{ .err = try arena.print(
            "steps: plan output exceeds {d} bytes",
            .{PLAN_BYTES_MAX},
        ) };
    }
    const trimmed = std.mem.trim(u8, raw, SPACE);
    if (trimmed.len == 0) {
        return .{ .err = "steps: plan returned empty output" };
    }
    const root = try parse_plan_object(arena, trimmed) orelse {
        return .{ .err = "steps: plan output is not valid JSON" };
    };
    const filters_val = root.object.get("filters");
    const contracts_val = root.object.get("contracts");
    if (filters_val == null and contracts_val == null) {
        return .{ .err = "steps: plan JSON has no \"filters\" or \"contracts\"" };
    }
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (filters_val) |v| {
        if (try collect_plan_names(arena, "filters", v, &seen, &out)) |err_msg| {
            return .{ .err = err_msg };
        }
    }
    if (contracts_val) |v| {
        if (try collect_plan_names(arena, "contracts", v, &seen, &out)) |err_msg| {
            return .{ .err = err_msg };
        }
    }
    return .{ .filters = out.items };
}

fn parse_plan_object(arena: Allocator, trimmed: []const u8) Allocator.Error!?std.json.Value {
    const whole = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        trimmed,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (whole) |v| {
        if (v == .object) return v;
    }
    // Fallback when build stderr lines precede or follow a single-line JSON object.
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| {
        const candidate = std.mem.trim(u8, line, SPACE);
        if (candidate.len < 2 or candidate[0] != '{' or candidate[candidate.len - 1] != '}') {
            continue;
        }
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            candidate,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (parsed == .object) return parsed;
    }
    return null;
}

fn collect_plan_names(
    arena: Allocator,
    field_name: []const u8,
    val: std.json.Value,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    if (val != .array) {
        return try arena.print("steps: plan \"{s}\" must be an array", .{field_name});
    }
    for (val.array.items) |item| {
        if (item != .string) {
            return try arena.print("steps: plan \"{s}\" item must be a string", .{field_name});
        }
        const name = std.mem.trim(u8, item.string, SPACE);
        if (name.len == 0) continue;
        if (name.len > PLAN_FILTER_NAME_MAX) {
            return try arena.print(
                "steps: plan filter exceeds {d} bytes",
                .{PLAN_FILTER_NAME_MAX},
            );
        }
        const gop = try seen.getOrPut(arena, name);
        if (gop.found_existing) continue;
        if (out.items.len >= PLAN_FILTERS_MAX) {
            return try arena.print(
                "steps: plan has more than {d} filters",
                .{PLAN_FILTERS_MAX},
            );
        }
        try out.append(arena, name);
    }
    return null;
}

/// Changed and untracked existing files in `root` relative to the merge base.
pub fn changed_files(
    arena: Allocator,
    io_opt: ?Io,
    root: []const u8,
    base_override: []const u8,
    subagent_base: []const u8,
) Allocator.Error!ChangedResult {
    const io = io_opt orelse return .{ .files = &.{} };
    if (root.len == 0) return .{ .files = &.{} };

    const fork = switch (try resolve_merge_base(arena, io, root, base_override, subagent_base)) {
        .commit => |sha| sha,
        .err => |why| return .{ .err = why },
        .none => return .{ .files = &.{} },
    };

    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (try risk_review.git(arena, io, root, &.{
        "diff", "--name-only", "-z", "--diff-filter=ACMR", "--no-renames", "--no-ext-diff", fork,
    })) |diff_out| {
        try collect_nul_paths(arena, io, root, diff_out, &seen, &out);
    }
    if (try risk_review.git(arena, io, root, &.{
        "ls-files", "--others", "--exclude-standard", "-z",
    })) |untracked| {
        try collect_nul_paths(arena, io, root, untracked, &seen, &out);
    }
    std.mem.sort([]const u8, out.items, {}, less_str);
    return .{ .files = out.items };
}

const BaseResult = union(enum) { commit: []const u8, err: []const u8, none };

fn resolve_merge_base(
    arena: Allocator,
    io: Io,
    root: []const u8,
    base_override: []const u8,
    subagent_base: []const u8,
) Allocator.Error!BaseResult {
    if (base_override.len > 0) {
        if (try merge_base_of(arena, io, root, base_override)) |sha| return .{ .commit = sha };
        if (try rev_parse(arena, io, root, base_override)) |sha| return .{ .commit = sha };
        return .{ .err = try arena.print(
            "steps: fmt: cannot resolve merge-base with {s}",
            .{base_override},
        ) };
    }
    if (subagent_base.len > 0) {
        if (try merge_base_of(arena, io, root, subagent_base)) |sha| return .{ .commit = sha };
    }
    if (try linked_main_head(arena, io, root)) |main_head| {
        if (try merge_base_of(arena, io, root, main_head)) |sha| return .{ .commit = sha };
    }
    for ([_][]const u8{ "main", "master" }) |candidate| {
        if (try merge_base_of(arena, io, root, candidate)) |sha| return .{ .commit = sha };
    }
    if (try rev_parse(arena, io, root, "HEAD")) |sha| return .{ .commit = sha };
    return .none;
}

fn merge_base_of(
    arena: Allocator,
    io: Io,
    root: []const u8,
    ref: []const u8,
) Allocator.Error!?[]const u8 {
    const args = [_][]const u8{ "merge-base", "--", ref, "HEAD" };
    const out = (try risk_review.git(arena, io, root, &args)) orelse return null;
    const sha = std.mem.trim(u8, out, SPACE);
    return if (sha.len > 0) sha else null;
}

fn rev_parse(
    arena: Allocator,
    io: Io,
    root: []const u8,
    ref: []const u8,
) Allocator.Error!?[]const u8 {
    const args = [_][]const u8{ "rev-parse", "--verify", "--quiet", ref };
    const out = (try risk_review.git(arena, io, root, &args)) orelse return null;
    const sha = std.mem.trim(u8, out, SPACE);
    return if (sha.len > 0) sha else null;
}

fn linked_main_head(arena: Allocator, io: Io, root: []const u8) Allocator.Error!?[]const u8 {
    const own = (try risk_review.git(arena, io, root, &.{
        "rev-parse", "--path-format=absolute", "--git-common-dir", "--abbrev-ref", "HEAD",
    })) orelse return null;
    var lines = std.mem.tokenizeAny(u8, own, "\r\n");
    const common = lines.next() orelse return null;
    const own_branch = lines.next() orelse "";
    const git_dir = try arena.print("--git-dir={s}", .{common});
    const main_out = (try risk_review.git(arena, io, root, &.{
        git_dir, "rev-parse", "HEAD", "--abbrev-ref", "HEAD",
    })) orelse return null;
    var main_lines = std.mem.tokenizeAny(u8, main_out, "\r\n");
    const main_head = main_lines.next() orelse return null;
    const main_branch = main_lines.next() orelse "";
    if (own_branch.len > 0 and std.mem.eql(u8, own_branch, main_branch)) return null;
    return if (main_head.len > 0) main_head else null;
}

fn collect_nul_paths(
    arena: Allocator,
    io: Io,
    root: []const u8,
    listing: []const u8,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, listing, 0);
    while (it.next()) |raw| {
        if (out.items.len >= CHANGED_FILES_MAX) break;
        const path = std.mem.trim(u8, raw, SPACE);
        if (path.len == 0) continue;
        if (!has_file(io, root, path)) continue;
        const gop = try seen.getOrPut(arena, path);
        if (!gop.found_existing) try out.append(arena, path);
    }
}

fn less_str(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Failure lines from a failed step, capped at `FAILURE_LINES_MAX`.
pub const failure_lines_of_text = failure_lines.failure_lines_of_text;

/// Structured failure lines from a parsed test report, falling back to output lines if needed.
pub fn failure_lines_of_report(
    arena: Allocator,
    report: test_report.Report,
    fallback_text: []const u8,
) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (report.failures) |f| {
        if (lines.items.len >= FAILURE_LINES_MAX) break;
        const line = if (f.path.len > 0 and f.line > 0 and f.message.len > 0)
            try arena.print("{s}:{d}: {s}: {s}", .{ f.path, f.line, f.name, f.message })
        else if (f.message.len > 0)
            try arena.print("{s}: {s}", .{ f.name, f.message })
        else if (f.log_excerpt.len > 0)
            f.log_excerpt
        else
            f.name;
        try lines.append(arena, line);
    }
    if (lines.items.len > 0) return lines.items;
    return failure_lines_of_text(arena, fallback_text);
}

/// One environment assignment passed via `env = {K = V}` on `steps{}` or `tools.bash{}`.
pub const EnvEntry = struct {
    key: []const u8,
    val: []const u8,
};

/// True when `name` matches `[A-Za-z_][A-Za-z0-9_]*`.
pub fn is_valid_env_name(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

/// Quotes `s` as one single-quoted POSIX shell word; never expands `$`, backticks or globs.
pub fn shell_quote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, ch);
    }
    try out.append(arena, '\'');
    return out.items;
}

fn env_key_less(_: void, a: EnvEntry, b: EnvEntry) bool {
    return std.mem.lessThan(u8, a.key, b.key);
}

/// Composes the exact shell command admitted by policy/bash.zig and run by bash:
/// `cd 'DIR' && K1='V1' K2='V2' COMMAND` (omitting `cd` or env prefix when absent).
/// `env` entries are sorted by key for deterministic admission and auditing.
pub fn compose_bash_command(
    arena: Allocator,
    command: []const u8,
    dir: ?[]const u8,
    env: []const EnvEntry,
) Allocator.Error![]const u8 {
    if (dir == null and env.len == 0) return command;
    var out: std.ArrayList(u8) = .empty;
    if (dir) |d| {
        if (d.len > 0 and d[0] == '-') {
            try out.appendSlice(arena, "cd -- ");
        } else {
            try out.appendSlice(arena, "cd ");
        }
        try out.appendSlice(arena, try shell_quote(arena, d));
        try out.appendSlice(arena, " && ");
    }
    if (env.len > 0) {
        const sorted = try arena.dupe(EnvEntry, env);
        std.mem.sort(EnvEntry, sorted, {}, env_key_less);
        for (sorted) |entry| {
            try out.appendSlice(arena, entry.key);
            try out.append(arena, '=');
            try out.appendSlice(arena, try shell_quote(arena, entry.val));
            try out.append(arena, ' ');
        }
    }
    try out.appendSlice(arena, command);
    return out.items;
}

/// True when `line` is a shell `command not found` / `: not found` diagnostic.
pub fn is_not_found_line(line: []const u8) bool {
    return std.mem.find(u8, line, ": command not found") != null or
        std.mem.find(u8, line, ": not found") != null;
}

/// When a step exited 127 because its program was not found, returns a failure line naming
/// the program and the PATH folders that were tried, in place of `command not found`.
pub fn not_found_failure_line(
    arena: Allocator,
    exit_code: i64,
    output: []const u8,
    command: []const u8,
    path_env: []const u8,
) Allocator.Error!?[]const u8 {
    if (exit_code != 127) return null;
    var prog: []const u8 = "";
    var saw_not_found = false;
    var it = std.mem.splitScalar(u8, output, '\n');
    var scanned: usize = 0;
    while (it.next()) |raw| {
        if (scanned >= failure_lines.SCAN_LINES_MAX) break;
        scanned += 1;
        const line = std.mem.trim(u8, raw, "\r \t");
        const suffix_idx = std.mem.find(u8, line, ": command not found") orelse
            std.mem.find(u8, line, ": not found") orelse continue;
        saw_not_found = true;
        const prefix = std.mem.trim(u8, line[0..suffix_idx], " \t");
        if (std.mem.lastIndexOf(u8, prefix, ": ")) |sep| {
            prog = std.mem.trim(u8, prefix[sep + 2 ..], " \t");
        } else {
            prog = prefix;
        }
        if (prog.len > 0) break;
    }
    if (!saw_not_found) return null;
    if (prog.len == 0) {
        var words = std.mem.tokenizeAny(u8, command, SPACE);
        while (words.next()) |w| {
            if (std.mem.findScalar(u8, w, '=') != null) continue;
            prog = w;
            break;
        }
    }
    if (prog.len == 0) prog = "command";
    var folders: std.ArrayList(u8) = .empty;
    if (path_env.len == 0) {
        try folders.appendSlice(arena, "(empty)");
    } else {
        var pit = std.mem.splitScalar(u8, path_env, ':');
        var first = true;
        while (pit.next()) |seg| {
            if (!first) try folders.appendSlice(arena, ", ");
            first = false;
            try folders.appendSlice(arena, if (seg.len == 0) "." else seg);
        }
    }
    return try arena.print("{s}: not found in PATH ({s})", .{ prog, folders.items });
}

/// Replaces shell `command not found` lines with the PATH-aware diagnostic when applicable.
pub fn failure_lines_with_not_found(
    arena: Allocator,
    exit_code: i64,
    output: []const u8,
    command: []const u8,
    path_env: []const u8,
) Allocator.Error![]const []const u8 {
    const base = try failure_lines_of_text(arena, output);
    const nf = try not_found_failure_line(arena, exit_code, output, command, path_env) orelse
        return base;
    var out: std.ArrayList([]const u8) = .empty;
    var inserted = false;
    for (base) |line| {
        if (is_not_found_line(line)) {
            if (!inserted) {
                try out.append(arena, nf);
                inserted = true;
            }
            continue;
        }
        try out.append(arena, line);
    }
    if (!inserted) try out.insert(arena, 0, nf);
    return out.items;
}

/// Returns `"disk N GiB free"` only when free disk is below `build_gate.WARN_BYTES_DEFAULT`.
pub fn disk_warn_line(arena: Allocator, free_bytes_opt: ?u64) Allocator.Error!?[]const u8 {
    return build_gate.warn_line(arena, free_bytes_opt);
}

test "steps_lane: disk warning shows only below 16 GiB warn level" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect((try disk_warn_line(arena, null)) == null);
    try std.testing.expect((try disk_warn_line(arena, build_gate.WARN_BYTES_DEFAULT)) == null);
    try std.testing.expect((try disk_warn_line(arena, 20 * build_gate.GIB)) == null);
    const warn = (try disk_warn_line(arena, 11 * build_gate.GIB + 500)).?;
    try std.testing.expectEqualStrings("disk 11 GiB free", warn);
}

test "steps_lane: env name validation and bash command composition" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(is_valid_env_name("TMPDIR"));
    try std.testing.expect(is_valid_env_name("_a1"));
    try std.testing.expect(!is_valid_env_name(""));
    try std.testing.expect(!is_valid_env_name("1BAD"));
    try std.testing.expect(!is_valid_env_name("A-B"));
    try std.testing.expect(!is_valid_env_name("A=B"));
    const composed = try compose_bash_command(
        arena,
        "zig build check",
        "work/a'b",
        &.{ .{ .key = "Z", .val = "a $b" }, .{ .key = "A", .val = "1" } },
    );
    try std.testing.expectEqualStrings(
        "cd 'work/a'\\''b' && A='1' Z='a $b' zig build check",
        composed,
    );
}

test "steps_lane: parse_plan_json extracts deduplicated filters, contracts and enforces limits" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid JSON with filters + contracts + duplicate + stderr line.
    const mixed = "info: compiling verify_table\n" ++
        "{\"filters\":[\"a\",\"b\",\"a\"],\"contracts\":[\"b\",\"c\"]}\n";
    switch (try parse_plan_json(arena, mixed)) {
        .filters => |list| {
            try std.testing.expectEqual(@as(usize, 3), list.len);
            try std.testing.expectEqualStrings("a", list[0]);
            try std.testing.expectEqualStrings("b", list[1]);
            try std.testing.expectEqualStrings("c", list[2]);
        },
        .err => |why| {
            std.debug.print("unexpected err: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    }

    // Empty arrays are valid (diff touched no mapped area).
    switch (try parse_plan_json(arena, "{\"filters\":[],\"contracts\":[]}")) {
        .filters => |list| try std.testing.expectEqual(@as(usize, 0), list.len),
        .err => return error.TestUnexpectedResult,
    }

    // Missing keys and invalid JSON fail.
    try std.testing.expect((try parse_plan_json(arena, "{}")) == .err);
    try std.testing.expect((try parse_plan_json(arena, "not json")) == .err);
    try std.testing.expect((try parse_plan_json(arena, "{\"filters\":\"bad\"}")) == .err);

    // Output byte limit.
    const too_big = try arena.alloc(u8, PLAN_BYTES_MAX + 1);
    @memset(too_big, ' ');
    switch (try parse_plan_json(arena, too_big)) {
        .err => |why| try std.testing.expect(std.mem.find(u8, why, "exceeds") != null),
        .filters => return error.TestUnexpectedResult,
    }

    // Filter name byte limit.
    const long_name = try arena.alloc(u8, PLAN_FILTER_NAME_MAX + 1);
    @memset(long_name, 'x');
    const long_json = try arena.print("{{\"filters\":[\"{s}\"]}}", .{long_name});
    switch (try parse_plan_json(arena, long_json)) {
        .err => |why| try std.testing.expect(std.mem.find(u8, why, "exceeds") != null),
        .filters => return error.TestUnexpectedResult,
    }

    // Filter count limit.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "{\"filters\":[");
    for (0..PLAN_FILTERS_MAX + 1) |idx| {
        if (idx > 0) try many.append(arena, ',');
        try many.print(arena, "\"f{d}\"", .{idx});
    }
    try many.appendSlice(arena, "]}");
    switch (try parse_plan_json(arena, many.items)) {
        .err => |why| try std.testing.expect(std.mem.find(u8, why, "more than") != null),
        .filters => return error.TestUnexpectedResult,
    }
}
