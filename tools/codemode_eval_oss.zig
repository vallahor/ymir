//! The `oss` suite of `codemode_eval`: real work in large public repositories.
//!
//! Each repository is a shallow clone at a pinned commit in `~/.cache/ymir-oss/<name>`. Each one
//! has a question with a known answer and an edit with a grader. The suite restores the clone
//! before and after each run, and appends one JSON line for each run to `<out>/oss.jsonl`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const RUN_TIMEOUT_S_MAX: i64 = 900;
const COMMAND_TIMEOUT_S_MAX: i64 = 600;
const STREAM_BYTES_MAX: usize = 128 << 20;
const COMMAND_BYTES_MAX: usize = 16 << 20;
const RESULTS_BYTES_MAX: usize = 64 << 20;
/// Set in the git config of each clone that the suite made. The restore deletes files, so it
/// refuses a repository without this mark.
const CLONE_MARK = "ymir.osseval";

const Language = enum { python, javascript, typescript, go, rust, react, svelte };

const TextCheck = struct {
    path: []const u8,
    has: []const []const u8,
};

const Grader = union(enum) {
    /// Words that the answer must contain.
    answer: []const []const u8,
    edit: struct {
        /// The most files that a correct change touches; a moved file counts twice.
        files_max: u32,
        /// Words that no file may contain after the change (changelogs do not count).
        gone: []const []const u8 = &.{},
        checks: []const TextCheck,
        command: []const []const u8 = &.{},
    },
};

const Task = struct {
    id: []const u8,
    prompt: []const u8,
    grader: Grader,
};

const Repo = struct {
    name: []const u8,
    language: Language,
    url: []const u8,
    commit: []const u8,
    tasks: [2]Task,
};

