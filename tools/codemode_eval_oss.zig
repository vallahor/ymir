//! The `oss` suite of `codemode_eval`: real work in large public repositories.
//!
//! Each repository is a shallow clone at a pinned commit in `~/.cache/ymir-oss/<name>`. Each one
//! has questions with a known answer and edits with a grader. The suite restores the clone
//! before and after each run, and appends one JSON line for each run to `<out>/oss.jsonl`. With
//! two servers it runs arm A and arm B one after the other, and it starts where it stopped.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const RUN_TIMEOUT_S_MAX: i64 = 900;
const COMMAND_TIMEOUT_S_MAX: i64 = 600;
const STREAM_BYTES_MAX: usize = 128 << 20;
const COMMAND_BYTES_MAX: usize = 16 << 20;
const RESULTS_BYTES_MAX: usize = 64 << 20;
const RESULTS_NAME = "oss.jsonl";
/// The runs with no answer, because the provider or the host failed.
const ERRORS_NAME = "oss-errors.jsonl";
const MODELS_MAX = 8;
/// A cell whose provider fails runs again after the wait, up to this number of runs.
const ATTEMPTS_MAX = 3;
const ATTEMPT_WAIT_S = 60;
/// After this many failed runs in a row, a model gets no more runs in this command.
const FAILURES_MAX = 2 * ATTEMPTS_MAX;
/// Set in the git config of each clone that the suite made. The restore deletes files, so it
/// refuses a repository without this mark.
const CLONE_MARK = "ymir.osseval";

const Language = enum { python, javascript, typescript, go, rust, react, svelte };

const TextCheck = struct {
    path: []const u8,
    has: []const []const u8,
};

