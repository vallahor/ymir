//! The recorded codemode golden: 60 scripts with the text and the calls the codemode
//! evaluator must give on one fake catalog. Every case runs, and any other text or calls is a
//! failure: a helper that is missing fails its case, nothing is skipped. The diffs and the
//! counts go to the metric file (metric.zig). A case whose recording depends on the old
//! evaluator's internals keeps its number and has the expected value of this server, with the
//! reason in its `reason` field: an intended difference is that exact text, not a kind of error.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const metric = @import("../metric.zig");
const helpers = @import("helpers.zig");
const help = @import("help.zig");
const checks_config = @import("checks_config.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const root_signature = @import("root_signature.zig");

const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const GOLDEN = @embedFile("testdata/vm_golden.jsonl");

/// The recordings ran without the expect piece: a failure a script does not read does not
/// stop them. The runs here take the same pieces.
const RECORDED_OUTCOME: outcome_pieces.Pieces = blk: {
    var pieces = outcome_pieces.DEFAULT;
    pieces.remove(.expect);
    break :blk pieces;
};

/// The options of a run on a fake and its desk, with the recorded outcome pieces.
fn golden_options(stop: *std.atomic.Value(bool), desk: *Desk) codemode.Options {
    return .{
        .stop = stop,
        .coordination = desk.coordination(),
        .checks = if (desk.fake.process) PROCESS_CHECKS else CHECKS,
        .log_dir = LOG_DIR,
        .outcome = RECORDED_OUTCOME,
    };
}

const Row = struct {
    code: []const u8,
    catalog: []const u8 = "",
    text: []const u8,
    calls: []const u8,
    /// Why the expected value differs from the recording ("": it does not).
    reason: []const u8 = "",
    /// The exact bytes of the files of this case, by path, over the ones of FILES.
    files: ?std.json.Value = null,
};

/// The tools of the golden catalog when a case gives none: the public tools of this server.
const TOOL_NAMES = [_][]const u8{
    "read",
    "write",
    "edit",
    "find",
    "ls",
    "bash",
    "grep",
    "plan",
    "msg",
    "worker",
    "worker_look",
    "claim",
    "check",
    "lsp",
    "decisions",
    "proc_stack",
    "git_state",
    "code_outline",
};

fn effect_of(name: []const u8) catalog_module.Effect {
    const Name = enum { write, edit, claim, bash, check, plan, msg, worker };
    const known = std.meta.stringToEnum(Name, name) orelse return .read;
    return switch (known) {
        .write, .edit, .claim => .write,
        .bash, .check => .process,
        .plan, .msg, .worker => .agents,
    };
}

const CHECK_TEXT =
    \\odin src/a: 2 errors, 0 warnings
    \\src/a.odin:12:5: [in proc foo: proc(x: int) -> (y: [2]int)] error: bad thing
    \\src/a.odin:13: [in proc bar] warning: other
    \\lsp ruff: 1 errors, 0 warnings
    \\b.py:3:1: error: E1
    \\c.py:x: error: no
    \\ d:4: error: space start
    \\e:5: [in struct S: T] note
    \\f:6: [in proc] error: weird
    \\g:7:8 error: no colon
    \\h:99999999999999999999: error: big
;

/// The fake catalog of the golden: every answer depends on the tool name, the argument text
/// and the number of the call in the run.
const Fake = struct {
    arena: Allocator,
    tools: []const Tool,
    files: ?std.json.Value = null,
    process: bool = false,
    calls: std.ArrayList(u8) = .empty,
    // Both fixture routes contribute to the host call number.
    call_count: u32 = 0,
    results: std.ArrayList(Result) = .empty,
    /// The last call was a test_run command: the next bash runs its command.
    after_command: bool = false,
    /// The refusal of a test_run command call; null: the command of process_test_run.
    command_refusal: ?[]const u8 = null,

    fn catalog(fake: *Fake) catalog_module.Catalog {
        return .{ .context = fake, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(context: *anyopaque) []const Tool {
        const fake: *Fake = @ptrCast(@alignCast(context));
        return fake.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const structured = options.structured;
        _ = stop;
        const fake: *Fake = @ptrCast(@alignCast(context));
        try fake.record_call(name, args_json);
        const number = fake.call_count;
        const test_run = std.mem.eql(u8, name, "test_run");
        const bash = std.mem.eql(u8, name, "bash");
        const command = test_run and has(args_json, "\"action\":\"command\"");
        const result = if (command and fake.command_refusal != null)
            Result{ .text = fake.command_refusal.?, .failed = true }
        else if (test_run)
            process_test_run(args_json)
        else if (fake.process and bash and fake.after_command and !has(args_json, "\"background\""))
            BUILT
        else if (fake.process and bash)
            try process_answer(fake.arena, args_json)
        else
            try answer(fake.arena, name, args_json, number, structured, fake.files);
        fake.after_command = fake.process and test_run and has(args_json, "\"command\"");
        const id: CallId = @fromBackingInt(@intCast(fake.results.items.len));
        try fake.results.append(fake.arena, result);
        return id;
    }

    fn record_call(fake: *Fake, name: []const u8, args_json: []const u8) Allocator.Error!void {
        try fake.calls.print(fake.arena, "{s} {s}\n", .{ name, args_json });
        fake.call_count += 1;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const r = fake.results.items[@backingInt(id)];
        return .{
            .text = try arena.dupe(u8, r.text),
            .details_json = try arena.dupe(u8, r.details_json),
            .failed = r.failed,
        };
    }
};

/// The coordination helpers of the golden: they write their calls to the fake's list, and each
/// answer depends on the helper and the argument text.
const Desk = struct {
    fake: *Fake,
    native_wait: bool = false,

    fn coordination(desk: *Desk) helpers.Coordination {
        return .{ .context = desk, .call = call, .native_wait = desk.native_wait };
    }

    fn call(
        context: *anyopaque,
        arena: Allocator,
        helper: helpers.Helper,
        args_json: []const u8,
        _: *const std.atomic.Value(bool),
    ) Allocator.Error!Result {
        _ = arena;
        const desk: *Desk = @ptrCast(@alignCast(context));
        try desk.fake.record_call(@tagName(helper), args_json);
        return coordination_answer(helper, args_json);
    }
};

const DB_ROWS =
    "{\"columns\":[\"n\",\"role\",\"tool\",\"text\",\"at\"],\"rows\":[{\"n\":1,\"role\":\"user\"" ++
    ",\"tool\":\"\",\"text\":\"hi\\nthere\",\"at\":null},{\"n\":2,\"role\":\"assistant\",\"tool" ++
    "\":\"read,bash\",\"text\":\"ok\",\"at\":5}],\"count\":2,\"more\":false,\"text\":\"n " ++
    "role\\n1 user\"}";

fn no_hits(comptime query: []const u8) Result {
    return .{
        .text = "No hit for \"" ++ query ++ "\".\n",
        .details_json = "{\"items\":[],\"fts\":true,\"text\":\"No hit for \\\"" ++ query ++
            "\\\".\\n\"}",
    };
}

fn missing_lesson(comptime id: []const u8) Result {
    return .{
        .text = "lessons: no lesson " ++ id ++ " in this tree (lessons{} lists them)",
        .failed = true,
    };
}

fn coordination_answer(helper: helpers.Helper, args: []const u8) Result {
    return switch (helper) {
        .wait, .wait_workers => if (has(args, "\"seconds\":7"))
            .{ .text = "No mail after 7 s.", .details_json = "{\"outcome\":\"timeout\"}" }
        else if (has(args, "\"call\":9"))
            .{ .text = "mail #9 from w2: the answer", .mail_taken = true }
        else if (has(args, "\"mail\":true") or has(args, "\"call\":2"))
            .{
                .text = "mail #4 from w1: done",
                .details_json = "{\"outcome\":\"found\",\"mail_id\":4}",
            }
        else if (!has(args, "\"ids\""))
            .{ .text = "No mail after 30 s.", .details_json = "{\"outcome\":\"timeout\"}" }
        else
            .{
                .text = "w1 · ended\n\nthe report\nline 2\nw2 · running",
                .details_json = "{\"runs\":[{\"id\":\"w1\",\"state\":\"ended\",\"reason\":\"pass" ++
                    "\",\"report\":\"the report\\nline " ++
                    "2\"},{\"id\":\"w2\",\"state\":\"running\",\"reason\":\"working\"}]}",
            },
        .plan => if (has(args, "\"title\"")) plan: {
            if (!has(args, "\"steps\"")) break :plan .{
                .text = "plan create needs at least one step " ++
                    "(steps={\"...\"} or {{title=\"...\"}}).",
                .failed = true,
            };
            break :plan .{ .text = "plan P7", .details_json = "{\"plan\":7}" };
        } else if (has(args, "\"state\""))
            .{ .text = "step done", .details_json = "{\"ended\":true,\"next_step\":2,\"plan\":7}" }
        else
            .{ .text = "plan P7: t\n  1. s · open" },
        .start => .{
            .text = "started yw_new",
            .details_json = "{\"run\":\"yw_new\",\"text\":\"started yw_new\"}",
        },
        .close => .{ .text = "step 4 closed" },
        .review => .{ .text = "review approve on step 2" },
        .msg => if (has(args, "\"call\":true"))
            .{ .text = "call #4 sent", .details_json = "{\"id\":4,\"state\":\"delivered\"}" }
        else
            .{ .text = "sent", .details_json = "{\"id\":3,\"state\":\"queued\"}" },
        .query => .{
            .text = "id\nw1",
            .details_json = "{\"rows\":[{\"id\":\"w1\"}],\"count\":1,\"more\":false,\"text\":\"i" ++
                "d\\nw1\"}",
        },
        .me => .{
            .text = "w1",
            .details_json = "{\"id\":\"w1\",\"name\":\"a\",\"state\":\"running\",\"plan\":1,\"st" ++
                "ep\":2}",
        },
        .parent => .{ .text = "no parent run", .failed = true },
        .children, .siblings => .{
            .text = "1 run",
            .details_json = "[" ++
                "{\"id\":\"w1\",\"name\":\"a\",\"state\":\"running\",\"plan\":1,\"step\":2}]",
        },
        .db => if (has(args, "bad")) .{
            .text = "db: near \"bad\": syntax error",
            .failed = true,
        } else .{ .text = "n role\n1 user", .details_json = DB_ROWS },
        .claim => if (has(args, "busy"))
            .{
                .text = "2 paths busy\nbusy: a.odin held by w1\r\nbusy: b.odin held by w2",
                .details_json = "{\"outcome\":\"busy\",\"count\":2}",
            }
        else
            .{ .text = "granted", .details_json = "{\"outcome\":\"granted\",\"count\":0}" },
        .done => .{
            .text = "pass · s",
            .details_json = "{\"status\":\"pass\",\"summary\":\"s\",\"line\":\"pass · s\"}",
        },
        .worker => .{
            .text = "w1 · cancelled",
            .details_json = "{\"id\":\"w1\",\"state\":\"cancelled\",\"text\":\"w1 · cancelled\"}",
        },
        .consult => .{ .text = "Use the bell." },
        .ask_user => .{
            .text = "ask_user: the user's question card is not built in this server yet; ask in " ++
                "your final answer.",
            .failed = true,
        },
        .search => if (has(args, "\"query\":\"q\"")) no_hits("q") else no_hits("x"),
        .lessons => if (has(args, "\"since\":\"1.5d\""))
            .{
                .text = "lessons: since \"1.5d\": a day (2026-11-01) or an age (7d)",
                .failed = true,
            }
        else if (has(args, "\"id\":7"))
            missing_lesson("7")
        else if (has(args, "\"id\":2"))
            missing_lesson("2")
        else if (has(args, "\"about\":\"about\""))
            .{ .text = "no lesson about about" }
        else if (has(args, "\"about\":\"w\""))
            .{ .text = "no lesson about w" }
        else if (std.mem.eql(u8, args, "{}"))
            .{ .text = "no lesson about this project" }
        else
            .{
                .text = "lesson 7 [t] x",
                .details_json = "{\"items\":[1,2],\"text\":\"lesson 7 [t] x\"}",
            },
        .lesson => if (std.mem.eql(u8, args, "{}")) .{
            .text = "lesson: topic, title, symptom, cause, fix and cites are the fields " ++
                "(id=N updates one)",
            .failed = true,
        } else if (has(args, "\"verified\":true") and !has(args, "\"symptom\":")) .{
            .text = "lesson: symptom is required (a new lesson: topic, title, symptom, " ++
                "cause, fix, cites)",
            .failed = true,
        } else .{
            .text = "lesson 3 saved: docs/lessons/t/x.md",
            .details_json = "{\"id\":3,\"text\":\"lesson 3 saved: docs/lessons/t/x.md\"}",
        },
        .transcript => .{
            .text = "#1 user: hi there\n#2 assistant [read,bash]: ok",
            .details_json = "{\"items\":[{\"n\":1,\"role\":\"user\",\"text\":\"hi\\nthere\"}," ++
                "{\"n\":2,\"role\":\"assistant\",\"tool\":\"read,bash\",\"text\":\"ok\",\"at\":5" ++
                "}],\"more\":false}",
        },
        else => .{ .text = "not a coordination helper", .failed = true },
    };
}

/// The runners and the gate of the golden's checks.json.
/// The session's spill folder, where a gate runner step writes its log.
const LOG_DIR = "/s/spill";

const CHECKS: checks_config.Config = .{
    .runners = &.{
        .{ .id = "tests", .run = &.{ "./test.sh", "{args}" } },
        .{ .id = "headless", .run = &.{ "sh", "tools/headless_check.sh", "{args}" } },
    },
    .gate = &.{ "./build.sh", "tests", "sh tools/names_check.sh" },
};

/// The test command takes no filters. The headless runner selects a script.
const PROCESS_CHECKS: checks_config.Config = .{
    .runners = &.{
        .{ .id = "tests", .run = &.{ "./test.sh", "pkg" }, .format = "zig", .timeout_s = 60 },
        .{ .id = "headless", .run = &.{ "./headless.sh", "{args}" }, .timeout_s = 60 },
    },
    .gate = CHECKS.gate,
};

const RUNNER_LOG =
    \\error: 'pkg.test.t1' failed:
    \\    FAIL t1
    \\error: 'pkg.test.t2' failed:
    \\    mismatch
    \\    a.zig:7:1: 0x1000 in test.t2 (test)
    \\3 passed; 0 skipped; 2 failed.
;

/// The whole-job spill name from the recording, independent of the runner's own log.
const PROCESS_SPILL =
    \\@@ymir-gate 1 command - build
    \\building
    \\
    \\@@ymir-gate-end 1 0 3
    \\@@ymir-gate 2 tests /tmp/t.log tests
    \\running
    \\
    \\@@ymir-gate-end 2 1 4
    \\@@ymir-gate 3 command - names
    \\checking
;

/// The bash reply of process_test.odin to a command it has no case for.
const BUILT: Result = .{
    .text = "built",
    .details_json = "{\"exit\":0,\"ms\":40,\"lines\":1,\"tail\":\"built\"}",
};

/// The test_run replies of process_test.odin: the runners, a command, a parse that finds no
/// log, and the report of a failed run.
fn process_test_run(args: []const u8) Result {
    if (has(args, "\"runners\"")) return .{
        .text = "{\"tests\":\"./test.sh\",\"headless\":\"sh tools/headless_check.sh\",\"gate\":" ++
            "[\"./build.sh\",\"tests\",\"sh tools/names_check.sh\"]}",
    };
    if (has(args, "\"command\"")) return .{
        .text = "{\"command\":\"./test.sh pkg\",\"timeout\":60,\"log\":\"/tmp/t.log\"}",
    };
    if (has(args, "noparse")) return .{ .text = "no log at /tmp/t.log", .failed = true };
    return .{
        .text = "{\"ok\":false,\"passed\":3,\"failed\":1,\"exit_code\":1,\"log\":\"/tmp/t.log\"," ++
            "\"failures\":[{\"name\":\"t1\"},{\"name\":\"t2\",\"frames\":[\"f\"]}],\"leaks\":[]," ++
            "\"text\":\"FAIL t1\\nmore detail\"}",
    };
}

/// Bash replies from process_test.odin. A completed call can report a nonzero exit.
fn process_answer(arena: Allocator, args: []const u8) Allocator.Error!Result {
    if (has(args, "fail")) return .{ .text = "bash failed\nstack of 42: frame", .failed = true };
    if (has(args, "\"background\"")) return .{
        .text = "started g1",
        .details_json = "{\"exit\":0,\"ms\":1,\"job\":\"g1\",\"state\":\"running\"}",
    };
    const ended = has(args, "\"job\":\"g1\"");
    if (ended or has(args, "\"job\":\"g2\"")) {
        const details = .{
            .exit = @as(u8, if (ended) 1 else 0),
            .ms = @as(u32, if (ended) 9000 else 2500),
            .job = @as([]const u8, if (ended) "g1" else "g2"),
            .state = @as([]const u8, if (ended) "ended" else "running"),
            .spill = PROCESS_SPILL,
        };
        return .{
            .text = if (ended) "g1 ended" else "g2 runs",
            .details_json = try std.json.Stringify.valueAlloc(arena, details, .{}),
        };
    }
    if (has(args, "\"command\":\"./test.sh pkg\"")) {
        const details = .{ .exit = @as(u8, 1), .ms = @as(u32, 40) };
        return .{
            .text = RUNNER_LOG,
            .details_json = try std.json.Stringify.valueAlloc(arena, details, .{}),
            .failed = true,
        };
    }
    if (has(args, "./headless.sh noparse")) return .{
        .text = "no log at /tmp/t.log",
        .failed = true,
    };
    if (has(args, "./headless.sh ")) return .{
        .text = "FAIL testdata/headless/a.txt\nok   0 of 1 scripts",
        .details_json = "{\"exit\":1,\"ms\":40}",
        .failed = true,
    };
    if (has(args, "make test")) return .{
        .text = "err1\nerr2",
        .details_json = "{\"exit\":2,\"ms\":1200,\"lines\":2,\"tail\":\"err1\\nerr2\"}",
    };
    return .{
        .text = "built",
        .details_json = "{\"exit\":0,\"ms\":40,\"lines\":1,\"tail\":\"built\"}",
    };
}

/// A structured bash answer: an ended command with its exit, its milliseconds and its output.
fn ran(exit: u8, ms: u32, output: []const u8) Result {
    const details = switch (exit) {
        0 => if (ms == 40) "{\"exit\":0,\"ms\":40}" else "{\"exit\":0,\"ms\":1200}",
        else => "{\"exit\":1,\"ms\":40}",
    };
    return .{ .text = output, .details_json = details, .failed = exit != 0 };
}

/// A headless run with one failed script.
const HEADLESS_FAILED =
    \\{"exit":1,"state":"failed","ms":900,"output":"FAIL testdata/headless/a.txt\n     script line 3: expect: \"Saved\" not drawn\nok   0 of 1 scripts\n"}
;

/// The gate job's output: build passed, then tests failed and ended the job.
const GATE_ENDED =
    \\{"exit":1,"state":"ended","ms":7000,"job":"g1","spill":"@@ymir-gate 1 command - build\nbuilding\n\n@@ymir-gate-end 1 0 3\n@@ymir-gate 2 tests - tests\nFAIL t1\nmore detail\n\n@@ymir-gate-end 2 1 4\n"}
;
/// The gate job while it runs its third step.
const GATE_RUNNING =
    \\{"state":"running","ms":2500,"job":"g2","spill":"@@ymir-gate 1 command - build\nbuilding\n\n@@ymir-gate-end 1 0 3\n@@ymir-gate 2 tests - tests\n3 passed\n\n@@ymir-gate-end 2 0 4\n@@ymir-gate 3 command - names_check\nchecking\n"}
;

/// The gate job whose runner step wrote its own log: the start line names it.
const GATE_LOG =
    \\{"exit":1,"state":"ended","ms":5000,"job":"g4","spill":"@@ymir-gate 1 tests /tmp/g4.log tests\nFAIL t1\n\n@@ymir-gate-end 1 1 4\n"}
;

/// The gate job whose script made no log: no step ran.
const GATE_NO_LOG =
    \\{"exit":1,"state":"ended","ms":10,"job":"g5","spill":"test_run: no private folder for the log\n"}
;

/// The gate job that hit its time limit in its first step.
const GATE_TIMED_OUT =
    \\{"state":"timeout","ms":9000,"job":"g3","spill":"@@ymir-gate 1 command - build\nbuilding\n"}
;

fn has(args: []const u8, s: []const u8) bool {
    return std.mem.find(u8, args, s) != null;
}

fn answer(
    arena: Allocator,
    name: []const u8,
    args: []const u8,
    number: usize,
    structured: bool,
    files: ?std.json.Value,
) Allocator.Error!Result {
    const eql = std.mem.eql;
    if (eql(u8, name, "proc_stack")) {
        // No pid of the golden is a process of this test.
        const colon = std.mem.findScalar(u8, args, ':') orelse 0;
        const pid = std.mem.trimEnd(u8, args[colon + 1 ..], "}");
        return .{
            .text = try arena.print(
                "stacks: pid {s} is not a running process this agent started",
                .{pid},
            ),
            .failed = true,
        };
    }
    if (eql(u8, name, "bash") and has(args, "\"fail\"")) return .{
        .text = "bash failed",
        .failed = true,
    };
    if (eql(u8, name, "read") and has(args, "\"whole\":true")) {
        for (FILES_FAILED) |f| {
            if (has(args, f[0])) return .{ .text = f[1], .failed = true };
        }
        // The pinned host's fallback response ends in the bytes returned by the whole read.
        return .{ .text = try arena.print("{d}\n{s}", .{ FILE_DEFAULT.len, FILE_DEFAULT }) };
    }
    if (eql(u8, name, "read") and has(args, "\"raw\":true")) return raw(arena, args, files);
    if (eql(u8, name, "read") and structured and has(args, "\"a.txt\"")) return .{
        .text = "a.txt: 10 lines",
        .details_json = "{\"path\":\"a.txt\",\"first\":1,\"last\":10,\"total\":10,\"lines\":[\"l" ++
            "1\",\"l2\",\"l3\",\"l4\",\"l5\",\"l6\",\"l7\",\"l8\",\"l9\",\"l10\"]}",
    };
    if (eql(u8, name, "bash") and structured) {
        if (has(args, "merge-base")) return .{
            .text = "main\nabc1234\nabc1234abc\n0\t0\n\n__ymir_git_section__\n" ++
                "\n__ymir_git_section__\n\n__ymir_git_section__\n" ++
                "\n__ymir_git_section__\n\n__ymir_git_section__\n\n__ymir_git_end__",
        };
        if (has(args, "--abbrev-ref")) return .{
            .text = "main\nabc1234\n\n__ymir_git_section__\n\n__ymir_git_section__" ++
                "\nabc1234\tinit\n\n__ymir_git_section__\n\n__ymir_git_section__\n" ++
                "\n__ymir_git_end__",
        };
        if (has(args, "git -C 'd' rev-parse")) return .{
            .text = "git status failed in ROOT/d (exit 128): not a git repository?",
            .failed = true,
            .details_json = "{\"exit\":121}",
        };
        if (has(args, "--end-of-options 'r'")) return .{
            .text = "",
            .failed = true,
            .details_json = "{\"exit\":122}",
        };
    }
    if (eql(u8, name, "bash") and has(args, "__FOUND__")) return .{
        .text = "__FOUND__ 2\n__LINE__ 7:ready now\nlog a\nlog b",
    };
    if (eql(u8, name, "bash") and has(args, "awk 'END") and has(args, "'run.log'")) return .{
        .text = "12\nalpha\nbeta",
    };
    if (eql(u8, name, "bash") and has(args, "grep -n") and has(args, "run.log")) return .{
        .text = "4:foo one\n9:foo two",
    };
    if (eql(u8, name, "bash") and has(args, "ps -eo")) return .{
        .text = "  101     1 01:02:03  2048 /usr/bin/ymir --serve\n  202   101    00:05   512 " ++
            "sleep 30",
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"command\":\"fail now\"")) return .{
        .text = "bash failed",
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"status_only\":true")) return .{
        .text = "[job 1 · exit 0 · 0 ms · whole output: /tmp/j1.log]\n",
        .details_json = "{\"job\":\"j1\",\"state\":\"ended\",\"exit\":0,\"ms\":0,\"spill\":\"/tm" ++
            "p/j1.log\"}",
    };
    // wait_for reads the job's output file that its status names.
    if (eql(u8, name, "bash") and structured and has(
        args,
        "tail -c 65537 -- '/tmp/j1.log'",
    )) return .{
        .text = "start\nready at 3\n",
        .details_json = "{\"exit\":0}",
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"background\":true") and !has(
        args,
        "\"timeout\":3000",
    )) return .{ .text = "bash is busy", .details_json = "{\"state\":\"running\"}" };
    if (eql(u8, name, "bash") and structured and has(args, "\"job\":\"g3\"")) return .{
        .text = "job 3 timed out",
        .details_json = GATE_TIMED_OUT,
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"background\":true")) return .{
        .text = "job 1 started",
        .details_json = "{\"job\":\"g1\",\"state\":\"running\"}",
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"job\":\"g2\"")) return .{
        .text = "job 2 running",
        .details_json = GATE_RUNNING,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"job\":\"g5\"")) return .{
        .text = "job 5 ended",
        .details_json = GATE_NO_LOG,
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"job\":\"g4\"")) return .{
        .text = "job 4 ended",
        .details_json = GATE_LOG,
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"job\":\"g1\"")) return .{
        .text = "job 1 ended",
        .details_json = GATE_ENDED,
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"command\":\"./test.sh")) return ran(
        1,
        40,
        "FAIL t1\nmore detail",
    );
    if (eql(u8, name, "bash") and structured and has(args, "headless_check.sh testdata")) return .{
        .text = "FAIL testdata/headless/a.txt",
        .details_json = HEADLESS_FAILED,
        .failed = true,
    };
    if (eql(u8, name, "bash") and structured and has(args, "\"command\":\"make test\"")) return ran(
        0,
        1200,
        "err1\nerr2",
    );
    if (eql(u8, name, "bash") and structured and has(args, "\"command\":\"make")) return ran(
        0,
        40,
        "built",
    );
    if (eql(u8, name, "lsp") and has(args, "lspok")) return .{ .text = "3 references in 2 files" };
    if (eql(u8, name, "grep") and has(args, "near")) return .{ .text = "5:a\n6:b\r\n30:c\n" };
    // The grep tool gives its structured items in the details: the match rows, with the
    // definition that holds each one when expand=definition.
    if (eql(u8, name, "grep") and has(args, "ctxmulti")) return .{
        .text = "a.odin-3-x\na.odin:4:ctxmulti " ++
            "y\na.odin-5-z\na.odin-9-far\n--\nb:c.odin:9:Q\nb:c.odin-10-w\r\n[12 more lines; 40 " ++
            "of 52 shown]\n",
        .details_json = if (structured) "{\"items\":[{\"path\":\"a.odin\",\"line\":4,\"col\":1," ++
            "\"text\":\"ctxmulti " ++
            "y\"},{\"path\":\"b:c.odin\",\"line\":9,\"col\":1,\"text\":\"Q\"}],\"truncated\":tru" ++
            "e}" else "",
    };
    if (eql(u8, name, "grep") and has(args, "ctxone")) return .{
        .text = "2-pre\n3:one ctxone\n4-mid\n5:two\n6-post\n--\n20:three\nNo matches\n[more " ++
            "lines]\n",
        .details_json = if (structured) "{\"items\":[{\"path\":\"a.odin\",\"line\":3,\"col\":5," ++
            "\"text\":\"one ctxone\"},{\"path\":\"a.odin\",\"line\":5,\"col\":1,\"text\":\"two\"" ++
            "},{\"path\":\"a.odin\",\"line\":20,\"col\":1,\"text\":\"three\"}],\"truncated\":tru" ++
            "e}" else "",
    };
    if (eql(u8, name, "grep") and structured and has(args, "\"pattern\":\"\\\\b")) return refs_grep(
        arena,
        args,
    );
    if (eql(u8, name, "grep") and has(args, "hit")) return .{
        .text = "a.odin:12:x\n7: y\n:3:z\nb:c:9:w\n99999999999999999999:q",
        .details_json = if (!structured) "" else if (has(args, "\"expand\":\"definition\""))
            "{\"items\":[{\"path\":\"a.odin\",\"line\":12,\"col\":1,\"text\":\"x\",\"def\":{\"na" ++
                "me\":\"hit_fn\",\"kind\":\"function\",\"first\":10,\"last\":14}},{\"path\":\"a." ++
                "odin\",\"line\":13,\"col\":1,\"text\":\"y\",\"def\":{\"name\":\"hit_fn\",\"kind" ++
                "\":\"function\",\"first\":10,\"last\":14}},{\"path\":\"b:c\",\"line\":9,\"col\"" ++
                ":1,\"text\":\"w\"}],\"truncated\":false}"
        else
            "{\"items\":[{\"path\":\"a.odin\",\"line\":12,\"col\":1,\"text\":\"x\"}," ++
                "{\"path\":\"a.odin\",\"line\":13,\"col\":1,\"text\":\"y\"}," ++
                "{\"path\":\"b:c\",\"line\":9,\"col\":1,\"text\":\"w\"}],\"truncated\":false}",
    };
    if (eql(u8, name, "check") and has(args, "none")) return .{ .text = "no check for: a.txt" };
    if (eql(u8, name, "check") and has(args, "diag")) return .{ .text = CHECK_TEXT };
    if (eql(u8, name, "find") and has(args, "many")) return .{
        .text = "summary: 10001 files in 1 folder\nshown: 1 of 10001 files (limit=10001 shows " ++
            "all)\n\"src/\"[1]: a.txt",
        .details_json = if (structured) "{\"paths\":[\"src/a.txt\"],\"total\":10001,\"truncated" ++
            "\":true}" else "",
    };
    if (eql(u8, name, "find") and has(args, "none")) return .{
        .text = "No files",
        .details_json = if (structured) "{\"paths\":[],\"total\":0,\"truncated\":false}" else "",
    };
    if (eql(u8, name, "find")) return .{
        .text = "summary: 3 files in 1 folder\n\"src/\"[3]: a.txt,bin.dat,b.txt",
        .details_json = if (structured) "{\"paths\":[\"src/a.txt\",\"src/bin.dat\",\"src/b.txt\"" ++
            "],\"total\":3,\"truncated\":false}" else "",
    };
    if (eql(u8, name, "claim") and has(args, "busy")) return .{
        .text = "busy: a.odin held by w1\nother\r\nbusy: b.odin held by w2\n",
    };
    if (eql(u8, name, "claim") and has(args, ".txt")) return .{
        .text = "claimed",
        .details_json = "{\"outcome\":\"Granted\"}",
    };
    if (control(name, args)) |r| return r;
    if (eql(u8, name, "grep") and structured) return .{
        .text = try arena.print("grep result {d}: {s}\nline two", .{ number, args }),
        .details_json = "{\"items\":[],\"truncated\":false}",
    };
    // Reference: native_eval_test.odin:55. These receivers answer with JSON text.
    const JsonReceiver = enum { git_state, code_outline };
    if (std.meta.stringToEnum(JsonReceiver, name) != null) return .{
        .text = try arena.print("{{\"text\":\"{s} result {d}\",\"args\":{s},\"items\":[1,2]}}", .{
            name, number, args,
        }),
    };
    return .{ .text = try arena.print("{s} result {d}: {s}\nline two", .{ name, number, args }) };
}