const REPOS = [_]Repo{
    .{
        .name = "django",
        .language = .python,
        .url = "https://github.com/django/django.git",
        .commit = "2d4add11fd57b05f7ea48e8b3e89e743c9871aa3",
        .tasks = .{
            .{
                .id = "django-question",
                .prompt = "Which classes in django/db/models define their own get_prep_value " ++
                    "method? Give the number and the names. A class that only inherits the " ++
                    "method does not count.",
                .grader = .{ .answer = &.{
                    "16",         "BooleanField", "FilePathField", "GenericIPAddressField",
                    "ForeignKey", "FileField",    "UUIDField",     "DecimalField",
                } },
            },
            .{
                .id = "django-edit",
                .prompt = "Rename the internal helper refs_expression to match_lookup_prefix " ++
                    "everywhere. Do not change any behavior.",
                .grader = .{ .edit = .{
                    .files_max = 2,
                    .gone = &.{"refs_expression"},
                    .checks = &.{
                        .{
                            .path = "django/db/models/query_utils.py",
                            .has = &.{"def match_lookup_prefix("},
                        },
                        .{
                            .path = "django/db/models/sql/query.py",
                            .has = &.{"match_lookup_prefix("},
                        },
                    },
                    .command = &.{
                        "python3",                       "-m",
                        "py_compile",                    "django/db/models/query_utils.py",
                        "django/db/models/sql/query.py",
                    },
                } },
            },
        },
    },
    .{
        .name = "eslint",
        .language = .javascript,
        .url = "https://github.com/eslint/eslint.git",
        .commit = "90c1db9a9676a7e2163158b37aef0b61a37a9820",
        .tasks = .{
            .{
                .id = "eslint-question",
                .prompt = "Look at the core rules in lib/rules. How many rules can fix code " ++
                    "automatically, how many offer suggestions, and which rules do both?",
                .grader = .{ .answer = &.{
                    "105", "24", "logical-assignment-operators", "no-implicit-coercion",
                } },
            },
            .{
                .id = "eslint-edit",
                .prompt = "Rename the shared rule helper isStartOfExpressionStatement to " ++
                    "startsExpressionStatement in all the code that uses it.",
                .grader = .{ .edit = .{
                    .files_max = 4,
                    .gone = &.{"isStartOfExpressionStatement"},
                    .checks = &.{
                        .{
                            .path = "lib/rules/utils/ast-utils.js",
                            .has = &.{"startsExpressionStatement"},
                        },
                        .{
                            .path = "lib/rules/require-await.js",
                            .has = &.{"startsExpressionStatement"},
                        },
                    },
                    .command = &.{ "node", "--check", "lib/rules/utils/ast-utils.js" },
                } },
            },
        },
    },
    .{
        .name = "vue-core",
        .language = .typescript,
        .url = "https://github.com/vuejs/core.git",
        .commit = "6eb29d345aa73746207f80c89ee8b37ff7b949c9",
        .tasks = .{
            .{
                .id = "vue-question",
                .prompt = "Which source files of the runtime-core package (not the tests) call " ++
                    "pauseTracking, and in which function of each file is the call?",
                .grader = .{ .answer = &.{
                    "apiLifecycle.ts",        "component.ts",         "directives.ts",
                    "errorHandling.ts",       "renderer.ts",          "warning.ts",
                    "setupStatefulComponent", "finishComponentSetup", "invokeDirectiveHook",
                } },
            },
            .{
                .id = "vue-edit",
                .prompt = "The shared helper invokeArrayFns has a poor name. Rename it to " ++
                    "callHookList in all packages. Leave the changelogs as they are.",
                .grader = .{ .edit = .{
                    .files_max = 5,
                    .gone = &.{"invokeArrayFns"},
                    .checks = &.{
                        .{
                            .path = "packages/shared/src/general.ts",
                            .has = &.{"export const callHookList"},
                        },
                        .{
                            .path = "packages/runtime-dom/src/directives/vModel.ts",
                            .has = &.{"callHookList("},
                        },
                    },
                } },
            },
        },
    },
    .{
        .name = "cli",
        .language = .go,
        .url = "https://github.com/cli/cli.git",
        .commit = "5402e207ee89f2f3dc52779c3edde632485074cd",
        .tasks = .{
            .{
                .id = "cli-question",
                .prompt = "Which subcommands of `gh pr` can print JSON with a --json flag, and " ++
                    "which one of them has its own list of fields and not the common pull " ++
                    "request fields? Name the variable that holds that list.",
                .grader = .{ .answer = &.{ "checks", "list", "status", "view", "prCheckFields" } },
            },
            .{
                .id = "cli-edit",
                .prompt = "`gh pr list` refuses a --limit below 1, but it accepts any large " ++
                    "value. Refuse a value above 1000 too, with the error `invalid value for " ++
                    "--limit: 5000 (maximum 1000)` for 5000. Add a test for it.",
                .grader = .{ .edit = .{
                    .files_max = 2,
                    .checks = &.{
                        .{ .path = "pkg/cmd/pr/list/list.go", .has = &.{"maximum "} },
                        .{ .path = "pkg/cmd/pr/list/list_test.go", .has = &.{"(maximum 1000)"} },
                    },
                    .command = &.{ "go", "test", "./pkg/cmd/pr/list/" },
                } },
            },
        },
    },
    .{
        .name = "ripgrep",
        .language = .rust,
        .url = "https://github.com/BurntSushi/ripgrep.git",
        .commit = "4649aa9700619f94cf9c66876e9549d83420e16c",
        .tasks = .{
            .{
                .id = "ripgrep-question",
                .prompt = "How many command-line flags does rg define in its source, and how " ++
                    "many of them also have a one-letter form?",
                .grader = .{ .answer = &.{ "104", "41" } },
            },
            .{
                .id = "ripgrep-edit",
                .prompt = "The Sink trait of the searcher crate has a callback named " ++
                    "binary_data. Rename it to on_binary_data in every crate, with the internal " ++
                    "helper of the same name.",
                .grader = .{ .edit = .{
                    .files_max = 6,
                    .gone = &.{"binary_data"},
                    .checks = &.{
                        .{
                            .path = "crates/searcher/src/sink.rs",
                            .has = &.{"fn on_binary_data("},
                        },
                        .{
                            .path = "crates/printer/src/json.rs",
                            .has = &.{"fn on_binary_data("},
                        },
                    },
                    .command = &.{ "cargo", "check", "--quiet", "--workspace" },
                } },
            },
        },
    },
    .{
        .name = "excalidraw",
        .language = .react,
        .url = "https://github.com/excalidraw/excalidraw.git",
        .commit = "817d8c553c3389650f8b4503984a6d4a5d2f0c11",
        .tasks = .{
            .{
                .id = "excalidraw-question",
                .prompt = "How many files in packages/excalidraw/components call the useDevice " ++
                    "hook? List them. The file that only defines the hook does not count.",
                .grader = .{ .answer = &.{
                    "17",         "Actions.tsx",  "PropertiesPopover.tsx",    "Hyperlink.tsx",
                    "Footer.tsx", "MainMenu.tsx", "WelcomeScreen.Center.tsx",
                } },
            },
            .{
                .id = "excalidraw-edit",
                .prompt = "Rename getShortcutFromShortcutName to getShortcutLabel in the whole " ++
                    "project.",
                .grader = .{ .edit = .{
                    .files_max = 7,
                    .gone = &.{"getShortcutFromShortcutName"},
                    .checks = &.{
                        .{
                            .path = "packages/excalidraw/actions/shortcuts.ts",
                            .has = &.{"export const getShortcutLabel"},
                        },
                        .{
                            .path = "packages/excalidraw/components/HelpDialog.tsx",
                            .has = &.{"getShortcutLabel("},
                        },
                    },
                } },
            },
        },
    },
    .{
        .name = "chat-ui",
        .language = .svelte,
        .url = "https://github.com/huggingface/chat-ui.git",
        .commit = "eaba4882f0980d1c03c06dfe88626b66b43d3214",
        .tasks = .{
            .{
                .id = "chat-ui-question",
                .prompt = "Which Svelte components in src/lib/components send a \"message\" " ++
                    "event to their parent? Which component sends the most different events, " ++
                    "and what are the names of those events?",
                .grader = .{ .answer = &.{
                    "AssistantIntroduction", "ChatIntroduction", "ChatWindow", "share",
                    "stop",                  "retry",            "continue",
                } },
            },
            .{
                .id = "chat-ui-edit",
                .prompt = "Rename the Svelte component CopyToClipBoardBtn to " ++
                    "CopyToClipboardButton: the file, the imports and each use.",
                .grader = .{ .edit = .{
                    .files_max = 7,
                    .gone = &.{"CopyToClipBoardBtn"},
                    .checks = &.{
                        .{
                            .path = "src/lib/components/CopyToClipboardButton.svelte",
                            .has = &.{"navigator.clipboard.writeText(value)"},
                        },
                        .{
                            .path = "src/lib/components/CodeBlock.svelte",
                            .has = &.{ "<CopyToClipboardButton", "CopyToClipboardButton.svelte" },
                        },
                    },
                } },
            },
        },
    },
};