const Count = struct { name: []const u8, count: u32 };
const Grader = union(enum) {
    /// Words that the answer must contain. A number up to twenty can be in words.
    answer: []const []const u8,
    /// Each name with its number.
    counts: []const Count,
    edit: struct {
        /// The most files that a correct change touches; a moved file counts twice.
        files_max: u32,
        /// Words that no file may contain after the change (changelogs do not count).
        gone: []const []const u8 = &.{},
        checks: []const TextCheck,
        /// A test file that the grader adds before the command. The run never sees it.
        probe: ?struct { path: []const u8, text: []const u8 } = null,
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
    tasks: []const Task,
};

/// The size suffix T works, the error and the help of the three size flags name it, and the
/// tests of the module have a size with T that is valid.
const SIZE_SUFFIX_PROBE =
    \\use grep_cli::parse_human_readable_size;
    \\
    \\#[test]
    \\fn osseval_suffix_t() {
    \\    assert_eq!(2u64 << 40, parse_human_readable_size("2T").unwrap());
    \\    assert_eq!(2u64 << 30, parse_human_readable_size("2G").unwrap());
    \\    assert!(parse_human_readable_size("99999999999T").is_err());
    \\    let bad = parse_human_readable_size("1X").unwrap_err().to_string();
    \\    assert!(bad.contains('T'), "{}", bad);
    \\}
    \\
    \\#[test]
    \\fn osseval_help_and_test() {
    \\    let flags = include_str!("../../core/flags/defs.rs");
    \\    assert!(flags.matches("\\fBT\\fP").count() >= 3);
    \\    let tests = include_str!("../src/human.rs").split("mod tests").nth(1).unwrap();
    \\    assert!(tests.lines().any(|l| l.contains("T\"") && !l.contains("is_err")));
    \\}
    \\
;
const REPOS = [_]Repo{
    .{
        .name = "django",
        .language = .python,
        .url = "https://github.com/django/django.git",
        .commit = "2d4add11fd57b05f7ea48e8b3e89e743c9871aa3",
        .tasks = &.{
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
            .{
                .id = "django-imports",
                .prompt = "How many files of the django package (the django/ folder, " ++
                    "not tests/) " ++
                    "import each of these exceptions by name from django.core.exceptions: " ++
                    "ImproperlyConfigured, ValidationError, FieldError and PermissionDenied? " ++
                    "An import inside a function counts too.",
                .grader = .{ .counts = &.{
                    .{ .name = "ImproperlyConfigured", .count = 69 },
                    .{ .name = "ValidationError", .count = 30 },
                    .{ .name = "FieldError", .count = 16 },
                    .{ .name = "PermissionDenied", .count = 10 },
                } },
            },
        },
    },
    .{
        .name = "eslint",
        .language = .javascript,
        .url = "https://github.com/eslint/eslint.git",
        .commit = "90c1db9a9676a7e2163158b37aef0b61a37a9820",
        .tasks = &.{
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
        .tasks = &.{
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
            .{
                .id = "vue-warn-calls",
                .prompt = "How many calls of the warn helper does the source of each of these " ++
                    "packages have: runtime-core, runtime-dom, reactivity, server-renderer and " ++
                    "compiler-sfc? Leave out the tests, console.warn, ctx.warn and the " ++
                    "definitions of warn.",
                .grader = .{ .counts = &.{
                    .{ .name = "runtime-core", .count = 127 },
                    .{ .name = "runtime-dom", .count = 21 },
                    .{ .name = "reactivity", .count = 12 },
                    .{ .name = "server-renderer", .count = 6 },
                    .{ .name = "compiler-sfc", .count = 4 },
                } },
            },
        },
    },
    .{
        .name = "cli",
        .language = .go,
        .url = "https://github.com/cli/cli.git",
        .commit = "5402e207ee89f2f3dc52779c3edde632485074cd",
        .tasks = &.{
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
            .{
                .id = "cli-new-calls",
                .prompt = "Three of our own packages have a constructor with the name New: " ++
                    "internal/tableprinter, internal/prompter and " ++
                    "pkg/cmd/project/shared/client. " ++
                    "How many times does the code call each one? Leave out the tests.",
                .grader = .{ .counts = &.{
                    .{ .name = "tableprinter", .count = 33 },
                    .{ .name = "prompter", .count = 2 },
                    .{ .name = "client", .count = 19 },
                } },
            },
        },
    },
    .{
        .name = "ripgrep",
        .language = .rust,
        .url = "https://github.com/BurntSushi/ripgrep.git",
        .commit = "4649aa9700619f94cf9c66876e9549d83420e16c",
        .tasks = &.{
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
            .{
                .id = "ripgrep-size-suffix",
                .prompt = "The flags that take a size, such as --max-filesize, accept the " ++
                    "suffixes K, M and G. Make them accept T too (1T is 1024G). Update the help " ++
                    "of these flags and the message for a bad size, and add a test for the new " ++
                    "suffix.",
                .grader = .{ .edit = .{
                    .files_max = 5,
                    .checks = &.{},
                    .probe = .{ .path = "crates/cli/tests/osseval.rs", .text = SIZE_SUFFIX_PROBE },
                    .command = &.{ "cargo", "test", "--quiet", "-p", "grep-cli" },
                } },
            },
        },
    },
    .{
        .name = "excalidraw",
        .language = .react,
        .url = "https://github.com/excalidraw/excalidraw.git",
        .commit = "817d8c553c3389650f8b4503984a6d4a5d2f0c11",
        .tasks = &.{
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
            .{
                .id = "excalidraw-captures",
                .prompt = "In packages/excalidraw/components/App.tsx, how many times does the " ++
                    "code call this.store.shouldCaptureIncrement(), and which methods of App " ++
                    "make these calls? Give the total and the name of each method.",
                .grader = .{ .answer = &.{
                    "15",
                    "handleCanvasDoubleClick",
                    "onPointerUpFromPointerDownHandler",
                    "syncActionResult",
                    "addElementsFromPasteOrLibrary",
                    "addTextFromPaste",
                    "onKeyDown",
                    "setActiveTool",
                    "handleTextWysiwyg",
                    "startImageCropping",
                    "finishImageCropping",
                    "eraseElements",
                } },
            },
        },
    },
    .{
        .name = "chat-ui",
        .language = .svelte,
        .url = "https://github.com/huggingface/chat-ui.git",
        .commit = "eaba4882f0980d1c03c06dfe88626b66b43d3214",
        .tasks = &.{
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
            .{
                .id = "chat-ui-unused-exports",
                .prompt = "Which functions, classes and constants that the files in " ++
                    "src/lib/server export by name does no other file of the repository import? " ++
                    "Leave out types, interfaces and default exports, also each name that its " ++
                    "file exports both by name and as the default. An export that only its " ++
                    "own file uses belongs in the list. Give the number and the names.",
                .grader = .{ .answer = &.{
                    "11",
                    "generateCsrfToken",
                    "calculateEmbedding",
                    "validateEmbeddingModelById",
                    "fileToImageBlock",
                    "convertImage",
                    "chooseImageSize",
                    "resizeImage",
                    "generateTitle",
                    "configTools",
                    "usageLimitsSchema",
                    "stringifyHTMLElement",
                } },
            },
        },
    },
};

pub const Options = struct {
    /// One model, or more with a comma between them.
    model: []const u8,
    thinking: []const u8,
    /// The server of arm A.
    bin_path: []const u8,
    /// The server of arm B; null runs arm A only.
    bin_b_path: ?[]const u8,
    /// A prepared state folder. Each arm gets a copy (`<path>-a`, `<path>-b`) as its state, so
    /// that a run does not touch the state of the user. Null uses the state of the user.
    state_path: ?[]const u8,
    environ: *const std.process.Environ.Map,
    out_dir: []const u8,
    /// The folder that holds the clones.
    root: []const u8,
    repeats: u32,
    verify_graders: bool,
};

pub const Tally = struct {
    ran: u32 = 0,
    passed: u32 = 0,
    /// Cells of an earlier command with the same output folder.
    kept: u32 = 0,
    /// Cells with no result, because the provider or the host failed.
    failed: u32 = 0,
};

const Arm = enum { a, b };

/// One measurement. A cell in the results file does not run again.
const Cell = struct {
    /// The rows from before the arms have none.
    arm: Arm = .a,
    task: []const u8,
    model: []const u8,
    thinking: []const u8,
    repeat: usize,

    fn eql(cell: Cell, other: Cell) bool {
        return cell.arm == other.arm and cell.repeat == other.repeat and
            std.mem.eql(u8, cell.task, other.task) and
            std.mem.eql(u8, cell.model, other.model) and
            std.mem.eql(u8, cell.thinking, other.thinking);
    }
};

/// The arms of one pair in their order. The first arm changes with each repeat. It also
/// changes with the task and the model, so that an odd number of repeats stays balanced.
fn pair_order(repeat: usize, task_index: usize, model_index: usize) [2]Arm {
    return if ((repeat + task_index + model_index) % 2 == 1) .{ .a, .b } else .{ .b, .a };
}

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
    if (options.verify_graders) return verify_graders(arena, io, out, task_arg, options.root);
    var models_buffer: [MODELS_MAX][]const u8 = undefined;
    var models: std.ArrayList([]const u8) = .initBuffer(&models_buffer);
    var specs = std.mem.splitScalar(u8, options.model, ',');
    while (specs.next()) |spec| models.appendBounded(spec) catch return error.TooManyModels;
    var servers: std.enums.EnumArray(Arm, ?Server) = .initFill(null);
    servers.set(.a, try prepare_server(arena, io, .a, options.bin_path, options));
    if (options.bin_b_path) |path|
        servers.set(.b, try prepare_server(arena, io, .b, path, options));

    const finished = try read_finished(arena, io, options.out_dir);
    var tally: Tally = .{};
    var failures: [MODELS_MAX]u32 = @splat(0);
    for (1..options.repeats + 1) |repeat| {
        var task_index: usize = 0;
        for (REPOS) |repo| for (repo.tasks) |task| {
            defer task_index += 1;
            if (task_arg) |id| if (!std.mem.eql(u8, id, task.id)) continue;
            const dir = try arena.print("{s}/{s}", .{ options.root, repo.name });
            for (models.items, failures[0..models.items.len], 0..) |model, *failed, model_index| {
                for (pair_order(repeat, task_index, model_index), 1..) |arm, place| {
                    const cell: Cell = .{
                        .arm = arm,
                        .task = task.id,
                        .model = model,
                        .thinking = options.thinking,
                        .repeat = repeat,
                    };
                    const server = servers.get(arm) orelse continue;
                    if (is_finished(finished, cell)) {
                        tally.kept += 1;
                        continue;
                    }
                    const outcome: Outcome = for (0..ATTEMPTS_MAX) |attempt| {
                        if (failed.* >= FAILURES_MAX) break .failed;
                        if (attempt > 0) try io.sleep(.fromSeconds(ATTEMPT_WAIT_S), .awake);
                        try prepare_clone(arena, io, repo, dir);
                        const result = run_task(
                            arena,
                            io,
                            out,
                            repo,
                            task,
                            dir,
                            server,
                            cell,
                            @intCast(place),
                            options.out_dir,
                        );
                        try restore_clone(arena, io, repo, dir);
                        const outcome = try result;
                        if (outcome != .failed) {
                            failed.* = 0;
                            break outcome;
                        }
                        failed.* += 1;
                    } else .failed;
                    switch (outcome) {
                        .failed => tally.failed += 1,
                        .pass, .wrong => tally.ran += 1,
                    }
                    if (outcome == .pass) tally.passed += 1;
                }
            }
        };
    }
    return tally;
}

/// Each edit grader must refuse a repository with no change.
fn verify_graders(
    arena: Allocator,
    io: Io,
    out: *Io.Writer,
    task_arg: ?[]const u8,
    root: []const u8,
) !Tally {
    var tally: Tally = .{};
    for (REPOS) |repo| {
        for (repo.tasks) |task| {
            if (task_arg) |id| if (!std.mem.eql(u8, id, task.id)) continue;
            if (task.grader != .edit) continue;
            const dir = try arena.print("{s}/{s}", .{ root, repo.name });
            try prepare_clone(arena, io, repo, dir);
            tally.ran += 1;
            const graded = grade(arena, io, dir, task.grader, "");
            try restore_clone(arena, io, repo, dir);
            const reason = try graded;
            if (reason != null) tally.passed += 1;
            try out.print("GRADER {s}: {s}\n", .{
                task.id, reason orelse "FAIL: it passes with no change",
            });
            try out.flush();
        }
    }
    return tally;
}

/// The server of one arm and the environment that it runs in.
const Server = struct { bin_path: []const u8, environ: *const std.process.Environ.Map };

fn prepare_server(
    arena: Allocator,
    io: Io,
    arm: Arm,
    bin_path: []const u8,
    options: Options,
) !Server {
    const cwd = Io.Dir.cwd();
    const template = options.state_path orelse
        return .{ .bin_path = bin_path, .environ = options.environ };
    const path = try cwd.realPathFileAlloc(io, template, arena);
    const state = try arena.print("{s}-{t}", .{ path, arm });
    const present = if (cwd.access(io, state, .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => |rest| return rest,
    };
    if (!present) {
        const partial = try arena.print("{s}.partial", .{state});
        try cwd.deleteTree(io, partial);
        const copied = try run_command(arena, io, ".", &.{ "cp", "-R", path, partial });
        if (!copied.ok) {
            std.debug.print("cp {s}: {s}\n", .{ path, copied.stderr });
            return error.StateCopyFailed;
        }
        try cwd.rename(partial, cwd, state, io);
    }
    const environ = try arena.create(std.process.Environ.Map);
    environ.* = try options.environ.clone(arena);
    try environ.put("YMIR_STATE_DIR", state);
    return .{ .bin_path = bin_path, .environ = environ };
}

fn is_finished(finished: []const Cell, cell: Cell) bool {
    for (finished) |other| if (cell.eql(other)) return true;
    return false;
}

/// The cells of the results file.
fn read_finished(arena: Allocator, io: Io, out_dir: []const u8) ![]const Cell {
    const path = try arena.print("{s}/{s}", .{ out_dir, RESULTS_NAME });
    const text = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(RESULTS_BYTES_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |rest| return rest,
    };
    var cells: std.ArrayList(Cell) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line|
        try cells.append(arena, try std.json.parseFromSliceLeaky(Cell, arena, line, PARSE));
    return cells.items;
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
            for (words) |word| if (!has_word(answer, word) and !has_number_word(answer, word))
                return try arena.print("the answer does not name {s}", .{word});
            return null;
        },
        .counts => |counts| {
            for (counts, 0..) |count, index| if (!has_count(answer, counts, index))
                return try arena.print("the answer does not give {d} for {s}", .{
                    count.count, count.name,
                });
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
            if (edit.probe) |probe| {
                const path = try arena.print("{s}/{s}", .{ dir, probe.path });
                try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse dir);
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = probe.text });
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

const NUMBER_WORDS = [_][]const u8{
    "zero",     "one",     "two",     "three",     "four",     "five",     "six",
    "seven",    "eight",   "nine",    "ten",       "eleven",   "twelve",   "thirteen",
    "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty",
};

/// `number` is in `text` as an English word.
fn has_number_word(text: []const u8, number: []const u8) bool {
    const value = std.fmt.parseInt(u32, number, 10) catch return false;
    if (value >= NUMBER_WORDS.len) return false;
    var rest = text;
    while (std.ascii.findIgnoreCase(rest, NUMBER_WORDS[value])) |at| {
        const end = at + NUMBER_WORDS[value].len;
        const open = at == 0 or !(std.ascii.isAlphanumeric(rest[at - 1]) or rest[at - 1] == '-');
        const closed = end == rest.len or !std.ascii.isAlphanumeric(rest[end]);
        if (open and closed) return true;
        rest = rest[end..];
    }
    return false;
}

/// A line of `text` gives the name its number: the nearest one after the name, or else the last
/// one before it. A number in the same clause as the name comes before one in another clause, so
/// that "33 for a, 19 for b" gives 33 to a. The next name and the name before are the limits.
/// A line with no number takes the next one too. Later mentions in the same line do not count.
/// The number of a list item or of a heading is not a count.
fn has_count(text: []const u8, counts: []const Count, index: usize) bool {
    const name = counts[index].name;
    var from: usize = 0;
    while (find_name(text, from, name)) |at| {
        from = at + 1;
        const line = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |feed| feed + 1 else 0;
        const line_end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        var start = line + marker_len(text[line..at]);
        var end = line_end;
        var next = line_end;
        if (nearest_number(text[start..end], .after) == null) {
            next = std.mem.findNonePos(u8, text, end, "\r\n ") orelse text.len;
            end = std.mem.findScalarPos(u8, text, next, '\n') orelse text.len;
            next += marker_len(text[next..end]);
        }
        for (counts, 0..) |other, other_index| {
            if (other_index == index) continue;
            var other_from = start;
            while (find_name(text[0..end], other_from, other.name)) |other_at| {
                if (other_at < at) start = other_at + other.name.len else end = other_at;
                other_from = other_at + 1;
                if (other_at > at) break;
            }
        }
        const after = nearest_number(text[at + name.len .. @min(line_end, end)], .after);
        const before = nearest_number(text[start..at], .before);
        const below = nearest_number(text[@min(next, end)..end], .after);
        const number = for ([_]?Number{ after, before }) |side| {
            if (side) |found| if (found.same_clause) break found;
        } else after orelse before orelse below orelse continue;
        if (number.value == counts[index].count) return true;
        from = line_end;
    }
    return false;
}

const Number = struct {
    value: u32,
    /// No clause ends between the number and the name.
    same_clause: bool,
};

/// The number in `text` that is nearest to a name. `side` is the side of the name that has `text`.
/// The line in a place such as `table.go:33` is not a number.
fn nearest_number(text: []const u8, side: enum { before, after }) ?Number {
    var nearest: ?Number = null;
    var end: usize = 0;
    while (std.mem.findAnyPos(u8, text, end, std.ascii.letters ++ "0123456789")) |start| {
        end = start;
        while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
        if (is_place(text[0..start])) continue;
        const hyphen = start > 0 and text[start - 1] == '-';
        const value = std.fmt.parseInt(u32, text[start..end], 10) catch
            for (NUMBER_WORDS, 0..) |word, value| {
                if (!hyphen and std.ascii.eqlIgnoreCase(word, text[start..end]))
                    break @as(u32, @intCast(value));
            } else continue;
        switch (side) {
            .after => return .{ .value = value, .same_clause = !has_clause_end(text[0..start]) },
            .before => nearest = .{ .value = value, .same_clause = !has_clause_end(text[end..]) },
        }
    }
    return nearest;
}

fn has_clause_end(text: []const u8) bool {
    for ([_][]const u8{ ",", ";", ". ", " and " }) |mark|
        if (std.mem.find(u8, text, mark) != null) return true;
    return false;
}

/// `text` ends with a file extension and a colon, such as `table.go:`.
fn is_place(text: []const u8) bool {
    if (!std.mem.endsWith(u8, text, ":")) return false;
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return false;
    const extension = text[dot + 1 .. text.len - 1];
    if (extension.len == 0 or extension.len > 3) return false;
    return for (extension) |byte| {
        if (!std.ascii.isLower(byte)) break false;
    } else true;
}

/// The length of the list or heading marker that starts `line`, such as `2. ` or `## **2.** `.
/// It is 0 when the marker has no number.
fn marker_len(line: []const u8) usize {
    const open = std.mem.findNone(u8, line, " \t#>*_-+") orelse return 0;
    const close = std.mem.findNonePos(u8, line, open, "0123456789") orelse return 0;
    if (close == open or close + 1 >= line.len) return 0;
    const marked = switch (line[close]) {
        '.', ')' => switch (line[close + 1]) {
            ' ', '\t', '*', '_' => true,
            else => false,
        },
        else => false,
    };
    return if (marked) close + 1 else 0;
}

/// The start of `name` as a word that is not a folder in the path of a file.
fn find_name(text: []const u8, start: usize, name: []const u8) ?usize {
    var from = start;
    while (std.mem.findPos(u8, text, from, name)) |at| : (from = at + 1) {
        const end = at + name.len;
        const open = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const closed = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (open and closed and !is_file_path(text[end..])) return at;
    }
    return null;
}

/// `rest` continues a path down to a file name with an extension, such as `/table.go:33`.
fn is_file_path(rest: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, "/")) return false;
    const path = rest[0 .. std.mem.findAny(u8, rest, " \t\r\n:#*`'\"|,;()[]") orelse rest.len];
    const file = path[std.mem.findScalarLast(u8, path, '/').? + 1 ..];
    const dot = std.mem.findScalarLast(u8, file, '.') orelse return false;
    return dot + 1 < file.len and std.ascii.isAlphanumeric(file[dot + 1]);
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