/// A word grep of refs: the definition of the name, a call and a use, in two files.
fn refs_grep(arena: Allocator, args: []const u8) Allocator.Error!Result {
    const Args = struct { pattern: []const u8 };
    const parsed = std.json.parseFromSliceLeaky(
        Args,
        arena,
        args,
        .{ .ignore_unknown_fields = true },
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => Args{ .pattern = "\\bx\\b" },
    };
    const word = parsed.pattern[2 .. parsed.pattern.len - 2];
    if (std.mem.eql(u8, word, "foo")) return .{
        .text = "",
        .details_json = "{\"items\":[],\"truncated\":false}",
    };
    return .{
        .text = try arena.print(
            "a.odin:3:{0s} :: proc() {{  [in {0s} 3-8]\nb.odin:5:  {0s}(1)\na.odin:9:x := {0s}  " ++
                "[in other 9-12]",
            .{word},
        ),
        .details_json = try arena.print(
            "{{\"items\":[{{\"path\":\"a.odin\",\"line\":3,\"col\":1,\"kind\":\"definition\"," ++
                "\"text\":\"{0s} :: proc() {{\"}}," ++
                "{{\"path\":\"b.odin\",\"line\":5,\"col\":3,\"kind\":\"call\"," ++
                "\"text\":\"{0s}(1)\"}}," ++
                "{{\"path\":\"a.odin\",\"line\":9,\"col\":6,\"kind\":\"use\"," ++
                "\"text\":\"x := {0s}\",\"symbol\":\"other\"}}]," ++
                "\"reference_files\":2,\"candidate_files\":2,\"truncated\":false}}",
            .{word},
        ),
    };
}