pub const Options = struct {
    model: []const u8,
    thinking: []const u8,
    bin_path: []const u8,
    out_dir: []const u8,
    /// The folder that holds the clones.
    root: []const u8,
    repeats: u32,
    verify_graders: bool,
};

pub const Tally = struct { ran: u32 = 0, passed: u32 = 0 };

pub fn is_selected(suite_arg: ?[]const u8, task_arg: ?[]const u8) bool {
    const wanted = task_arg orelse return std.mem.eql(u8, suite_arg orelse "", "oss");
    for (REPOS) |repo| {
        for (repo.tasks) |task| if (std.mem.eql(u8, task.id, wanted)) return true;
    }
    return false;
}

pub fn list(out: *Io.Writer) Io.Writer.Error!void {
    for (REPOS) |repo| {
        for (repo.tasks) |task| try out.print("  [oss    ] {s:<26} {t} {s}@{s}\n", .{
            task.id, repo.language, repo.name, repo.commit[0..12],
        });
    }
}

pub fn run_suite(
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    task_arg: ?[]const u8,
    options: Options,
) !Tally {
    var tally: Tally = .{};
    for (REPOS) |repo| {
        for (repo.tasks) |task| {
            if (task_arg) |id| if (!std.mem.eql(u8, id, task.id)) continue;
            const dir = try arena.print("{s}/{s}", .{ options.root, repo.name });
            try prepare_clone(arena, io, repo, dir);
            if (options.verify_graders) {
                if (task.grader == .answer) continue;
                tally.ran += 1;
                const graded = grade(arena, io, dir, task.grader, "");
                try restore_clone(arena, io, repo, dir);
                const reason = try graded;
                if (reason != null) tally.passed += 1;
                try out.print("GRADER {s}: {s}\n", .{
                    task.id, reason orelse "FAIL: it passes with no change",
                });
                try out.flush();
                continue;
            }
            for (1..options.repeats + 1) |repeat| {
                tally.ran += 1;
                const passed = run_task(arena, io, out, repo, task, dir, options, repeat);
                try restore_clone(arena, io, repo, dir);
                if (try passed) tally.passed += 1;
            }
        }
    }
    return tally;
}