const Outcome = enum {
    pass,
    wrong,
    /// The provider or the host failed, so the model gave no answer. Not a result.
    failed,
};

const Row = struct {
    arm: Arm,
    /// The run was the first or the second of its pair.
    place: u32,
    bin: []const u8,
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
    server: Server,
    cell: Cell,
    place: u32,
    out_dir: []const u8,
) !Outcome {
    try out.print("RUN  {s} arm={t} model={s} thinking={s} repeat={d} ... ", .{
        cell.task, cell.arm, cell.model, cell.thinking, cell.repeat,
    });
    try out.flush();
    const mode = switch (task.grader) {
        .answer, .counts => "read-only",
        .edit => "full",
    };
    const argv = [_][]const u8{
        server.bin_path, "-p",           task.prompt,       "--dir",       dir,
        "--model",       cell.model,     "--thinking",      cell.thinking, "--mode",
        mode,            "--no-session", "--output-format", "stream-json",
    };
    const started = Io.Timestamp.now(io, .awake);
    const run = try run_agent(arena, io, &argv, server.environ);
    const wall_ms: i64 = @intCast(
        @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms),
    );
    // A run that reached its deadline can end in the middle of a line.
    const stream = run.stdout[0..if (std.mem.findScalarLast(u8, run.stdout, '\n')) |end|
        end + 1
    else
        0];
    var invalid: ?[]const u8 = null;
    const trace: Trace = measure(arena, stream) catch |err| switch (err) {
        error.OutOfMemory => |rest| return rest,
        else => |rest| invalid: {
            invalid = try arena.print("the stream is not valid: {t}", .{rest});
            break :invalid .{};
        },
    };
    const no_answer: ?[]const u8 = if (invalid) |text|
        text
    else if (trace.provider_error.len > 0)
        try arena.print("provider: {s}", .{trace.provider_error})
    else if (!trace.completed and !run.timed_out)
        try arena.print("the run did not complete: {s}", .{tail(run.stderr)})
    else
        null;
    const reason: ?[]const u8 = if (no_answer) |text|
        text
    else if (run.timed_out)
        "timeout"
    else
        grade(arena, io, dir, task.grader, trace.answer) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |rest| return rest,
            else => |rest| try arena.print("the grader failed: {t}", .{rest}),
        };
    const outcome: Outcome = if (no_answer != null)
        .failed
    else if (reason == null) .pass else .wrong;

    const model_slug = try arena.dupe(u8, cell.model);
    std.mem.replaceScalar(u8, model_slug, '/', '-');
    const log_path = try arena.print("{s}/{s}-{s}-{s}-{t}-{d}{s}.jsonl", .{
        out_dir,  cell.task,   model_slug,                               cell.thinking,
        cell.arm, cell.repeat, if (outcome == .failed) "-error" else "",
    });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = run.stdout });
    const results = if (outcome == .failed) ERRORS_NAME else RESULTS_NAME;
    try append_row(arena, io, try arena.print("{s}/{s}", .{ out_dir, results }), .{
        .arm = cell.arm,
        .place = place,
        .bin = server.bin_path,
        .task = cell.task,
        .repo = repo.name,
        .language = repo.language,
        .model = cell.model,
        .thinking = cell.thinking,
        .repeat = cell.repeat,
        .pass = outcome == .pass,
        .reason = reason,
        .wall_ms = wall_ms,
        .trace = trace,
    });
    try out.print("{s} ({d} ms, {d} turns){s}{s}\n", .{
        switch (outcome) {
            .pass => "OK",
            .wrong => "FAIL",
            .failed => "NO ANSWER",
        },
        wall_ms,
        trace.turns,
        if (reason == null) "" else ": ",
        reason orelse "",
    });
    try out.flush();
    return outcome;
}