/// The exact bytes a raw read (`raw=true`) gives, by path.
const FILES = [_]struct { []const u8, []const u8 }{
    .{ PROCESS_SPILL, "@@ymir-gate 1 command - build\nbuilding\n\n@@ymir-gate-end 1 0 3\n" ++
        "@@ymir-gate 2 tests - tests\n" ++ RUNNER_LOG ++ "\n\n@@ymir-gate-end 2 1 4\n" ++
        "@@ymir-gate 3 command - names\nchecking" },
    .{ "a.txt", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n" },
    .{ "l.txt", "x\r\ny\nz" },
    .{ "k.jsonl", "\"x\"\n\n" },
    .{ "j.jsonl", "{\"a\":1}\n \t\r\n[2,3]\nnot json" },
};

/// The bytes of a file that no case names.
const FILE_DEFAULT = "line two";

/// The failed raw reads: a part of the path and the failure text.
const FILES_FAILED = [_]struct { []const u8, []const u8 }{
    .{ "bin.dat", "bin.dat is a binary file" },
    .{ "gone", "gone.txt: no such file" },
    .{ "e.txt", "e.txt: read failed" },
    .{ "missing", "missing: no such file" },
};

/// The lines of one raw page of the fake: small, so a case reads more than one page.
const PAGE_LINES: u32 = 2;

/// A raw read: the exact bytes in details.content, a failure, or (bad.txt) an answer with no
/// content. The files of the case come before FILES. With offset it gives a page of PAGE_LINES
/// lines; the first page of e.txt reads and the next fails.
fn raw(arena: Allocator, args: []const u8, files: ?std.json.Value) Allocator.Error!Result {
    const Args = struct {
        path: []const u8 = "",
        offset: ?u64 = null,
        byte: ?u64 = null,
        limit: ?u32 = null,
    };
    const parsed = std.json.parseFromSliceLeaky(
        Args,
        arena,
        args,
        .{ .ignore_unknown_fields = true },
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => Args{},
    };
    const path = parsed.path;
    if (std.mem.eql(u8, path, "e.txt") and parsed.offset == 1) {
        return .{
            .text = "e1\n",
            .details_json = "{\"path\":\"e.txt\",\"content\":\"q\",\"next\":2,\"next_byte\":5}",
        };
    }
    for (FILES_FAILED) |f| {
        if (has(path, f[0])) return .{ .text = f[1], .failed = true };
    }
    if (has(path, "[exit ") or std.mem.eql(u8, path, "bad.txt")) return .{ .text = "zzz\nq" };
    // reference: src/native_eval/native_eval_test.odin:78
    if (std.mem.eql(u8, path, "a.txt") and parsed.offset == null) return .{
        .text = "1 0 10 99\n",
        .details_json = "{\"path\":\"a.txt\",\"first\":1,\"last\":0,\"total\":10,\"lines\":[]}",
    };
    var content: []const u8 = FILE_DEFAULT;
    for (FILES) |f| {
        if (std.mem.eql(u8, path, f[0])) content = f[1];
    }
    if (files) |own| {
        if (own.object.get(path)) |c| content = c.string;
    }
    if (parsed.offset) |offset| {
        // reference: src/native_eval/native_eval_test.odin:102
        if (std.mem.eql(u8, path, "l.txt")) return if (offset == 1) .{
            .text = "x\r\ny",
            .details_json = "{\"content\":\"x\\r\\ny\",\"next\":3,\"next_byte\":9}",
        } else .{ .text = "z", .details_json = "{\"content\":\"z\"}" };
        if (std.mem.eql(u8, path, "j.jsonl")) return if (offset == 1) .{
            .text = "{\"a\":1}\n \t\r\n[2,3]",
            .details_json = "{\"content\":\"{\\\"a\\\":1}\\n \\t\\r\\n[2,3]\"," ++
                "\"next\":4,\"next_byte\":20}",
        } else .{ .text = "not json", .details_json = "{\"content\":\"not json\"}" };
        return page(arena, path, content, offset, parsed.byte orelse 0, parsed.limit);
    }
    const details = std.json.Stringify.valueAlloc(
        arena,
        .{ .path = path, .content = content },
        .{},
    ) catch return error.OutOfMemory;
    return .{ .text = content, .details_json = details };
}

/// The raw page of `content` from line `first`, or from `byte` when it is not 0.
fn page(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    first: u64,
    byte: u64,
    limit: ?u32,
) Allocator.Error!Result {
    var start: usize = @min(byte, content.len);
    if (byte == 0) {
        var line: u64 = 1;
        while (line < first and start < content.len) : (line += 1) {
            start = if (std.mem.findScalarPos(u8, content, start, '\n')) |e| e + 1 else content.len;
        }
    }
    var end = start;
    const span = byte == 0 and limit != null and limit.? <= 400;
    const page_lines = if (span) @min(limit.?, 5) else PAGE_LINES;
    var kept: u64 = 0;
    for (0..page_lines) |_| {
        if (end >= content.len) break;
        end = if (std.mem.findScalarPos(u8, content, end, '\n')) |e| e + 1 else content.len;
        kept += 1;
    }
    const more = end < content.len;
    const Page = struct {
        path: []const u8,
        content: []const u8,
        last: u64,
        total: ?u64,
        next: ?u64,
        next_byte: ?usize,
    };
    const fields: Page = .{
        .path = path,
        .content = content[start..end],
        .last = first + kept - 1,
        .total = if (span) std.mem.count(u8, content, "\n") else null,
        .next = if (more) first + kept else null,
        .next_byte = if (more) end else null,
    };
    const details = std.json.Stringify.valueAlloc(
        arena,
        fields,
        .{ .emit_null_optional_fields = false },
    ) catch return error.OutOfMemory;
    return .{ .text = fields.content, .details_json = details };
}

/// The worker, plan and db tools as their owners answer: text, and the outcome as details.
fn control(name: []const u8, args: []const u8) ?Result {
    const eql = std.mem.eql;
    if (eql(u8, name, "msg") and has(args, "\"action\":\"read\"") and has(
        args,
        "\"timeout\":7",
    )) return .{ .text = "No mail after 7 s.", .details_json = "{\"outcome\":\"Timeout\"}" };
    if (eql(u8, name, "msg") and has(args, "\"action\":\"read\"")) return .{
        .text = "mail #4 from w1: done",
        .details_json = "{\"outcome\":\"Found\",\"mail_id\":4}",
    };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"wait\"") and has(
        args,
        "\"w2\"",
    )) return .{
        .text = "w2 · running",
        .details_json = "{\"state\":\"running\",\"phase\":\"running\",\"reason\":\"working\",\"n" ++
            "ext\":\"\",\"since\":5}",
    };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"wait\"")) return .{
        .text = "w1 · ended\n\nthe report\nline 2",
        .details_json = "{\"run\":\"yw_r1\",\"state\":\"ended\",\"phase\":\"done\",\"reason\":\"" ++
            "pass\",\"next\":\"review\",\"since\":9,\"verdict\":\"approve\",\"verdict_by\":\"rv\"}",
    };
    if (eql(u8, name, "worker_look") and has(args, "\"action\":\"result\"")) return .{
        .text = "{\"result\":{\"status\":\"pass\",\"summary\":\"s\"}}",
    };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"list\"") and has(
        args,
        "\"parent\"",
    )) return .{ .text = "no run", .details_json = "{\"runs\":[]}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"list\"")) return .{
        .text = "1 run",
        .details_json = "{\"runs\":[{\"id\":\"w1\",\"name\":\"a\",\"state\":\"running\",\"plan\"" ++
            ":1,\"step\":2}]}",
    };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"start\"")) return .{
        .text = "started yw_new",
        .details_json = "{\"run\":\"yw_new\"}",
    };
    if (eql(u8, name, "plan") and has(args, "\"action\":\"create\"")) return .{
        .text = "plan P7",
        .details_json = "{\"plan\":7}",
    };
    if (eql(u8, name, "plan") and has(args, "\"action\":\"decide\"")) return .{
        .text = "decision D3",
        .details_json = "{\"decision\":3}",
    };
    if (eql(u8, name, "plan") and has(args, "\"state\":\"done\"")) return .{
        .text = "step done",
        .details_json = "{\"ended\":true,\"next_step\":2,\"next_owner\":\"\",\"plan\":7}",
    };
    return null;
}