const CommandResult = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

/// One deadline for a whole command. `std.process.run` starts a duration again at each read.
fn deadline_after(io: Io, seconds: i64) Io.Timeout {
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
    return timeout.toDeadline(io);
}

fn run_command(
    arena: Allocator,
    io: Io,
    dir: []const u8,
    argv: []const []const u8,
) !CommandResult {
    const res = try std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = dir },
        .stdout_limit = .limited(COMMAND_BYTES_MAX),
        .stderr_limit = .limited(COMMAND_BYTES_MAX),
        .timeout = deadline_after(io, COMMAND_TIMEOUT_S_MAX),
    });
    return .{ .ok = res.term.eql(.success), .stdout = res.stdout, .stderr = res.stderr };
}

fn git(arena: Allocator, io: Io, dir: []const u8, args: []const []const u8) ![]const u8 {
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, args });
    const res = try run_command(arena, io, dir, argv);
    if (res.ok) return res.stdout;
    std.debug.print("git {s} in {s}: {s}\n", .{ args[0], dir, res.stderr });
    return error.GitFailed;
}

/// Make the clone when it is absent, then put it at the pinned commit with no other files.
/// A folder that has files and is not a clone of this suite stays as it is.
fn prepare_clone(arena: Allocator, io: Io, repo: Repo, dir: []const u8) !void {
    const git_dir = try arena.print("{s}/.git", .{dir});
    const present = if (Io.Dir.cwd().access(io, git_dir, .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => |rest| return rest,
    };
    if (!present) {
        try Io.Dir.cwd().createDirPath(io, dir);
        if (!try is_empty(io, dir)) return refuse(dir);
        _ = try git(arena, io, dir, &.{ "init", "-q" });
        _ = try git(arena, io, dir, &.{ "config", CLONE_MARK, "true" });
    }
    try check_mark(arena, io, dir);
    const has_commit = try run_command(arena, io, dir, &.{
        "git", "cat-file", "-e", try arena.print("{s}^{{commit}}", .{repo.commit}),
    });
    if (!has_commit.ok) {
        _ = try git(arena, io, dir, &.{ "fetch", "-q", "--depth", "1", repo.url, repo.commit });
    }
    try restore_clone(arena, io, repo, dir);
}

fn is_empty(io: Io, path: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    return (try entries.next(io)) == null;
}

fn refuse(dir: []const u8) error{ForeignRepository} {
    std.debug.print("{s} is not a clone of this suite; it stays as it is\n", .{dir});
    return error.ForeignRepository;
}

fn check_mark(arena: Allocator, io: Io, dir: []const u8) !void {
    const mark = try run_command(arena, io, dir, &.{
        "git", "config", "--local", "--get", CLONE_MARK,
    });
    if (!mark.ok) return refuse(dir);
}

fn restore_clone(arena: Allocator, io: Io, repo: Repo, dir: []const u8) !void {
    try check_mark(arena, io, dir);
    _ = try git(arena, io, dir, &.{ "checkout", "-q", "--force", "--detach", repo.commit });
    _ = try git(arena, io, dir, &.{ "clean", "-ffdxq" });
}

/// The reason why the run fails, or null when it passes.
fn grade(
    arena: Allocator,
    io: Io,
    dir: []const u8,
    grader: Grader,
    answer: []const u8,
) !?[]const u8 {
    switch (grader) {
        .answer => |words| {
            for (words) |word| if (!has_word(answer, word))
                return try arena.print("the answer does not name {s}", .{word});
            return null;
        },
        .edit => |edit| {
            const status = try git(arena, io, dir, &.{
                "status", "--porcelain", "-uall", "--", ".", ":!.ymir",
            });
            const files = std.mem.countScalar(u8, status, '\n');
            if (files > edit.files_max)
                return try arena.print("{d} files changed, at most {d}", .{
                    files, edit.files_max,
                });
            for (edit.gone) |word| {
                const found = try run_command(arena, io, dir, &.{
                    "git", "grep", "-lw", "--untracked",   "-e",
                    word,  "--",   ".",   ":!*CHANGELOG*", ":!.ymir",
                });
                if (found.stdout.len > 0)
                    return try arena.print("{s} is still in {s}", .{ word, found.stdout });
                if (found.stderr.len > 0) return error.GitFailed;
            }
            for (edit.checks) |check| {
                const path = try arena.print("{s}/{s}", .{ dir, check.path });
                const text = Io.Dir.cwd().readFileAlloc(
                    io,
                    path,
                    arena,
                    .limited(COMMAND_BYTES_MAX),
                ) catch |err| switch (err) {
                    error.FileNotFound => return try arena.print("no file {s}", .{check.path}),
                    else => |rest| return rest,
                };
                for (check.has) |part| if (std.mem.find(u8, text, part) == null)
                    return try arena.print("{s} has no `{s}`", .{ check.path, part });
            }
            if (edit.command.len == 0) return null;
            const res = try run_command(arena, io, dir, edit.command);
            return if (res.ok) null else try arena.print("{s} failed: {s}{s}", .{
                edit.command[0], tail(res.stdout), tail(res.stderr),
            });
        },
    }
}

fn tail(text: []const u8) []const u8 {
    return text[text.len -| 600..];
}

/// `word` is in `text` and is not a part of a longer word or number.
fn has_word(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| : (from = at + 1) {
        const end = at + word.len;
        const open = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const closed = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (open and closed) return true;
    }
    return false;
}

const Row = struct {
    task: []const u8,
    repo: []const u8,
    language: Language,
    model: []const u8,
    thinking: []const u8,
    repeat: usize,
    pass: bool,
    reason: ?[]const u8,
    wall_ms: i64,
    trace: Trace,
};

fn run_task(
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    repo: Repo,
    task: Task,
    dir: []const u8,
    options: Options,
    repeat: usize,
) !bool {
    try out.print("RUN  {s} model={s} thinking={s} ... ", .{
        task.id, options.model, options.thinking,
    });
    try out.flush();
    const mode = switch (task.grader) {
        .answer => "read-only",
        .edit => "full",
    };
    const argv = [_][]const u8{
        options.bin_path, "-p",           task.prompt,       "--dir",          dir,
        "--model",        options.model,  "--thinking",      options.thinking, "--mode",
        mode,             "--no-session", "--output-format", "stream-json",
    };
    const started = Io.Timestamp.now(io, .awake);
    const run: ?std.process.RunResult = std.process.run(arena, io, .{
        .argv = &argv,
        .stdout_limit = .limited(STREAM_BYTES_MAX),
        .stderr_limit = .limited(COMMAND_BYTES_MAX),
        .timeout = deadline_after(io, RUN_TIMEOUT_S_MAX),
    }) catch |err| switch (err) {
        error.Timeout => null,
        else => |rest| return rest,
    };
    const wall_ms: i64 = @intCast(
        @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms),
    );
    if (run) |res| {
        const model_slug = try arena.dupe(u8, options.model);
        std.mem.replaceScalar(u8, model_slug, '/', '-');
        const log_path = try arena.print("{s}/{s}-{s}-{s}-{d}.jsonl", .{
            options.out_dir, task.id, model_slug, options.thinking, repeat,
        });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = res.stdout });
    }
    var failure: ?[]const u8 = if (run == null) "timeout" else null;
    const trace: Trace = if (run) |res| measure(arena, res.stdout) catch |err| switch (err) {
        error.OutOfMemory => |rest| return rest,
        else => |rest| invalid: {
            failure = try arena.print("the stream is not valid: {t}", .{rest});
            break :invalid .{};
        },
    } else .{};
    const reason: ?[]const u8 = if (failure) |text|
        text
    else if (!trace.completed)
        try arena.print("the run did not complete: {s}", .{tail(run.?.stderr)})
    else
        grade(arena, io, dir, task.grader, trace.answer) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |rest| return rest,
            else => |rest| try arena.print("the grader failed: {t}", .{rest}),
        };
    try append_row(arena, io, options.out_dir, .{
        .task = task.id,
        .repo = repo.name,
        .language = repo.language,
        .model = options.model,
        .thinking = options.thinking,
        .repeat = repeat,
        .pass = reason == null,
        .reason = reason,
        .wall_ms = wall_ms,
        .trace = trace,
    });
    try out.print("{s} ({d} ms, {d} turns){s}{s}\n", .{
        if (reason == null) "OK" else "FAIL",
        wall_ms,
        trace.turns,
        if (reason == null) "" else ": ",
        reason orelse "",
    });
    try out.flush();
    return reason == null;
}

