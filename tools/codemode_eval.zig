//! Self-contained codemode validation and prompt questionnaire harness.
//!
//!   zig build codemode_eval -- --list
//!   zig build codemode_eval -- --prompt-stats [--dump-prompt PATH]
//!   zig build codemode_eval -- --suite probe|ymir|natural|replay|edit|oss|all
//!       [--task ID] [--dir PATH] [--model SPEC] [--thinking LEVEL] [--bin PATH]
//!       [--out DIR] [--repeats N] [--verify-graders]
//!
//! Stores portable validation tasks that run inside this checkout (`.`), plus `--dir PATH`
//! to target any other local repository on demand.
const std = @import("std");
const Io = std.Io;
const ymir_server = @import("ymir_server");
const desc_mod = ymir_server.codemode_description;
const oss = @import("codemode_eval_oss.zig");

const Suite = enum {
    probe,
    ymir,
    natural,
    replay,
};

const REPEATS_MAX: u32 = 10;

const ReplayTask = struct {
    id: []const u8,
    base_commit: []const u8,
    fix_commit: []const u8,
    grader_paths: []const []const u8,
    grade_filters: []const []const u8,
    prompt: []const u8,
};

const Task = struct {
    id: []const u8,
    suite: Suite,
    dir: []const u8,
    mode: []const u8,
    prompt: []const u8,
};

const TASKS = [_]Task{
    .{
        .id = "probe-collection-api",
        .suite = .probe,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\Do NOT inspect repository files, do NOT run tools, and do NOT execute scripts.
        \\Based SOLELY on your codemode tool description, write the exact minimal Lua codemode
        \\script you would send for EACH of the 6 tasks below, then add an "API friction:"
        \\section noting anything ambiguous, missing, or awkward (or "API friction: none").
        \\
        \\1. Find the 10 largest .zig files in src/ with >300 lines, returning only path and
        \\   lines sorted descending.
        \\2. In ui/ (excluding *_test.zig), aggregate all AST function calls by callee with
        \\   call count, distinct file count, and non-test call count (count_if), top 20 sorted
        \\   by call count desc.
        \\3. Find top-level functions in server/src/codemode/ that have zero AST calls anywhere
        \\   in server/src/ (using anti_join on name vs leaf).
        \\4. Search comments and strings for TODO/FIXME with a named capture (?<tag>TODO|FIXME)
        \\   across src/, excluding test files, and aggregate counts by tag and path.
        \\5. Safely rename AST references of old_helper to new_helper across server/src/
        \\   (excluding tests) and run check{} on the modified files in the same call.
        \\6. Query open items from db{from="backlog"} containing "[ui]", returning id and text,
        \\   first 20.
        ,
    },
    .{
        .id = "ymir-lazy-explore",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1-2 codemode calls, explain how lazy collection pushdown works in
        \\server/src/codemode/lazy_collection.zig: which sources are lazy, which Collection
        \\methods push down, and what forces materialization. Cite exact file:line facts and
        \\end with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-titan-calls",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call, find the top 15 called functions in ui/ (excluding *_test.zig)
        \\with call count, distinct file count, and total call count across ui/. Return a
        \\concise table and end with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-deadcode-join",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call, find top-level functions in server/src/codemode/ whose name never
        \\appears as a call leaf in server/src/ (excluding *_test.zig). Report total count,
        \\first 15 names with path:line, and end with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-multi-agg",
        .suite = .ymir,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\In 1 codemode call (leveraging shared-scan batching), compute:
        \\(a) file count and total lines grouped by ext across server/src/, top 5 by lines;
        \\(b) symbol definition counts grouped by kind across server/src/codemode/.
        \\End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "ymir-refactor-dry",
        .suite = .ymir,
        .dir = ".",
        .mode = "full",
        .prompt =
        \\Do NOT modify files on disk (pass dry=true on every edit/rename).
        \\In 1-2 codemode calls over server/src/codemode/, find references to `wrap_rows_as_collection`
        \\with symbols{kind="refs"} and run a DRY-RUN :rename("wrap_rows_v2", {dry=true})
        \\reporting exact files and edit counts. End with "API friction: <none or concrete issues>".
        ,
    },
    .{
        .id = "natural-ymir-deadcode",
        .suite = .natural,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\Which top-level functions in server/src/codemode/ are never called anywhere in
        \\server/src/ (excluding test files)? Report the total count and first 15 path:line
        \\examples.
        ,
    },
    .{
        .id = "natural-ymir-top-calls",
        .suite = .natural,
        .dir = ".",
        .mode = "read-only",
        .prompt =
        \\What are the 15 most frequently called functions in ui/ (excluding test files), with
        \\total call count and distinct file count for each?
        ,
    },
};