/// The tools of a case: its catalog JSON, else the default names.
fn tools_of(arena: Allocator, catalog_json: []const u8) ![]const Tool {
    if (catalog_json.len == 0) {
        const out = try arena.alloc(Tool, TOOL_NAMES.len);
        for (TOOL_NAMES, out) |name, *tool| tool.* = .{
            .name = name,
            .description = "",
            .schema_json = "{}",
            .effect = effect_of(name),
            .plan_lists = std.mem.eql(u8, name, "plan"),
        };
        return out;
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, catalog_json, .{});
    const items = parsed.array.items;
    const out = try arena.alloc(Tool, items.len);
    for (items, out) |item, *tool| {
        const o = item.object;
        const name = o.get("name").?.string;
        const nested = if (o.get("nested")) |n| n.bool else true;
        const reason = if (o.get("reason")) |r| r.string else "";
        tool.* = .{
            .name = name,
            .description = if (o.get("description")) |d| d.string else "",
            .schema_json = try std.json.Stringify.valueAlloc(
                arena,
                o.get("schema") orelse .null,
                .{},
            ),
            .effect = effect_of(name),
            // The shipped plan tool sends empty planner lists as [] (workers/tools.zig).
            .plan_lists = std.mem.eql(u8, name, "plan"),
            .nested_refusal = if (nested) null else reason,
            .strict = if (o.get("strict")) |s| s.bool else false,
        };
    }
    return out;
}