fn append_row(arena: Allocator, io: Io, out_dir: []const u8, row: Row) !void {
    const path = try arena.print("{s}/oss.jsonl", .{out_dir});
    const before = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(RESULTS_BYTES_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |rest| return rest,
    };
    var text: Io.Writer.Allocating = .init(arena);
    try text.writer.writeAll(before);
    try std.json.Stringify.value(row, .{}, &text.writer);
    try text.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.written() });
}

/// One script that the model sent.
const Script = struct {
    /// The model message that holds the script; scripts of one message share the number.
    turn: u32,
    /// From the end of the last result (or the start of the run) until the script arrived.
    until_script_ms: i64,
    script_bytes: usize = 0,
    codemode_ms: i64 = 0,
    result_bytes: usize = 0,
    /// Codemode functions that the script called.
    calls: u32 = 0,
    /// The calls that failed, and the script itself when it stopped.
    errors: u32 = 0,
};

const Trace = struct {
    completed: bool = false,
    /// Model messages: those with scripts, and the answer.
    turns: u32 = 0,
    output_tokens: u64 = 0,
    /// Null when the catalog has no price for a request of the run.
    cost_usd: ?f64 = null,
    /// From the start of the run to the start of the first script that changed a file.
    first_edit_ms: ?i64 = null,
    /// From the last result to the end of the answer.
    answer_ms: ?i64 = null,
    answer: []const u8 = "",
    scripts: []const Script = &.{},
};