const REPLAY_TASKS = [_]ReplayTask{
    .{
        .id = "replay-regex-groups32",
        .base_commit = "85e068130",
        .fix_commit = "358672f14",
        .grader_paths = &.{"server/src/codemode/codemode_test.zig"},
        .grade_filters = &.{"comprehensive regex suite"},
        .prompt =
        \\Raise the native regex engine capture-group limit from 16 to 32 and fail cleanly
        \\with an explicit TooManyGroups error whenever a pattern defines more than 32
        \\capture groups instead of silently truncating them. Update the regex parser/VM,
        \\Lua regex bridge, codemode grep/read callers, and any help/prompt text mentioning
        \\the old 16-group cap. Verify with `zig build check -Dui=none` and
        \\`zig build test_server_unit -Dfixtures=false -Dfilter="comprehensive regex suite"`.
        ,
    },
    .{
        .id = "replay-repo-query-pushdown",
        .base_commit = "66510e436",
        .fix_commit = "fa2e2cbb1",
        .grader_paths = &.{
            "server/src/scout/repo_query_test.zig",
            "server/src/codemode/codemode_test.zig",
        },
        .grade_filters = &.{
            "repo_query collect, collect_distinct, and where.any with agg",
            "where_any and collect_distinct push down to repo_query",
        },
        .prompt =
        \\Fix a pushdown regression where `:where_any{...}` and `collect(...)` /
        \\`collect_distinct(...)` aggregations on `files{}` or `symbols{}` fall back out of
        \\`repo_query` and hit raw 4096-row truncation. Add `collect` and `collect_distinct`
        \\aggregation support (returning string lists) to `repo_query.zig` and push down
        \\`:where_any{...}` (including `within` normalization and semi/anti-join RHS) in
        \\`lazy_collection.zig` (and any needed scout/coordination glue) with zero leaks.
        \\Verify with `zig build check -Dui=none` and targeted `test_server_unit` runs.
        ,
    },
    .{
        .id = "replay-file-query-regex",
        .base_commit = "fa2e2cbb1",
        .fix_commit = "fb415e59f",
        .grader_paths = &.{"server/src/scout/repo_query_test.zig"},
        .grade_filters = &.{"repo_query match and not_match regex operators"},
        .prompt =
        \\Add `match` and `not_match` regex operator pushdown to `repo_query.zig`
        \\(`CompiledWhere` and expression evaluation, compiling regexes once per predicate)
        \\and wire them through `lazy_collection.zig` so `:where{col={match=...}}` does not
        \\fall back to Lua and hit `scan_rows_max`. Also bring `file_query.zig` and
        \\`query_next.zig` to parity for `where.any`/`where.not`, `match`/`not_match`, and
        \\full `AggOp` support (`count_if`, `avg`, `first`, `collect`, `collect_distinct`).
        \\Verify with `zig build check -Dui=none` and targeted `test_server_unit` runs.
        ,
    },
    .{
        .id = "replay-orm-switch-parity",
        .base_commit = "0c6ed9bf6",
        .fix_commit = "47f5d6812",
        .grader_paths = &.{"server/src/codemode/codemode_test.zig"},
        .grade_filters = &.{"codemode ORM canonical verbs"},
        .prompt =
        \\Audit and fix canonical ORM verb parity in `server/src/codemode/lazy_collection.zig`
        \\and `server/src/codemode/schema_check.zig`. Canonical verbs (`:order_by`, `:limit`,
        \\`:offset`, `:distinct`, `:inner_join`, `:union_all`, `:having`, `:pluck`, `:top_per`,
        \\`:window`, `:extract`, `:rename`) are missing from multiple switch tables in
        \\`lazy_collection.zig` (breaking `Collection` return shape on `grep{}:limit(N)` and
        \\shared batched scans for `:agg(...):limit(N)`) and from static column validation in
        \\`schema_check.zig` (`:order_by` and `:distinct` silently skip unknown-column checks).
        \\Fix every missing switch arm and verify with `zig build check -Dui=none` and
        \\`zig build test_server_unit -Dfixtures=false -Dfilter="codemode ORM"`.
        ,
    },
};

/// Files of the edit suite, read from one commit so that a run compares with an older one.
const EDIT_COMMIT = "fee015356a0e727347e1455ab388c73d8430dec6";
const EDIT_FILES = [_][]const u8{ "paths.zig", "project.zig", "lifeline.zig", "shell_words.zig" };

const EditCheck = struct { file: []const u8, has: []const u8 = "", lacks: []const u8 = "" };

/// An edit task: which edit form does the model choose, and does the change land?
const EditTask = struct { id: []const u8, prompt: []const u8, checks: []const EditCheck };