/// The tools and the host tool test_run.
fn with_test_run(arena: Allocator, tools: []const Tool) Allocator.Error![]const Tool {
    const out = try arena.alloc(Tool, tools.len + 1);
    @memcpy(out[0..tools.len], tools);
    out[tools.len] = .{
        .name = "test_run",
        .description = "",
        .schema_json = "{}",
        .effect = effect_of("test_run"),
    };
    return out;
}

/// A case passes only with the recorded text and calls; there is no other outcome.
fn case_passes(row: Row, text: []const u8, calls: []const u8) bool {
    return std.mem.eql(u8, row.text, text) and std.mem.eql(u8, row.calls, calls);
}

/// The bytes of a diff line: an escaped window fits a metric line.
const DIFF_BYTES_MAX = 900;

/// The part of a text around byte `at`: 80 bytes before, 300 from it.
fn window(text: []const u8, at: usize) []const u8 {
    const from = @min(at -| 80, text.len);
    return text[from..@min(text.len, at + 300)];
}

/// The text as a Zig string literal body, cut at the buffer's end.
fn escaped(buffer: *[DIFF_BYTES_MAX]u8, text: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // A full buffer cuts the line: the start of the window is the part a reader needs.
    writer.print("{f}", .{std.zig.fmtString(text)}) catch {};
    return writer.buffered();
}