const EventType = enum {
    @"turn.started",
    @"item.started",
    @"item.completed",
    @"stats.updated",
    @"turn.completed",
    result,
};
const Event = struct {
    type: []const u8,
    at: ?[]const u8 = null,
    data: std.json.Value = .null,
    result: ?[]const u8 = null,
};
const Item = struct {
    id: []const u8,
    kind: []const u8,
    status: []const u8,
    data: std.json.Value,
};
const ToolCall = struct {
    tool: []const u8,
    args: std.json.Value = .null,
    output: std.json.Value = .null,
    result: std.json.Value = .null,
    parent: ?[]const u8 = null,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
};
const Stats = struct {
    tree_cost: ?struct { total: f64, unknown: u32 } = null,
};
const TurnEnd = struct {
    status: []const u8,
    usage: ?struct { output: u64 = 0 } = null,
};
/// The counters that the host keeps with the result of a script.
const ScriptResult = struct { calls: u32 = 0, error_line: u32 = 0 };

const PARSE: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Read the `stream-json` output of one run.
fn measure(arena: Allocator, stream: []const u8) !Trace {
    var trace: Trace = .{};
    var scripts: std.ArrayList(Script) = .empty;
    var script_ids: std.array_hash_map.String(void) = .empty;
    var open: u32 = 0;
    var start_ms: ?i64 = null;
    var result_ms: i64 = 0;
    var turn_base_ms: i64 = 0;

    var lines = std.mem.tokenizeScalar(u8, stream, '\n');
    while (lines.next()) |line| {
        const event = try std.json.parseFromSliceLeaky(Event, arena, line, PARSE);
        const event_type = std.meta.stringToEnum(EventType, event.type) orelse continue;
        if (event_type == .result) {
            trace.answer = event.result orelse "";
            continue;
        }
        const at_ms = try stamp_ms(event.at orelse return error.EventWithoutTime);
        switch (event_type) {
            .result => unreachable,
            .@"turn.started" => if (start_ms == null) {
                start_ms = at_ms;
                result_ms = at_ms;
            },
            .@"stats.updated" => {
                const stats = try std.json.parseFromValueLeaky(Stats, arena, event.data, PARSE);
                if (stats.tree_cost) |cost| {
                    trace.cost_usd = if (cost.unknown == 0) cost.total else null;
                }
            },
            .@"turn.completed" => {
                const end = try std.json.parseFromValueLeaky(TurnEnd, arena, event.data, PARSE);
                trace.completed = std.mem.eql(u8, end.status, "completed");
                if (end.usage) |usage| trace.output_tokens += usage.output;
                trace.answer_ms = at_ms - result_ms;
            },
            .@"item.started", .@"item.completed" => {
                const item = try std.json.parseFromValueLeaky(Item, arena, event.data, PARSE);
                if (!std.mem.eql(u8, item.kind, "tool_call")) continue;
                const call = try std.json.parseFromValueLeaky(ToolCall, arena, item.data, PARSE);
                // Some backends also show the calls in a script; the script has the totals.
                if (call.parent != null) continue;
                const entry = try script_ids.getOrPut(arena, item.id);
                if (!entry.found_existing) {
                    if (open == 0) {
                        trace.turns += 1;
                        turn_base_ms = result_ms;
                    }
                    open += 1;
                    try scripts.append(arena, .{
                        .turn = trace.turns,
                        .until_script_ms = at_ms - turn_base_ms,
                    });
                }
                if (event_type == .@"item.started") continue;
                const script = &scripts.items[entry.index];
                script.script_bytes = script_len(call.args);
                script.codemode_ms = call.ended_ms - call.started_ms;
                const output = switch (call.output) {
                    .string => |text| text,
                    else => "",
                };
                script.result_bytes = output.len;
                const totals: ScriptResult = switch (call.result) {
                    .object => try std.json.parseFromValueLeaky(
                        ScriptResult,
                        arena,
                        call.result,
                        PARSE,
                    ),
                    else => .{},
                };
                script.calls = totals.calls;
                script.errors = issue_count(output);
                if (totals.error_line != 0 or !std.mem.eql(u8, item.status, "completed"))
                    script.errors += 1;
                if (trace.first_edit_ms == null and changed_files(output)) {
                    trace.first_edit_ms = call.started_ms -
                        (start_ms orelse return error.ScriptBeforeTurn);
                }
                open -= 1;
                result_ms = @max(result_ms, at_ms);
            },
        }
    }
    if (trace.answer.len > 0) trace.turns += 1;
    trace.scripts = scripts.items;
    return trace;
}