const EDIT_TASKS = [_]EditTask{
    .{
        .id = "edit-imports",
        .prompt =
        \\In src/paths.zig, src/project.zig and src/lifeline.zig, the import of `builtin` must come
        \\from the new module `platform_info.zig` (it is made later): bind that import to
        \\`platform_info`, then an empty line, then `const builtin = platform_info.builtin;`.
        \\Change nothing else. `zig ast-check FILE` checks a file.
        ,
        .checks = &.{
            .{ .file = "paths.zig", .has = "const builtin = platform_info.builtin;" },
            .{ .file = "project.zig", .has = "const builtin = platform_info.builtin;" },
            .{ .file = "lifeline.zig", .has = "const builtin = platform_info.builtin;" },
            .{ .file = "paths.zig", .lacks = "const builtin = @import" },
        },
    },
    .{
        .id = "edit-spots",
        .prompt =
        \\In src/paths.zig: (1) `is_inside` returns false at once when `folder` is empty; (2)
        \\`find_program` returns null at once when `path_env` is empty and `program` has no
        \\separator; (3) raise PATH_DIRS_MAX to 512; (4) give `is_file` a one-line doc comment.
        \\Change nothing else. `zig ast-check FILE` checks a file.
        ,
        .checks = &.{
            .{ .file = "paths.zig", .has = "const PATH_DIRS_MAX: u32 = 512;" },
            .{ .file = "paths.zig", .has = "path_env.len == 0" },
            .{ .file = "paths.zig", .has = "folder.len == 0" },
        },
    },
    .{
        .id = "edit-pasted",
        .prompt =
        \\These functions are in src/paths.zig now:
        \\
        \\fn same_native_path(a: []const u8, b: []const u8) bool {
        \\    return equal(.native, without_data_volume(a), without_data_volume(b));
        \\}
        \\
        \\fn is_file(io: std.Io, path: []const u8) bool {
        \\    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        \\    return stat.kind == .file;
        \\}
        \\
        \\Make `same_native_path` return true at once when `a` and `b` are byte-equal, and make
        \\`is_file` return false at once for an empty path. Change nothing else.
        ,
        .checks = &.{
            .{ .file = "paths.zig", .has = "std.mem.eql(u8, a, b)" },
            .{ .file = "paths.zig", .has = "path.len == 0" },
        },
    },
    .{
        .id = "edit-extract",
        .prompt =
        \\In src/project.zig, `require_work_tree_or_folder` parses two Git answers with
        \\`std.meta.stringToEnum`. Move the parse into a private function `parse_answer`, with the
        \\enum `Answer` at file level, and call it for both answers. Keep the behavior.
        \\`zig ast-check FILE` checks a file.
        ,
        .checks = &.{.{ .file = "project.zig", .has = "fn parse_answer(" }},
    },
    .{
        .id = "edit-steps",
        .prompt =
        \\Do these steps in order, each in its own script call, all in src/shell_words.zig and
        \\src/paths.zig: (1) in shell_words.zig, put a two-line comment above `OPERATORS` that says
        \\what the table is and that longer operators come first; (2) there, add
        \\`pub const OPERATORS_MAX = OPERATORS.len;` after the table; (3) there, rename the private
        \\function `operator_at` to `find_operator` with its calls; (4) in paths.zig, rename
        \\`share_trimmed_len` to `trimmed_share_len` with its calls; (5) in paths.zig, add the
        \\assert `assert(folder.len <= PATH_BYTES_MAX);` as the first line of `is_inside`; (6) in
        \\shell_words.zig, make the comment of step 1 one line.
        ,
        .checks = &.{
            .{ .file = "shell_words.zig", .has = "pub const OPERATORS_MAX = OPERATORS.len;" },
            .{ .file = "shell_words.zig", .has = "find_operator(", .lacks = "operator_at(" },
            .{ .file = "paths.zig", .has = "trimmed_share_len(", .lacks = " share_trimmed_len(" },
            .{ .file = "paths.zig", .has = "assert(folder.len <= PATH_BYTES_MAX);" },
        },
    },
    .{
        .id = "edit-report",
        .prompt =
        \\Write src/report.txt with one line for each of paths.zig, project.zig, lifeline.zig and
        \\shell_words.zig, in this order: `NAME LINES PUB_FNS LONGEST CHECK`. LINES is the number
        \\of lines, PUB_FNS the number of lines that start with `pub fn`, LONGEST the number of
        \\the longest line and CHECK is ok or fail from `zig ast-check src/NAME`.
        ,
        .checks = &.{
            .{ .file = "report.txt", .has = "\nproject.zig " },
            .{ .file = "report.txt", .has = "paths.zig ", .lacks = "fail" },
        },
    },
    .{
        .id = "edit-pairs",
        .prompt =
        \\For lines 3 and 4 of paths.zig and of project.zig in src, and for each of the words
        \\alpha, beta and gamma, write src/pairs.txt with one line `NAME:LINE WORD COUNT`, where
        \\COUNT is the byte length of that line plus the length of the word (12 lines). Then make
        \\one file src/WORD.txt per word that holds the word.
        ,
        .checks = &.{
            .{ .file = "pairs.txt", .has = "project.zig:4 gamma " },
            .{ .file = "gamma.txt", .has = "gamma" },
        },
    },
};

const USAGE =
    \\usage: zig build codemode_eval -- [OPTIONS]
    \\  --list                     List all stored suites and tasks
    \\  --prompt-stats             Print exact byte & token estimates of built codemode prompts
    \\  --dump-prompt PATH         Write main (+check+tests) codemode description to PATH
    \\  --suite NAME               Run suite: probe | ymir | natural | replay | edit | oss | all
    \\                             (all: not edit and not oss)
    \\  --task ID                  Run a single task ID
    \\  --dir PATH                 Override target directory for selected tasks (default: .)
    \\                             (oss: folder of the clones, default: ~/.cache/ymir-oss; each
    \\                             run resets the clones; a folder with other files is refused)
    \\  --model SPEC               Model spec (default: claude-subscription/claude-sonnet-5-5)
    \\                             (oss: more than one with commas between them)
    \\  --thinking LEVEL           Thinking effort: low|medium|high|xhigh (default: low)
    \\  --bin PATH                 Path to ymir-server binary (default: ./zig-out/bin/ymir-server)
    \\  --bin-b PATH               oss: a second server, arm B; for each task and model the arms
    \\                             run one after the other, and the first arm changes
    \\  --state DIR                oss: a prepared state folder; each arm uses a copy of it
    \\                             (DIR-a, DIR-b), not the state of the user (needed by --bin-b)
    \\  --out DIR                  Output dir for logs (default: .ymir/local/runs/codemode-eval)
    \\                             (oss: a run that is in DIR/oss.jsonl does not run again)
    \\  --repeats N                Repeat each replay, edit or oss task N times (1..10, default: 1)
    \\  --verify-graders           Verify replay and oss graders fail on base commits (no LLM calls)
    \\
;