// reference: src/native_eval/native_eval_test.odin:192
// Rows 9–10: src/native_eval/native_eval_test.odin:836.
// Rows 23, 28, 36: src/native_eval/native_eval_test.odin:342.
// Row 27: src/native_eval/native_eval_test.odin:314.
// Row 37: src/native_eval/native_eval_test.odin:795.
// Row 42: src/native_eval/native_eval_test.odin:880.
// Row 49: src/native_eval/native_eval_test.odin:362.
// Row 52: src/native_eval/native_eval_test.odin:909.
// Row 54: src/native_eval/native_eval_test.odin:382.
test "codemode vm_golden: the recorded scripts give the recorded text and calls" {
    var want_buffer: [DIFF_BYTES_MAX]u8 = undefined;
    var got_buffer: [DIFF_BYTES_MAX]u8 = undefined;
    var passed: u32 = 0;
    var failed: u32 = 0;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        number += 1;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const row = try std.json.parseFromSliceLeaky(
            Row,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        );
        // These signature cases have no catalog entries to describe.
        const tools: []const Tool = switch (number) {
            18 => &.{}, // reference: src/native_eval/native_eval_test.odin:313
            56 => &.{}, // reference: src/native_eval/native_eval_test.odin:893
            else => try tools_of(arena, row.catalog),
        };
        var fake: Fake = .{ .arena = arena, .tools = tools, .files = row.files };
        fake.process = number >= 57 and number <= 59;
        // The host of process_test.odin also has the tool test_run.
        if (fake.process) fake.tools = try with_test_run(arena, fake.tools);
        // With a ready coordinator the wait alias calls the catalog mail tool.
        // reference: src/native_eval/native_eval_test.odin:377
        var desk: Desk = .{ .fake = &fake, .native_wait = number == 34 or number == 52 };
        var stop: std.atomic.Value(bool) = .init(false);
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            row.code,
            golden_options(&stop, &desk),
        );
        // The library root hint of signature() postdates the goldens; the reference's golden
        // test removes it in the same way (native_eval_test.odin, P898).
        const text = try std.mem.replaceOwned(u8, arena, result.text, root_signature.HINT, "");
        if (number == 43) {
            // The wrapper checks also pin the result type. The public git helpers call the
            // host tool git_state.
            for ([_][]const u8{
                "o2 true string read result",
                "g2 true string git_state result 10",
                "g4 true string git_state result 11",
                "d1 true table git_state result 13 | {\"args\":{\"paths\":[\"a\",\"b\"]," ++
                    "\"rev\":\"r\"},\"items\":[1,2],\"text\":\"git_state result 13\"}",
                "l5 true table table | [1,2]",
                "c7 false string busy: a.odin held by w1\nbusy: b.odin held by w2",
            }) |want| try testing.expect(has(text, want));
        }
        const same_text = std.mem.eql(u8, row.text, text);
        if (case_passes(row, text, fake.calls.items)) {
            passed += 1;
        } else {
            failed += 1;
            const want = if (!same_text) row.text else row.calls;
            const got = if (!same_text) text else fake.calls.items;
            const at = std.mem.findDiff(u8, want, got) orelse 0;
            try metric.line(
                "vm_golden {d}: {s} differ at byte {d}",
                .{ number, if (!same_text) "text" else "calls", at },
            );
            try metric.line("  want: {s}", .{escaped(&want_buffer, window(want, at))});
            try metric.line("  got:  {s}", .{escaped(&got_buffer, window(got, at))});
        }
    }
    try metric.line("vm_golden: {d} passed, {d} failed, of {d}", .{ passed, failed, number });
    try testing.expectEqual(@as(u32, 60), number);
    try testing.expectEqual(@as(u32, 0), failed);
    try testing.expectEqual(number, passed);
}