const AgentRun = struct { stdout: []const u8, stderr: []const u8, timed_out: bool };

/// `std.process.run`, but a run that reaches its deadline keeps its output.
fn run_agent(
    arena: Allocator,
    io: Io,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
) !AgentRun {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var readers: Io.File.MultiReader = undefined;
    readers.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();
    const deadline = deadline_after(io, RUN_TIMEOUT_S_MAX);
    const timed_out = while (readers.fill(64, deadline)) |_| {
        if (readers.reader(0).buffered().len > STREAM_BYTES_MAX) return error.StreamTooLong;
        if (readers.reader(1).buffered().len > COMMAND_BYTES_MAX) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => false,
        error.Timeout => true,
        else => |rest| return rest,
    };
    if (!timed_out) {
        try readers.checkAnyError();
        _ = try child.wait(io);
    }
    return .{
        .stdout = try readers.toOwnedSlice(0),
        .stderr = try readers.toOwnedSlice(1),
        .timed_out = timed_out,
    };
}

fn append_row(arena: Allocator, io: Io, path: []const u8, row: Row) !void {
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
    /// The input that the cache did not hold.
    input_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Scripts, their failed calls and stops, and the bytes of their results.
    codemode_calls: u32 = 0,
    script_errors: u32 = 0,
    result_bytes: usize = 0,
    /// From the start of the run until the first script arrived.
    first_script_ms: ?i64 = null,
    /// The time of the run when no script ran: the provider, with its retries, and the host.
    provider_ms: ?i64 = null,
    /// Requests that the host sent again, and the waits before them.
    retries: u32 = 0,
    retry_wait_ms: i64 = 0,
    /// Why the run has no answer. Also set when the deadline came during a retry.
    provider_error: []const u8 = "",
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
    @"status.updated",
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
const Status = struct {
    retry: ?struct {
        delay_ms: i64,
        @"x-ymir/error": []const u8 = "",
        @"x-ymir/cause": []const u8 = "",
    } = null,
};
/// An answer that a failed request ended.
const Message = struct { @"x-ymir/error": []const u8 = "" };
const ItemKind = enum { tool_call, agent_message, reasoning };
const TurnEnd = struct {
    status: []const u8,
    usage: ?struct {
        input: u64 = 0,
        output: u64 = 0,
        cache_read: u64 = 0,
        cache_write: u64 = 0,
    } = null,
};
/// The counters that the host keeps with the result of a script.
const ScriptResult = struct { calls: u32 = 0, error_line: u32 = 0 };

const PARSE: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Read the `stream-json` output of one run.
fn measure(arena: Allocator, stream: []const u8) !Trace {
    var trace: Trace = .{};
    var scripts: std.ArrayList(Script) = .empty;
    var script_ids: std.array_hash_map.String(void) = .empty;
    var spans: std.ArrayList(Span) = .empty;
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
            .@"status.updated" => {
                const status = try std.json.parseFromValueLeaky(Status, arena, event.data, PARSE);
                const retry = status.retry orelse continue;
                trace.retries += 1;
                trace.retry_wait_ms += retry.delay_ms;
                trace.provider_error = try arena.print("{s}: {s}", .{
                    retry.@"x-ymir/cause", retry.@"x-ymir/error",
                });
            },
            .@"turn.completed" => {
                const end = try std.json.parseFromValueLeaky(TurnEnd, arena, event.data, PARSE);
                trace.completed = std.mem.eql(u8, end.status, "completed");
                if (trace.completed) trace.provider_error = "";
                if (end.usage) |usage| {
                    trace.input_tokens += usage.input;
                    trace.cache_read_tokens += usage.cache_read;
                    trace.cache_write_tokens += usage.cache_write;
                    trace.output_tokens += usage.output;
                }
                trace.provider_ms = at_ms - (start_ms orelse return error.EndBeforeTurn) -
                    covered_ms(spans.items);
                trace.answer_ms = at_ms - result_ms;
            },
            .@"item.started", .@"item.completed" => {
                const item = try std.json.parseFromValueLeaky(Item, arena, event.data, PARSE);
                const kind = std.meta.stringToEnum(ItemKind, item.kind) orelse continue;
                trace.provider_error = if (kind == .agent_message)
                    (try std.json.parseFromValueLeaky(
                        Message,
                        arena,
                        item.data,
                        PARSE,
                    )).@"x-ymir/error"
                else
                    "";
                if (kind != .tool_call) continue;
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
                try spans.append(arena, .{ .start = call.started_ms, .end = call.ended_ms });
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
    trace.codemode_calls = @intCast(scripts.items.len);
    if (scripts.items.len > 0) trace.first_script_ms = scripts.items[0].until_script_ms;
    for (scripts.items) |script| {
        trace.script_errors += script.errors;
        trace.result_bytes += script.result_bytes;
    }
    return trace;
}

const Span = struct {
    start: i64,
    end: i64,

    fn is_before(_: void, left: Span, right: Span) bool {
        return left.start < right.start;
    }
};

/// The time that one span or more covers. Sorts the spans.
fn covered_ms(spans: []Span) i64 {
    std.mem.sort(Span, spans, {}, Span.is_before);
    var covered: i64 = 0;
    var until: i64 = 0;
    for (spans) |span| {
        covered += @max(0, span.end - @max(span.start, until));
        until = @max(until, span.end);
    }
    return covered;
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

test "oss: a number in words is the number" {
    try std.testing.expect(has_number_word("Eleven exports are unused", "11"));
    try std.testing.expect(!has_number_word("twenty-two or fourteen", "2"));
    try std.testing.expect(!has_number_word("fourteen", "4"));
    try std.testing.expect(!has_number_word("sixty-nine", "69"));
}

test "oss: a count belongs to its name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const grader: Grader = .{ .counts = &.{
        .{ .name = "tableprinter", .count = 33 },
        .{ .name = "client", .count = 19 },
        .{ .name = "prompter", .count = 2 },
    } };
    const right = [_][]const u8{
        "| internal/tableprinter | 33 |\n| shared/client | 19 |\n| prompter | 2 |",
        "tableprinter: 33, client: 19, prompter: 2",
        "33 for `tableprinter.New`, 19 for `client.New` and two for `prompter.New`.",
        "**tableprinter**\n\n33 calls\n**client**\n19 calls\n**prompter**\ntwo calls",
        "1. tableprinter - **33** calls\n2. client - **19** calls\n3. prompter - **2** calls",
        "internal/tableprinter/src: 33\n`shared/client/`: 19\n./internal/prompter/...: 2",
        "## 1. tableprinter\n33 calls\n## 2. client\n19 calls\n## 3. prompter\n2 calls",
        "33 calls of tableprinter.New, 19 calls of client.New and 2 calls of prompter.New",
        "The 3 packages: tableprinter 33 (32 in pkg/cmd), client 19, prompter 2 in 1 file",
        "tableprinter (table_printer.go:42): 33\nclient, called 19 times\n| 2 | prompter |",
    };
    const wrong = [_][]const u8{
        "",
        "tableprinter: 34, client: 19, prompter: 2",
        "tableprinter: 19, client: 33, prompter: 2",
        "| tableprinter | 133 |\n| client | 19 |\n| prompter | 2 |",
        "tableprinter: 34\nclient: 19\nprompter: 2\ntableprinter/table.go:33",
        "tableprinter, client and prompter: 54 calls",
        "1. tableprinter - 33 calls\n2. prompter - 3 calls\n3. client - 19 calls",
        "## 1. tableprinter: 33\n## **2.** prompter: 3\n## 3. client: 19",
        "tableprinter: 33\nclient: 19\nprompter\n2. Other packages: 3",
        "tableprinter: 33, client: 19, prompter: 3 calls in 2 files",
        "tableprinter.New: 34 calls (33 in pkg/cmd, " ++
            "1 in internal/tableprinter/table_printer.go)\nclient.New: 19\nprompter.New: 2",
        "tableprinter.New: 34 calls, 33 of tableprinter.New in pkg/cmd\nclient: 19\nprompter: 2",
    };
    const arena = arena_state.allocator();
    for (right) |answer|
        try std.testing.expectEqual(null, try grade(arena, std.testing.io, ".", grader, answer));
    for (wrong) |answer|
        try std.testing.expect(try grade(arena, std.testing.io, ".", grader, answer) != null);
}