fn print_prompt_stats(
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    dump_path: ?[]const u8,
) !void {
    const cases = [_]struct { label: []const u8, opts: desc_mod.Options }{
        .{ .label = "main (bare)", .opts = .{ .form = .main } },
        .{
            .label = "main + check + tests",
            .opts = .{ .form = .main, .has_check = true, .has_tests = true },
        },
        .{ .label = "subagent (report)", .opts = .{ .form = .subagent, .report = true } },
        .{ .label = "oracle (read-only)", .opts = .{ .form = .oracle } },
    };
    try out.print("Codemode tool description payload sizes:\n", .{});
    for (cases) |c| {
        const text = try desc_mod.build(arena, c.opts);
        const est_toks = (text.len + 3) / 4;
        try out.print("  {s:<22} {d:>6} B  (~{d} tok)\n", .{ c.label, text.len, est_toks });
        if (dump_path) |dp| {
            if (std.mem.eql(u8, c.label, "main + check + tests")) {
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = dp, .data = text });
                try out.print("  dumped to {s}\n", .{dp});
            }
        }
    }
}

fn dir_exists(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

const EvalMetrics = struct {
    turns: u32 = 0,
    tokens: u64 = 0,
    cost_usd: f64 = 0,
    is_error: bool = false,
};

fn parse_eval_metrics(arena: std.mem.Allocator, raw: []const u8) EvalMetrics {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .is_error = true };
    const parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch {
        return .{ .is_error = true };
    };
    if (parsed.value != .object) return .{ .is_error = true };
    const obj = parsed.value.object;
    var m: EvalMetrics = .{};
    if (obj.get("turns")) |v| if (v == .integer and v.integer >= 0) {
        m.turns = @intCast(v.integer);
    };
    if (obj.get("tokens")) |v| if (v == .integer and v.integer >= 0) {
        m.tokens = @intCast(v.integer);
    };
    if (obj.get("cost")) |v| switch (v) {
        .float => |f| m.cost_usd = f,
        .integer => |n| m.cost_usd = @floatFromInt(n),
        else => {},
    };
    if (obj.get("is_error")) |v| if (v == .bool) {
        m.is_error = v.bool;
    };
    return m;
}

fn exited_zero(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn remove_worktree(arena: std.mem.Allocator, io: Io, wt_dir: []const u8) void {
    const rm = std.process.run(arena, io, .{
        .argv = &.{ "git", "worktree", "remove", "--force", wt_dir },
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(64 << 10),
    }) catch |e| {
        std.debug.print("worktree remove spawn failed ({s}): {t}\n", .{ wt_dir, e });
        return;
    };
    if (!exited_zero(rm.term)) {
        Io.Dir.cwd().deleteTree(io, wt_dir) catch |e| {
            std.debug.print("worktree deleteTree failed ({s}): {t}\n", .{ wt_dir, e });
        };
        _ = std.process.run(arena, io, .{
            .argv = &.{ "git", "worktree", "prune" },
            .stdout_limit = .limited(16 << 10),
            .stderr_limit = .limited(16 << 10),
        }) catch return;
    }
}

fn add_worktree(
    arena: std.mem.Allocator,
    io: Io,
    wt_dir: []const u8,
    commit: []const u8,
) !bool {
    if (dir_exists(io, wt_dir)) remove_worktree(arena, io, wt_dir);
    const res = try std.process.run(arena, io, .{
        .argv = &.{ "git", "worktree", "add", "--detach", wt_dir, commit },
        .stdout_limit = .limited(256 << 10),
        .stderr_limit = .limited(256 << 10),
    });
    return exited_zero(res.term);
}

const GradeOutcome = enum {
    pass,
    test_failed,
    build_failed,
};

fn grade_replay_worktree(
    arena: std.mem.Allocator,
    io: Io,
    wt_dir: []const u8,
    cache_dir: []const u8,
    task: ReplayTask,
    log_path: []const u8,
) !GradeOutcome {
    var log_buf: std.ArrayList(u8) = .empty;
    var co_argv: std.ArrayList([]const u8) = .empty;
    try co_argv.appendSlice(arena, &.{ "git", "-C", wt_dir, "checkout", task.fix_commit, "--" });
    try co_argv.appendSlice(arena, task.grader_paths);
    const co = try std.process.run(arena, io, .{
        .argv = co_argv.items,
        .stdout_limit = .limited(256 << 10),
        .stderr_limit = .limited(256 << 10),
    });
    if (!exited_zero(co.term)) {
        try log_buf.appendSlice(arena, "git checkout grader paths failed:\n");
        try log_buf.appendSlice(arena, co.stderr);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = log_buf.items });
        return .build_failed;
    }

    var all_ok = true;
    var saw_test_fail = false;
    var saw_build_fail = false;
    for (task.grade_filters) |flt| {
        const flt_arg = try std.fmt.allocPrint(arena, "-Dfilter={s}", .{flt});
        const res = try std.process.run(arena, io, .{
            .argv = &.{
                "zig",
                "build",
                "test_server_unit",
                "-Dfixtures=false",
                "--cache-dir",
                cache_dir,
                flt_arg,
            },
            .cwd = .{ .path = wt_dir },
            .stdout_limit = .limited(4 << 20),
            .stderr_limit = .limited(4 << 20),
        });
        const ok = exited_zero(res.term);
        if (!ok) {
            all_ok = false;
            const is_test_fail = std.mem.find(u8, res.stderr, "FAIL (") != null or
                std.mem.find(u8, res.stdout, "FAIL (") != null or
                std.mem.find(u8, res.stderr, "failed.") != null;
            if (is_test_fail) saw_test_fail = true else saw_build_fail = true;
        }
        const hdr = try std.fmt.allocPrint(
            arena,
            "=== filter: {s} ({s}) ===\n",
            .{ flt, if (ok) "PASS" else "FAIL" },
        );
        try log_buf.appendSlice(arena, hdr);
        try log_buf.appendSlice(arena, res.stdout);
        try log_buf.appendSlice(arena, res.stderr);
        try log_buf.append(arena, '\n');
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = log_buf.items });
    if (all_ok) return .pass;
    if (saw_build_fail and !saw_test_fail) return .build_failed;
    return .test_failed;
}