// reference: src/native_eval/native_eval_test.odin:308
test "codemode vm_golden: an uncaught replace_all read error names the script line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .arena = arena, .tools = try tools_of(arena, "") };
    var desk: Desk = .{ .fake = &fake };
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try codemode.run(testing.allocator, arena, fake.catalog(),
        \\text(false)
        \\text(replace_all{find='x', with='y', paths={'gone.txt'}, dry=true})
    , golden_options(&stop, &desk));
    try testing.expect(result.failed);
    try testing.expect(has(
        result.text,
        "[string \"codemode\"]:2: replace_all: gone.txt: no such file",
    ));
    try testing.expectEqualStrings(
        "read {\"byte\":0,\"path\":\"gone.txt\",\"whole\":true}\n",
        fake.calls.items,
    );
}

test "codemode vm_golden: a missing helper fails the comparison" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .arena = arena, .tools = try tools_of(arena, "") };
    var desk: Desk = .{ .fake = &fake };
    var stop: std.atomic.Value(bool) = .init(false);
    // A row that needs a helper the run does not have: its nil-global error is a failure.
    const row: Row = .{ .code = "text(no_such_helper{})", .text = "ok", .calls = "" };
    const options: codemode.Options = .{
        .stop = &stop,
        .coordination = desk.coordination(),
        .checks = CHECKS,
        .log_dir = LOG_DIR,
        .outcome = RECORDED_OUTCOME,
    };
    const missing = try codemode.run(testing.allocator, arena, fake.catalog(), row.code, options);
    try testing.expect(has(missing.text, "no_such_helper"));
    try testing.expect(!case_passes(row, missing.text, fake.calls.items));
}

test "codemode vm_golden: gate names a job that did not start and the state of a job that did not end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .arena = arena, .tools = try gate_tools(arena) };
    var desk: Desk = .{ .fake = &fake };
    var stop: std.atomic.Value(bool) = .init(false);
    const code = "text(select(2, pcall(gate, {seconds = 7}))) text(gate{job = 'g3'}.text)";
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        code,
        golden_options(&stop, &desk),
    );
    try testing.expect(
        std.mem.startsWith(
            u8,
            result.text,
            "gate: the background job did not start: bash is busy\n",
        ),
    );
    try testing.expect(
        std.mem.find(
            u8,
            result.text,
            "\ngate: FAIL at build (1 of 3 steps ran)\nthe job g3: timeout\nbuild FAIL",
        ) != null,
    );
}