test "oss: the first arm changes from repeat to repeat" {
    try std.testing.expectEqual([2]Arm{ .a, .b }, pair_order(1, 0, 0));
    try std.testing.expectEqual([2]Arm{ .b, .a }, pair_order(2, 0, 0));
    try std.testing.expectEqual([2]Arm{ .a, .b }, pair_order(3, 0, 0));
    try std.testing.expectEqual([2]Arm{ .b, .a }, pair_order(1, 1, 0));
    try std.testing.expectEqual([2]Arm{ .b, .a }, pair_order(1, 0, 1));
}

test "oss: a cell in the results file is finished" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cell: Cell = .{
        .arm = .b,
        .task = "cli-edit",
        .model = "m/one",
        .thinking = "medium",
        .repeat = 2,
    };
    try std.testing.expect(!is_finished(try read_finished(arena, io, dir), cell));
    const path = try arena.print("{s}/" ++ RESULTS_NAME, .{dir});
    for ([_][]const u8{ "cli-question", cell.task }) |task| try append_row(arena, io, path, .{
        .arm = cell.arm,
        .place = 1,
        .bin = "server",
        .task = task,
        .repo = "cli",
        .language = REPOS[0].language,
        .model = cell.model,
        .thinking = cell.thinking,
        .repeat = cell.repeat,
        .pass = false,
        .reason = "timeout",
        .wall_ms = 1,
        .trace = .{},
    });
    const finished = try read_finished(arena, io, dir);
    try std.testing.expect(is_finished(finished, cell));
    var other = cell;
    other.arm = .a;
    try std.testing.expect(!is_finished(finished, other));
    other = cell;
    other.repeat = 3;
    try std.testing.expect(!is_finished(finished, other));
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