fn run_replay_suite(
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    suite_arg: ?[]const u8,
    task_arg: ?[]const u8,
    model: []const u8,
    thinking: []const u8,
    bin_path: []const u8,
    out_dir: []const u8,
    repeats: u32,
    verify_graders: bool,
) !struct { ran: u32, passed: u32 } {
    var ran: u32 = 0;
    var passed: u32 = 0;
    const repo_cwd = try std.process.currentPathAlloc(io, arena);
    const cache_dir = try std.fmt.allocPrint(arena, "{s}/.zig-cache", .{repo_cwd});
    const wt_root = try std.fmt.allocPrint(arena, "{s}/worktrees", .{out_dir});
    try Io.Dir.cwd().createDirPath(io, wt_root);

    for (REPLAY_TASKS) |rt| {
        if (task_arg) |tid| {
            if (!std.mem.eql(u8, rt.id, tid)) continue;
        } else if (suite_arg) |sa| {
            if (!std.mem.eql(u8, sa, "replay")) continue;
        } else continue;

        if (verify_graders) {
            ran += 1;
            const wt_dir = try std.fmt.allocPrint(arena, "{s}/{s}-parent", .{ wt_root, rt.id });
            try out.print("VERIFY {s} base={s} fix={s} ... ", .{
                rt.id, rt.base_commit, rt.fix_commit,
            });
            try out.flush();
            if (!try add_worktree(arena, io, wt_dir, rt.base_commit)) {
                try out.print("FAIL (worktree add failed)\n", .{});
                continue;
            }
            defer remove_worktree(arena, io, wt_dir);
            const log_path = try std.fmt.allocPrint(arena, "{s}/{s}-parent.grade.log", .{
                out_dir, rt.id,
            });
            const outcome = try grade_replay_worktree(arena, io, wt_dir, cache_dir, rt, log_path);
            if (outcome == .test_failed) {
                passed += 1;
                try out.print("OK parent_pass=false (test failed) -> {s}\n", .{log_path});
            } else {
                try out.print("FAIL ({t}) -> {s}\n", .{ outcome, log_path });
            }
            continue;
        }

        var sum_wall_ms: i64 = 0;
        var sum_turns: u64 = 0;
        var sum_tokens: u64 = 0;
        var sum_cost: f64 = 0;
        var task_passes: u32 = 0;
        var rep: u32 = 1;
        while (rep <= repeats) : (rep += 1) {
            ran += 1;
            const wt_dir = try std.fmt.allocPrint(arena, "{s}/{s}-r{d}", .{ wt_root, rt.id, rep });
            try out.print("REPLAY {s} r{d}/{d} base={s} model={s} thinking={s} ... ", .{
                rt.id, rep, repeats, rt.base_commit, model, thinking,
            });
            try out.flush();
            if (!try add_worktree(arena, io, wt_dir, rt.base_commit)) {
                try out.print("FAIL (worktree add failed)\n", .{});
                continue;
            }
            defer remove_worktree(arena, io, wt_dir);

            const t0 = Io.Timestamp.now(io, .awake);
            const res = try std.process.run(arena, io, .{
                .argv = &.{
                    bin_path,
                    "-p",
                    rt.prompt,
                    "--dir",
                    wt_dir,
                    "--model",
                    model,
                    "--thinking",
                    thinking,
                    "--mode",
                    "full",
                    "--output-format",
                    "json",
                    "--no-session",
                },
                .stdout_limit = .limited(4 << 20),
                .stderr_limit = .limited(512 << 10),
            });
            const wall_ms: i64 = @intCast(
                @divTrunc(t0.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms),
            );
            const raw_out = if (res.stdout.len > 0) res.stdout else res.stderr;
            const json_path = try std.fmt.allocPrint(arena, "{s}/{s}-r{d}.json", .{
                out_dir, rt.id, rep,
            });
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = json_path, .data = raw_out });

            const diff_stat = try std.process.run(arena, io, .{
                .argv = &.{ "git", "-C", wt_dir, "diff", "--shortstat" },
                .stdout_limit = .limited(16 << 10),
                .stderr_limit = .limited(16 << 10),
            });
            const diff_line = std.mem.trim(u8, diff_stat.stdout, " \t\r\n");

            const grade_path = try std.fmt.allocPrint(arena, "{s}/{s}-r{d}.grade.log", .{
                out_dir, rt.id, rep,
            });
            const agent_ok = exited_zero(res.term);
            const task_pass = agent_ok and
                (try grade_replay_worktree(arena, io, wt_dir, cache_dir, rt, grade_path)) == .pass;
            if (task_pass) {
                passed += 1;
                task_passes += 1;
            }
            const m = parse_eval_metrics(arena, res.stdout);
            sum_wall_ms += wall_ms;
            sum_turns += m.turns;
            sum_tokens += m.tokens;
            sum_cost += m.cost_usd;

            try out.print(
                "{s} wall={d:.1}s turns={d} tok={d} cost=${d:.3} diff=\"{s}\" -> {s}\n",
                .{
                    if (task_pass) "PASS" else "FAIL",
                    @as(f64, @floatFromInt(wall_ms)) / 1000.0,
                    m.turns,
                    m.tokens,
                    m.cost_usd,
                    if (diff_line.len > 0) diff_line else "no changes",
                    grade_path,
                },
            );
        }
        if (repeats > 1) {
            const rf: f64 = @floatFromInt(repeats);
            try out.print(
                "MEAN   {s} pass={d}/{d} wall={d:.1}s turns={d:.1} tok={d:.0} cost=${d:.3}\n",
                .{
                    rt.id,
                    task_passes,
                    repeats,
                    (@as(f64, @floatFromInt(sum_wall_ms)) / 1000.0) / rf,
                    @as(f64, @floatFromInt(sum_turns)) / rf,
                    @as(f64, @floatFromInt(sum_tokens)) / rf,
                    sum_cost / rf,
                },
            );
        }
    }
    return .{ .ran = ran, .passed = passed };
}