fn script_len(args: std.json.Value) usize {
    const object = switch (args) {
        .object => |object| object,
        else => return 0,
    };
    return switch (object.get("code") orelse return 0) {
        .string => |code| code.len,
        else => 0,
    };
}

/// N of the `issues[N]{...}` table, which lists the calls that failed in a script.
fn issue_count(output: []const u8) u32 {
    const HEAD = "issues[";
    if (!std.mem.startsWith(u8, output, HEAD)) return 0;
    const count, _ = std.mem.cutScalar(u8, output[HEAD.len..], ']') orelse return 0;
    return std.fmt.parseInt(u32, count, 10) catch 0;
}

/// The effect trace at the end of a result has a `net:` line when files changed.
fn changed_files(output: []const u8) bool {
    const trace_at = std.mem.findLast(u8, output, "\ntrace[") orelse return false;
    return std.mem.findPos(u8, output, trace_at, "\nnet: ") != null;
}

/// Milliseconds since 1970 of an event time, `2026-12-22T08:16:28.675Z`.
fn stamp_ms(text: []const u8) error{InvalidTime}!i64 {
    if (text.len != 24 or text[10] != 'T' or text[23] != 'Z') return error.InvalidTime;
    const year = try digits(text[0..4]);
    const month = try digits(text[5..7]);
    const day = try digits(text[8..10]);
    if (month < 1 or month > 12) return error.InvalidTime;
    // The year starts in March here, so that the leap day is the last day of a year.
    const y = if (month <= 2) year - 1 else year;
    const m = if (month <= 2) month + 9 else month - 3;
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) +
        @divFloor(153 * m + 2, 5) + day - 1 - 719468;
    const minutes = (days * 24 + try digits(text[11..13])) * 60 + try digits(text[14..16]);
    return (minutes * 60 + try digits(text[17..19])) * 1000 + try digits(text[20..23]);
}

fn digits(text: []const u8) error{InvalidTime}!i64 {
    return std.fmt.parseInt(i64, text, 10) catch return error.InvalidTime;
}

test "oss: event times are milliseconds since 1970" {
    try std.testing.expectEqual(1797927374776, try stamp_ms("2026-12-22T08:16:14.776Z"));
    try std.testing.expectEqual(951782400000, try stamp_ms("2000-02-29T00:00:00.000Z"));
    try std.testing.expectError(error.InvalidTime, stamp_ms("2026-12-22 08:16"));
}

test "oss: an answer word is not a part of a longer word" {
    try std.testing.expect(has_word("**16** classes: `FileField`", "16"));
    try std.testing.expect(!has_word("116 classes, 160 methods", "16"));
    try std.testing.expect(has_word("GenericFileField, FileField", "FileField"));
    try std.testing.expect(!has_word("GenericFileField", "FileField"));
}