test "oss: a provider error is not an answer, and a retry that went through is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const retry = comptime test_event("turn.started", "00", "{}") ++
        test_event("status.updated", "01",
            \\{"busy":true,"retry":{"attempt":1,"max":3,"delay_ms":2000,
        ++
            \\"x-ymir/error":"overloaded","x-ymir/cause":"transient"}}
        );
    const waits = try measure(arena, retry);
    try std.testing.expectEqualStrings("transient: overloaded", waits.provider_error);

    const failed = try measure(arena, retry ++ comptime test_event("item.completed", "05",
        \\{"id":"m1","kind":"agent_message","status":"failed","data":{"text":"",
    ++
        \\"x-ymir/error":"usage limit"}}
    ) ++ test_event("turn.completed", "05", "{\"status\":\"failed\"}"));
    try std.testing.expect(!failed.completed);
    try std.testing.expectEqualStrings("usage limit", failed.provider_error);

    const passed = try measure(arena, retry ++ comptime test_event("item.completed", "05",
        \\{"id":"m1","kind":"agent_message","status":"completed","data":{"text":"done"}}
    ) ++ test_event("turn.completed", "05", "{\"status\":\"completed\"}"));
    try std.testing.expect(passed.completed);
    try std.testing.expectEqualStrings("", passed.provider_error);
    try std.testing.expectEqual(1, passed.retries);
    try std.testing.expectEqual(2000, passed.retry_wait_ms);
}

test "oss: scripts that run together count once" {
    var spans = [_]Span{
        .{ .start = 50, .end = 60 },
        .{ .start = 10, .end = 40 },
        .{ .start = 20, .end = 30 },
        .{ .start = 35, .end = 45 },
    };
    try std.testing.expectEqual(45, covered_ms(&spans));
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
            \\{"status":"completed","usage":{"input":1,"output":70,"cache_read":9}}
        ) ++
        "{\"type\":\"result\",\"result\":\"done\",\"status\":\"completed\"}\n";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const trace = try measure(arena_state.allocator(), stream);
    try std.testing.expect(trace.completed);
    try std.testing.expectEqual(3, trace.turns);
    try std.testing.expectEqual(70, trace.output_tokens);
    try std.testing.expectEqual(1, trace.input_tokens);
    try std.testing.expectEqual(9, trace.cache_read_tokens);
    try std.testing.expectEqual(3, trace.codemode_calls);
    try std.testing.expectEqual(3, trace.script_errors);
    try std.testing.expectEqual(47, trace.result_bytes);
    try std.testing.expectEqual(2000, trace.first_script_ms);
    try std.testing.expectEqual(11000, trace.provider_ms);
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