const EditCounts = struct {
    scripts: u32 = 0,
    failed: u32 = 0,
    /// Edits by position, and edits of one file by a text that the script repeats.
    by_line: u32 = 0,
    by_text: u32 = 0,
    /// Bytes of the repeated text.
    text_bytes: u64 = 0,
    /// Loops over a list or a table: the codemode description asks for `:map`.
    loops: u32 = 0,
};

/// Counts the tool calls of a `--output-format stream-json` run.
fn count_edit_calls(arena: std.mem.Allocator, raw: []const u8) EditCounts {
    var counts: EditCounts = .{};
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"item.completed\"") == null) continue;
        const event = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
        const item = object_field(event, "data") orelse continue;
        const call = object_field(item, "data") orelse continue;
        const tool = text_field(call, "tool") orelse continue;
        if (std.mem.eql(u8, tool, "codemode")) {
            counts.scripts += 1;
            const status = text_field(item, "status") orelse "";
            if (std.mem.eql(u8, status, "failed")) counts.failed += 1;
            const args = object_field(call, "args") orelse continue;
            const code = text_field(args, "code") orelse "";
            count_find_texts(&counts, code);
            counts.loops += count_list_loops(code);
        }
        if (!std.mem.eql(u8, tool, "edit")) continue;
        const call_args = object_field(call, "args") orelse continue;
        if (call_args.object.contains("lines") or call_args.object.contains("line") or
            call_args.object.contains("edits")) counts.by_line += 1;
    }
    return counts;
}

/// Counts the loops of a script that walk a list or a table (`for ... in ipairs(xs) do`).
fn count_list_loops(code: []const u8) u32 {
    var count: u32 = 0;
    for ([_][]const u8{ " in ipairs", " in pairs", " in next," }) |iterator| {
        count += @intCast(std.mem.count(u8, code, iterator));
    }
    return count;
}
/// Most bytes of a `find` that names a token (a rename) and does not repeat a line.
const FIND_TOKEN_BYTES_MAX = 40;

/// Counts the `find=` values of a script that repeat a line of the file.
fn count_find_texts(counts: *EditCounts, code: []const u8) void {
    var rest = code;
    while (std.mem.find(u8, rest, "find")) |at| {
        rest = std.mem.trimStart(u8, rest[at + "find".len ..], " ");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " ");
        if (rest.len < 2) return;
        const text = switch (rest[0]) {
            '"', '\'' => rest[1 .. std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return],
            '[' => raw: {
                const open = std.mem.findScalarPos(u8, rest, 1, '[') orelse return;
                var closer_buf: [16]u8 = undefined;
                const closer = std.fmt.bufPrint(&closer_buf, "]{s}]", .{rest[1..open]}) catch
                    return;
                break :raw rest[open + 1 .. std.mem.findPos(u8, rest, open, closer) orelse return];
            },
            else => continue,
        };
        rest = rest[text.len..];
        if (text.len <= FIND_TOKEN_BYTES_MAX and
            std.mem.findScalar(u8, text, '\n') == null) continue;
        counts.by_text += 1;
        counts.text_bytes += text.len;
    }
}

fn object_field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .object) field else null;
}