test "codemode vm_golden: tests{} and gate{} give the guide's record their own calls in place of their bash calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    // tests{} makes the reference calls: test_run command, bash, test_run parse.
    var process: Fake = .{ .arena = arena, .tools = try tools_of(arena, ""), .process = true };
    process.tools = try with_test_run(arena, process.tools);
    var process_desk: Desk = .{ .fake = &process };
    const tests_result = try codemode.run(
        testing.allocator,
        arena,
        process.catalog(),
        "pcall(tests, {packages={'src'}, names={'t1'}})",
        golden_options(&stop, &process_desk),
    );
    const records = tests_result.nested;
    try testing.expectEqual(@as(usize, 3), records.len);
    try testing.expectEqualStrings("test_run", records[0].name);
    try testing.expect(std.mem.find(u8, records[0].args_json, "\"action\":\"command\"") != null);
    try testing.expectEqualStrings("bash", records[1].name);
    try testing.expectEqualStrings("test_run", records[2].name);
    try testing.expect(std.mem.find(u8, records[2].args_json, "\"action\":\"parse\"") != null);

    var fake: Fake = .{ .arena = arena, .tools = try gate_tools(arena) };
    var desk: Desk = .{ .fake = &fake };
    // gate's own calls (test_run runners, the bash polls) fold into one record per gate call.
    const code = "gate{job = 'g2'} gate{job = 'g1'}";
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        code,
        golden_options(&stop, &desk),
    );
    const nested = result.nested;
    try testing.expectEqual(@as(usize, 2), nested.len);
    // A gate job that still runs is marked running and is no failure.
    try testing.expectEqualStrings("gate", nested[0].name);
    try testing.expectEqualStrings("{\"running\":true}", nested[0].args_json);
    try testing.expect(!nested[0].failed);
    // A gate job that ended keeps its text and its outcome.
    try testing.expectEqualStrings("{}", nested[1].args_json);
    try testing.expect(std.mem.startsWith(u8, nested[1].text, "gate: FAIL at tests"));
    try testing.expect(nested[1].failed);
}

/// The golden's tools and test_run, which answers gate as process_test_run does.
fn gate_tools(arena: Allocator) ![]const Tool {
    return with_test_run(arena, try tools_of(arena, ""));
}

fn run_desk(arena: Allocator, code: []const u8) ![]const u8 {
    var fake: Fake = .{ .arena = arena, .tools = try tools_of(arena, "") };
    var desk: Desk = .{ .fake = &fake };
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        code,
        golden_options(&stop, &desk),
    );
    return result.text;
}

test "codemode vm_golden: mail a wait took joins the result when the output does not show it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Taken and dropped: the result shows it under its head.
    try testing.expectEqualStrings(
        "(no output)\n\n[mail this script took and did not show]\n\nmail #9 from w2: the answer",
        try run_desk(arena, "wait{mail = true, call = 9}"),
    );
    // Shown by the script: no note.
    try testing.expectEqualStrings(
        "mail #9 from w2: the answer",
        try run_desk(arena, "text(wait{mail = true, call = 9})"),
    );
    // A wait that took no mail: no note.
    try testing.expectEqualStrings(
        "(no output)",
        try run_desk(arena, "pcall(wait, {seconds = 7})"),
    );
}

test "codemode vm_golden: a filed report gives its line in place of no output, else after the output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "report filed: pass · s",
        try run_desk(arena, "done{status = 'pass', summary = 's'}"),
    );
    try testing.expectEqualStrings(
        "x\nreport filed: pass · s",
        try run_desk(arena, "text('x') done{status = 'pass', summary = 's'}"),
    );
    // The output holds the line already: no second line.
    try testing.expectEqualStrings(
        "pass · s",
        try run_desk(arena, "text(done{status = 'pass', summary = 's'}.line)"),
    );
}

test "codemode vm_golden: a gate marker does not grant a read of the named path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"/tmp/g4.log\":\"FAIL t9\\nwhole detail\\n\"}",
        .{},
    );
    var fake: Fake = .{ .arena = arena, .tools = try gate_tools(arena), .files = files };
    var desk: Desk = .{ .fake = &fake };
    var stop: std.atomic.Value(bool) = .init(false);
    const code = "local s = gate{job = 'g4'}.steps[1] text(s.spill) text(s.exit) text(s.tail)";
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        code,
        golden_options(&stop, &desk),
    );
    // The row is the report of test_run parse: test_run reads the log, and it refuses a log that
    // is not one of its own (test_run_tool.zig: "test_run: log is not a test_run log").
    try testing.expectEqualStrings("/tmp/t.log\n1\nFAIL t1\nmore detail", result.text);
    try testing.expect(!has(result.text, "t9"));
    try testing.expect(has(
        fake.calls.items,
        "test_run {\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"/tmp/g4.log\"}\n",
    ));
    // No read call names the marker's path.
    var lines = std.mem.splitScalar(u8, fake.calls.items, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "read ")) try testing.expect(!has(line, "/tmp/g4.log"));
    }
    // The log stays in the spill folder: gate removes nothing.
    try testing.expect(std.mem.find(u8, fake.calls.items, "rm ") == null);
}

test "codemode vm_golden: the gate script runs each runner step with its test_run log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .tools = try gate_tools(arena) };
    var desk: Desk = .{ .fake = &fake };
    _ = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "text(gate{wait = 0}.text)",
        golden_options(&stop, &desk),
    );
    try testing.expect(has(fake.calls.items, "\"command\":\"echo '@@ymir-gate 1 command - build'"));
    try testing.expect(has(fake.calls.items, "echo '@@ymir-gate 2 tests /tmp/t.log tests'"));
    try testing.expect(!has(fake.calls.items, "mktemp"));
    // A runner whose exit file is missing ends its step with 127.
    try testing.expect(has(
        fake.calls.items,
        "./test.sh pkg\\nrc=$(cat '/tmp/t.log.rc' 2>/dev/null || echo 127)",
    ));
}

test "codemode vm_golden: with no private folder for the log the whole gate fails and no step runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    // test_run command refuses: gate fails before its job starts.
    var bare: Fake = .{
        .arena = arena,
        .tools = try gate_tools(arena),
        .command_refusal = "test_run: no private folder for the log",
    };
    var bare_desk: Desk = .{ .fake = &bare };
    const bare_result = try codemode.run(
        testing.allocator,
        arena,
        bare.catalog(),
        "text(select(2, pcall(gate)))",
        golden_options(&stop, &bare_desk),
    );
    try testing.expect(has(bare_result.text, "test_run: no private folder for the log"));
    try testing.expect(!has(bare.calls.items, "bash "));
    // gate{job=} reads the job before any test_run command: no command call, no log folder,
    // and only the job's spill is read.
    var fake: Fake = .{
        .arena = arena,
        .tools = try gate_tools(arena),
        .command_refusal = "test_run: no private folder for the log",
    };
    var desk: Desk = .{ .fake = &fake };
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "text(select(2, pcall(gate, {job = 'g5'})))",
        golden_options(&stop, &desk),
    );
    try testing.expectEqualStrings(
        "test_run {\"action\":\"runners\"}\nbash {\"job\":\"g5\",\"wait\":120}\n",
        fake.calls.items,
    );
    try testing.expect(has(result.text, "gate: FAIL at nil (0 of 3 steps ran)"));
}