/// A repository that no fetch can reach, so that a test does not use the network.
fn test_repo() Repo {
    var repo = REPOS[0];
    repo.url = "absent";
    return repo;
}

test "oss: a folder with files and no .git stays as it is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "mine" });

    const prepared = prepare_clone(arena, io, test_repo(), dir);
    try std.testing.expectError(error.ForeignRepository, prepared);
    const kept = try tmp.dir.readFileAlloc(io, "keep.txt", arena, .limited(64));
    try std.testing.expectEqualStrings("mine", kept);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".git", .{}));
}

test "oss: a repository without the mark gets no fetch and no restore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    _ = try git(arena, io, dir, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "mine" });

    const prepared = prepare_clone(arena, io, test_repo(), dir);
    try std.testing.expectError(error.ForeignRepository, prepared);
    const kept = try tmp.dir.readFileAlloc(io, "keep.txt", arena, .limited(64));
    try std.testing.expectEqualStrings("mine", kept);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".git/FETCH_HEAD", .{}));
}

fn test_event(
    comptime event_type: []const u8,
    comptime second: []const u8,
    comptime data: []const u8,
) []const u8 {
    return "{\"type\":\"" ++ event_type ++ "\",\"at\":\"2026-12-22T08:00:" ++ second ++
        ".000Z\",\"data\":" ++ data ++ "}\n";
}

fn test_script(
    comptime status: []const u8,
    comptime id: []const u8,
    comptime data: []const u8,
) []const u8 {
    return "{\"id\":\"" ++ id ++ "\",\"kind\":\"tool_call\",\"status\":\"" ++ status ++
        "\",\"data\":{\"tool\":\"codemode\"," ++ data ++ "}}";
}

test "oss: a stream gives the times of each script" {
    const stream = comptime test_event("turn.started", "00", "{}") ++
        test_event("item.started", "02", test_script("running", "c1", "\"args\":{}")) ++
        test_event("item.started", "02", test_script("running", "c2", "\"args\":{}")) ++
        test_event("item.completed", "03", test_script("completed", "c1",
            \\"args":{"code":"12345"},"output":"abc","started_ms":1000,"ended_ms":1900
        )) ++
        test_event("item.completed", "04", test_script("failed", "c2",
            \\"args":{"code":"1"},"output":"","result":{"calls":1,"error_line":2},
        ++
            \\"started_ms":2000,"ended_ms":2100
        )) ++
        test_event("item.started", "09", test_script("running", "c3", "\"args\":{}")) ++
        test_event("item.completed", "09", test_script("completed", "e1",
            \\"parent":"c3","started_ms":1797926409000,"ended_ms":1797926409000
        )) ++
        test_event("item.completed", "10", test_script("completed", "c3",
            \\"args":{"code":"edit"},"result":{"calls":4,"error_line":0},
        ++
            \\"output":"issues[2]{line}:\ntrace[1]{line}:\nnet: 1 file",
        ++
            \\"started_ms":1797926409000,"ended_ms":1797926410000
        )) ++
        test_event("stats.updated", "10",
            \\{"tree_cost":{"main":0.5,"subagents":0,"total":0.5,"unknown":0}}
        ) ++
        test_event("turn.completed", "13",
            \\{"status":"completed","usage":{"input":1,"output":70}}
        ) ++
        "{\"type\":\"result\",\"result\":\"done\",\"status\":\"completed\"}\n";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const trace = try measure(arena_state.allocator(), stream);
    try std.testing.expect(trace.completed);
    try std.testing.expectEqual(3, trace.turns);
    try std.testing.expectEqual(70, trace.output_tokens);
    try std.testing.expectEqual(0.5, trace.cost_usd);
    try std.testing.expectEqual(9000, trace.first_edit_ms);
    try std.testing.expectEqual(3000, trace.answer_ms);
    try std.testing.expectEqualDeep(&[_]Script{
        .{
            .turn = 1,
            .until_script_ms = 2000,
            .script_bytes = 5,
            .codemode_ms = 900,
            .result_bytes = 3,
        },
        .{
            .turn = 1,
            .until_script_ms = 2000,
            .script_bytes = 1,
            .codemode_ms = 100,
            .calls = 1,
            .errors = 1,
        },
        .{
            .turn = 2,
            .until_script_ms = 5000,
            .script_bytes = 4,
            .codemode_ms = 1000,
            .result_bytes = 44,
            .calls = 4,
            .errors = 2,
        },
    }, trace.scripts);
}