fn text_field(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

fn run_edit_task(
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    task: EditTask,
    model: []const u8,
    thinking: []const u8,
    bin_path: []const u8,
    out_dir: []const u8,
    rep: u32,
) !bool {
    const dir = try std.fmt.allocPrint(arena, "{s}/fixtures/{s}-r{d}", .{ out_dir, task.id, rep });
    Io.Dir.cwd().deleteTree(io, dir) catch |err| return err;
    try Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(arena, "{s}/src", .{dir}));
    for (EDIT_FILES) |name| {
        const spec = try std.fmt.allocPrint(arena, "{s}:server/src/platform/{s}", .{
            EDIT_COMMIT, name,
        });
        const argv: []const []const u8 = &.{ "git", "show", spec };
        const shown = try std.process.run(arena, io, .{
            .argv = argv,
            .stdout_limit = .limited(1 << 20),
        });
        if (!exited_zero(shown.term)) return error.FixtureMissing;
        const path = try std.fmt.allocPrint(arena, "{s}/src/{s}", .{ dir, name });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = shown.stdout });
    }
    // Its own repository, so that the project files around it do not reach the prompt.
    const init_result = try std.process.run(arena, io, .{ .argv = &.{ "git", "init", "-q", dir } });
    if (!exited_zero(init_result.term)) return error.FixtureMissing;

    const t0 = Io.Timestamp.now(io, .awake);
    const res = try std.process.run(arena, io, .{
        .argv = &.{
            bin_path,  "-p",           task.prompt,       "--dir",       dir,
            "--model", model,          "--mode",          "full",        "--thinking",
            thinking,  "--no-session", "--output-format", "stream-json",
        },
        .stdout_limit = .limited(32 << 20),
        .stderr_limit = .limited(512 << 10),
    });
    const wall_ms = t0.untilNow(io, .awake).toMilliseconds();
    const log_path = try std.fmt.allocPrint(arena, "{s}/{s}-r{d}.jsonl", .{
        out_dir, task.id, rep,
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = log_path,
        .data = if (res.stdout.len > 0) res.stdout else res.stderr,
    });

    var why: []const u8 = if (exited_zero(res.term)) "" else "run failed";
    for (task.checks) |check| {
        const path = try std.fmt.allocPrint(arena, "{s}/src/{s}", .{ dir, check.file });
        const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        if (std.mem.find(u8, text, check.has) == null) why = check.has;
        if (check.lacks.len > 0 and std.mem.find(u8, text, check.lacks) != null) why = check.lacks;
    }
    for (EDIT_FILES) |name| {
        const path = try std.fmt.allocPrint(arena, "{s}/src/{s}", .{ dir, name });
        const checked = try std.process.run(arena, io, .{ .argv = &.{ "zig", "ast-check", path } });
        if (!exited_zero(checked.term)) why = "ast-check";
    }
    const c = count_edit_calls(arena, res.stdout);
    try out.print(
        "EDIT {s} r{d} {s} {s} wall={d}ms scripts={d} failed={d} by_line={d} by_text={d} " ++
            "text_bytes={d} loops={d} {s}\n",
        .{
            task.id,   rep,          thinking, if (why.len == 0) "PASS" else "FAIL",
            wall_ms,   c.scripts,    c.failed, c.by_line,
            c.by_text, c.text_bytes, c.loops,  why,
        },
    );
    try out.flush();
    return why.len == 0;
}

fn is_replay_selected(suite_arg: ?[]const u8, task_arg: ?[]const u8) bool {
    if (task_arg) |tid| {
        for (REPLAY_TASKS) |rt| if (std.mem.eql(u8, rt.id, tid)) return true;
    }
    if (suite_arg) |sa| if (std.mem.eql(u8, sa, "replay")) return true;
    return false;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch |e| std.debug.print("stdout flush: {t}\n", .{e});

    var stderr_buf: [2048]u8 = undefined;
    var stderr_file = Io.File.stderr().writer(io, &stderr_buf);
    const err = &stderr_file.interface;
    defer err.flush() catch |e| std.debug.print("stderr flush: {t}\n", .{e});

    var do_list = false;
    var do_stats = false;
    var dump_path: ?[]const u8 = null;
    var suite_arg: ?[]const u8 = null;
    var task_arg: ?[]const u8 = null;
    var dir_override: ?[]const u8 = null;
    var model: []const u8 = "claude-subscription/claude-sonnet-5-5";
    var thinking: []const u8 = "low";
    var bin_path: []const u8 = "./zig-out/bin/ymir-server";
    var bin_b_path: ?[]const u8 = null;
    var state_path: ?[]const u8 = null;
    var out_dir: []const u8 = ".ymir/local/runs/codemode-eval";
    var repeats: u32 = 1;
    var verify_graders = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try out.writeAll(USAGE);
            return 0;
        } else if (std.mem.eql(u8, a, "--list")) {
            do_list = true;
        } else if (std.mem.eql(u8, a, "--prompt-stats")) {
            do_stats = true;
        } else if (std.mem.eql(u8, a, "--dump-prompt") and i + 1 < args.len) {
            i += 1;
            dump_path = args[i];
            do_stats = true;
        } else if (std.mem.eql(u8, a, "--suite") and i + 1 < args.len) {
            i += 1;
            suite_arg = args[i];
        } else if (std.mem.eql(u8, a, "--task") and i + 1 < args.len) {
            i += 1;
            task_arg = args[i];
        } else if (std.mem.eql(u8, a, "--dir") and i + 1 < args.len) {
            i += 1;
            dir_override = args[i];
        } else if (std.mem.eql(u8, a, "--model") and i + 1 < args.len) {
            i += 1;
            model = args[i];
        } else if (std.mem.eql(u8, a, "--thinking") and i + 1 < args.len) {
            i += 1;
            thinking = args[i];
        } else if (std.mem.eql(u8, a, "--bin") and i + 1 < args.len) {
            i += 1;
            bin_path = args[i];
        } else if (std.mem.eql(u8, a, "--bin-b") and i + 1 < args.len) {
            i += 1;
            bin_b_path = args[i];
        } else if (std.mem.eql(u8, a, "--state") and i + 1 < args.len) {
            i += 1;
            state_path = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, a, "--repeats") and i + 1 < args.len) {
            i += 1;
            const n = std.fmt.parseInt(u32, args[i], 10) catch {
                try err.print("invalid --repeats: {s}\n", .{args[i]});
                return 2;
            };
            if (n == 0 or n > REPEATS_MAX) {
                try err.print("--repeats must be 1..{d}\n", .{REPEATS_MAX});
                return 2;
            }
            repeats = n;
        } else if (std.mem.eql(u8, a, "--verify-graders")) {
            verify_graders = true;
        } else {
            try err.print("unknown argument: {s}\n{s}", .{ a, USAGE });
            return 2;
        }
    }

    if (!do_list and !do_stats and suite_arg == null and task_arg == null) {
        try out.writeAll(USAGE);
        return 0;
    }
    if (bin_b_path != null and state_path == null) {
        try err.writeAll("--bin-b needs --state\n");
        return 2;
    }

    if (do_stats) {
        try print_prompt_stats(arena, io, out, dump_path);
    }

    if (do_list) {
        try out.print("Saved codemode eval tasks ({d} read-only/dry, {d} replay):\n", .{
            TASKS.len, REPLAY_TASKS.len,
        });
        for (TASKS) |t| {
            const dir_path = dir_override orelse t.dir;
            const avail = if (dir_exists(io, dir_path)) "ok" else "missing";
            try out.print("  [{s:<7}] {s:<26} dir={s:<10} ({s}) mode={s}\n", .{
                @tagName(t.suite), t.id, dir_path, avail, t.mode,
            });
        }
        for (REPLAY_TASKS) |rt| {
            try out.print("  [replay ] {s:<26} base={s} fix={s} filters={d}\n", .{
                rt.id, rt.base_commit, rt.fix_commit, rt.grade_filters.len,
            });
        }
        try oss.list(out);
    }
    if (suite_arg == null and task_arg == null) return 0;

    try Io.Dir.cwd().createDirPath(io, out_dir);
    if (oss.is_selected(suite_arg, task_arg)) {
        const home = init.environ_map.get("HOME") orelse return error.NoHome;
        const tally = try oss.run_suite(arena, io, out, task_arg, .{
            .model = model,
            .thinking = thinking,
            .bin_path = bin_path,
            .bin_b_path = bin_b_path,
            .state_path = state_path,
            .environ = init.environ_map,
            .out_dir = out_dir,
            .root = dir_override orelse try arena.print("{s}/.cache/ymir-oss", .{home}),
            .repeats = repeats,
            .verify_graders = verify_graders,
        });
        try out.print("Summary: {d}/{d} passed, {d} kept from before, {d} with no answer\n", .{
            tally.passed, tally.ran, tally.kept, tally.failed,
        });
        if (tally.failed > 0) try out.writeAll("Run the same command again to continue.\n");
        return if (tally.passed == tally.ran and tally.failed == 0) 0 else 1;
    }
    var ran: u32 = 0;
    var passed: u32 = 0;
    var skipped: u32 = 0;
    if (is_replay_selected(suite_arg, task_arg)) {
        const rr = try run_replay_suite(
            arena,
            io,
            out,
            suite_arg,
            task_arg,
            model,
            thinking,
            bin_path,
            out_dir,
            repeats,
            verify_graders,
        );
        ran += rr.ran;
        passed += rr.passed;
        if (suite_arg != null and std.mem.eql(u8, suite_arg.?, "replay")) {
            try out.print("Summary: {d}/{d} passed, {d} skipped\n", .{ passed, ran, skipped });
            return if (passed == ran) 0 else 1;
        }
    }

    for (EDIT_TASKS) |t| {
        const wanted = if (task_arg) |tid|
            std.mem.eql(u8, t.id, tid)
        else
            std.mem.eql(u8, suite_arg.?, "edit");
        if (!wanted) continue;
        for (1..repeats + 1) |rep| {
            ran += 1;
            const ok = try run_edit_task(
                arena,
                io,
                out,
                t,
                model,
                thinking,
                bin_path,
                out_dir,
                @intCast(rep),
            );
            if (ok) passed += 1;
        }
    }

    for (TASKS) |t| {
        if (task_arg) |tid| {
            if (!std.mem.eql(u8, t.id, tid)) continue;
        } else if (suite_arg) |sa| {
            if (!std.mem.eql(u8, sa, "all") and
                !std.mem.eql(u8, sa, @tagName(t.suite))) continue;
        }
        const dir_path = dir_override orelse t.dir;
        if (!dir_exists(io, dir_path)) {
            try out.print("SKIP {s} (missing dir {s})\n", .{ t.id, dir_path });
            skipped += 1;
            continue;
        }
        ran += 1;
        try out.print("RUN  {s} [{s}] model={s} thinking={s} ... ", .{
            t.id, dir_path, model, thinking,
        });
        try out.flush();
        const t0 = Io.Timestamp.now(io, .awake);
        const argv = [_][]const u8{
            bin_path,
            "-p",
            t.prompt,
            "--dir",
            dir_path,
            "--model",
            model,
            "--thinking",
            thinking,
            "--mode",
            t.mode,
            "--output-format",
            "json",
            "--no-session",
        };
        const res = try std.process.run(arena, io, .{
            .argv = &argv,
            .stdout_limit = .limited(2 << 20),
            .stderr_limit = .limited(512 << 10),
        });
        const elapsed_ms: i64 = @intCast(
            @divTrunc(t0.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms),
        );
        const ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (ok) passed += 1;
        const log_path = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ out_dir, t.id });
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = log_path,
            .data = if (res.stdout.len > 0) res.stdout else res.stderr,
        });
        try out.print("{s} ({d} ms) -> {s}\n", .{
            if (ok) "OK" else "FAIL", elapsed_ms, log_path,
        });
    }
    try out.print("Summary: {d}/{d} passed, {d} skipped\n", .{ passed, ran, skipped });
    return if (passed == ran) 0 else 1;
}
