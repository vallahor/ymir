//! Integration tests for SessionCatalog (extracted from session_catalog.zig).
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("../providers/types.zig");
const tools_module = @import("../agent/tools.zig");
const native_agent = @import("../agent/agent.zig");
const Harness = @import("../harness/harness.zig");
const harness_catalog = @import("../harness/catalog.zig");
const catalog_module = @import("../codemode/catalog.zig");
const codemode_module = @import("../codemode/codemode.zig");
const description = @import("../codemode/description.zig");
const model_tools = @import("model_tools.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const tooling = @import("../codemode/tooling.zig");
const Store = @import("../syntax/installer.zig");
const scout_tool = @import("../scout/tool.zig");
const RecallStore = @import("../scout/store.zig");
const lsp_client = @import("../lsp/client.zig");
const languages = @import("../settings/languages.zig");
const mcp = @import("../mcp/root.zig");
const guard_module = @import("../sandbox/guard.zig");
const Coordination = @import("coordination.zig");
const checks_config = @import("../codemode/checks_config.zig");
const Check = @import("../checks/Check.zig");
const PolicyGate = @import("../policy/gate.zig");
const ask_card = @import("ask_card.zig");
const harness_tools = @import("../harness/agent_tools.zig");
const prompt = @import("../agent/prompt.zig");
const SkillSession = @import("skill_session.zig");
const Tools = tools_module.Tools;
const Result = catalog_module.Result;
const SessionCatalog = @import("session_catalog.zig").SessionCatalog;
const FakeClock = @import("../clock.zig").FakeClock;
const Policy = @import("../policy/layers.zig").Policy;
const testing = std.testing;
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
const test_mkfifo = mkfifo;

pub const ReferenceProject = struct {
    memory: std.heap.ArenaAllocator,
    fixture: testing.TmpDir,
    clock: FakeClock = .{ .wall = 5 },
    harness: Harness,
    gate: PolicyGate,
    set: mcp.tools.Set,
    session: SessionCatalog,
    stop: std.atomic.Value(bool) = .init(false),

    const Mode = @import("../policy/layers.zig").Mode;

    pub fn init(project: *ReferenceProject, mode: Mode) !void {
        return project.init_at(mode, "");
    }

    pub fn init_at(project: *ReferenceProject, mode: Mode, subdir: []const u8) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        project.memory = .init(gpa);
        errdefer project.memory.deinit();
        project.fixture = testing.tmpDir(.{});
        errdefer project.fixture.cleanup();
        const arena = project.memory.allocator();
        // Keep missing-file guesses inside this synthetic tree, not the build checkout.
        try project.fixture.dir.createDirPath(io, ".git");
        try project.fixture.dir.createDirPath(io, "home");
        const folder = try std.fs.path.join(arena, &.{ "repo", subdir });
        try project.fixture.dir.createDirPath(io, folder);
        const root = try project.fixture.dir.realPathFileAlloc(io, folder, arena);
        const home = try project.fixture.dir.realPathFileAlloc(io, "home", arena);
        const spill = try std.fs.path.join(arena, &.{ home, "spill" });
        const guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
        var policy = try Policy.load(gpa, &.{}, .{
            .workspace = root,
            .project = root,
            .home = home,
        });
        policy.mode = mode;
        project.clock = .{ .wall = 5 };
        project.gate = .init(gpa, io, policy, .main, project.clock.clock());
        errdefer project.gate.deinit();
        try project.harness.init(.{
            .gpa = gpa,
            .io = io,
            .clock = project.clock.clock(),
            .guard = guard,
            .profiles = &.{null},
            .root = root,
            .home = home,
            .env = try arena.dupe([]const u8, &.{
                "PATH=/opt/homebrew/bin:/usr/bin:/bin",
                try arena.print("HOME={s}", .{home}),
                "GIT_CONFIG_NOSYSTEM=1",
            }),
            .spill_dir = spill,
            .bash = "/bin/bash",
        });
        errdefer project.harness.deinit();
        project.set = try .build(arena, harness_tools.of(&project.harness), &.{});
        project.stop = .init(false);
    }

    const Setup = struct {
        outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
        path: []const u8 = "/opt/homebrew/bin:/usr/bin:/bin",
        session: []const u8 = "s_reference",
    };

    pub fn start(project: *ReferenceProject) !void {
        return project.start_with(.{}, null, null);
    }

    fn start_with_session(project: *ReferenceProject, session: []const u8) !void {
        return project.start_with(.{ .session = session }, null, null);
    }

    pub fn start_with_outcome(project: *ReferenceProject, outcome: outcome_pieces.Pieces) !void {
        return project.start_with(.{ .outcome = outcome }, null, null);
    }

    pub fn start_with(
        project: *ReferenceProject,
        setup: Setup,
        skills: ?*SkillSession,
        coordination: ?*Coordination,
    ) !void {
        const arena = project.memory.allocator();
        const root = project.harness.context.root;
        const home = try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena);
        var config: checks_config.Config = .{};
        const checks_path = try std.fs.path.join(arena, &.{ root, ".ymir/checks.json" });
        if (Io.Dir.cwd().access(testing.io, checks_path, .{})) |_| {
            config = .{ .io = testing.io, .files = try arena.dupe([]const u8, &.{checks_path}) };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try project.session.start(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .clock = project.clock.clock(),
            .harness = &project.harness,
            .mcp_set = &project.set,
            .gate = project.gate.agent_gate(),
            .root = root,
            .grammar_root = try std.fs.path.join(arena, &.{ home, "grammars" }),
            .env = try arena.dupe([]const u8, &.{
                try arena.print("PATH={s}", .{setup.path}),
                try arena.print("HOME={s}", .{home}),
                try arena.print("GIT_CEILING_DIRECTORIES={s}", .{std.fs.path.dirname(root).?}),
            }),
            .path_env = setup.path,
            .guard = .{ .kind = .passthrough, .available = false },
            .session = setup.session,
            .coordination = coordination,
            .policy = &project.gate,
            .checks = config,
            .outcome = setup.outcome,
            .skills = skills,
        });
    }

    pub fn deinit(project: *ReferenceProject) void {
        project.harness.deinit();
        project.gate.deinit();
        project.fixture.cleanup();
        project.memory.deinit();
    }

    pub fn write(project: *ReferenceProject, path: []const u8, data: []const u8) !void {
        const arena = project.memory.allocator();
        const target = try std.fs.path.join(arena, &.{ "repo", path });
        if (std.fs.path.dirname(target)) |parent| {
            try project.fixture.dir.createDirPath(testing.io, parent);
        }
        try project.fixture.dir.writeFile(testing.io, .{ .sub_path = target, .data = data });
    }

    pub fn read(project: *ReferenceProject, path: []const u8) ![]const u8 {
        const arena = project.memory.allocator();
        const target = try std.fs.path.join(arena, &.{ "repo", path });
        const BYTES_MAX = 2 * 1024 * 1024;
        return project.fixture.dir.readFileAlloc(testing.io, target, arena, .limited(BYTES_MAX));
    }

    pub fn run(
        project: *ReferenceProject,
        id: []const u8,
        code: []const u8,
        explicit_language: bool,
    ) !tools_module.Result {
        const arena = project.memory.allocator();
        const args = if (explicit_language)
            try std.json.Stringify.valueAlloc(arena, .{ .language = "lua", .code = code }, .{})
        else
            try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{});
        return project.session.tools().run(arena, .{
            .id = id,
            .name = "codemode",
            .args_json = args,
        }, &project.stop);
    }
};

fn expect_receiver_text(result: tools_module.Result, failed: bool, expected: []const u8) !void {
    errdefer std.debug.print("Wanted: {s}\nResult: {s}\n", .{ expected, result.text });
    try testing.expectEqual(failed, result.is_error);
    try testing.expect(std.mem.find(u8, result.text, expected) != null);
}

// reference: src/agent_core/git_state_test.odin:81-98
test "reference receivers: stacks on an owned shell child" {
    // skip: requires macOS or Linux.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, io, project.clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{
            .id = "yw_stacks",
            .session = "s_reference",
            .cwd = project.harness.context.root,
            .role = .worker,
        },
    });
    defer coordination.deinit();
    coordination.shells = project.harness.shells();
    try project.start_with(.{}, null, &coordination);
    defer project.session.deinit();
    // The harness owns the foreground command's process group through teardown.
    const result = try project.run(
        "cm-stacks",
        "local out = tools.bash{command=\"sleep 30 >/dev/null 2>&1 & echo $!\"}; " ++
            "local pid = tonumber(out:match('%d+')); text(stacks{pid=pid}); " ++
            "local ok, e = pcall(stacks, {pid=1}); text(e)",
        true,
    );
    if (builtin.os.tag == .macos) {
        try expect_receiver_text(result, false, "stack of sleep (pid ");
        try expect_receiver_text(result, false, "nanosleep");
    }
    try expect_receiver_text(result, false, "pid 1 is not a running process this agent started");
    const parent = std.c.getppid();
    const code = try arena.print("text(tools.proc_stack{{pid={d}}})", .{parent});
    const refusal = try arena.print(
        "pid {d} is not a running process this agent started",
        .{parent},
    );
    try expect_receiver_text(try project.run("cm-stacks", code, true), true, refusal);
}

/// A real repository at the project root: one commit of `path` with `committed`, then
/// `path` written again with `changed` (reference: test_kit.git_repo, then test_kit.write).
fn reference_git_repo(
    project: *ReferenceProject,
    path: []const u8,
    committed: []const u8,
    changed: []const u8,
) !void {
    const arena = project.memory.allocator();
    try project.write(path, committed);
    const command = "git init -q -b main && git add -A && git -c user.name=t " ++
        "-c user.email=t@example.com -c commit.gpgsign=false commit -q -m init";
    const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
    const result = project.harness.run(arena, .bash, args, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{result.text});
    try testing.expect(!result.failed);
    try project.write(path, changed);
}

// reference: src/agent_core/git_state_test.odin:13
test "reference receivers: git and git_data on a real repository" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    try reference_git_repo(
        &project,
        "src/a.odin",
        "package a\n\nparse_args :: proc() {}\n",
        "package a\n\nparse_args :: proc() { x := 1 }\n",
    );
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, io, project.clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{
            .id = "yw_git",
            .session = "s_reference",
            .cwd = project.harness.context.root,
            .role = .worker,
        },
    });
    defer coordination.deinit();
    // As the runner (process.zig): git_state takes the runner environment.
    var git_env: std.process.Environ.Map = .init(arena);
    defer git_env.deinit();
    try git_env.put("HOME", try project.fixture.dir.realPathFileAlloc(io, "home", arena));
    try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
    try project.start_with(.{}, null, &coordination);
    defer project.session.deinit();
    project.session.codemode.env = git_env;
    try project.session.describe(.{ .form = .main });
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    var example: []const u8 = "";
    var lines = std.mem.splitScalar(u8, desc, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Repo state: ")) example = line["Repo state: ".len..];
    }
    try testing.expect(example.len != 0);
    const cases = [_][2][]const u8{
        .{ example, "main @ " },
        .{ example, "diff (uncommitted): 1 file, +1 -1: src/a.odin +1 -1" },
        .{ "text(git_data{}.status.items[1].code)", "M" },
        .{ "text(git{names={\"parse_args\"}})", "+parse_args :: proc() { x := 1 }" },
        .{
            "text(git{blame={path=\"src/a.odin\", symbol=\"parse_args\"}})",
            "blame src/a.odin:3-3 [proc parse_args]: 1 commit\nL3-3 uncommitted",
        },
        .{
            "local b=git_data{blame={path=\"src/a.odin\", from=1}}.blame; " ++
                "text(fmt(\"%d-%d %d\", b.items[1].line, b.items[1].last, " ++
                "#b.items[1].commit))",
            "1-1 7",
        },
        .{
            "text(git{show=\"HEAD:src/a.odin\", from=3})",
            "HEAD:src/a.odin lines 3-3 of 3\n     3\tparse_args :: proc() {}",
        },
        .{
            "text(git{dir=\"src\", range=\"HEAD..HEAD\"})",
            "range HEAD..HEAD: HEAD has 0 commits not in HEAD",
        },
        .{ "text(git{symbols=true})", "src/a.odin (odin)\n  ~ function parse_args 3-3" },
        .{ "text(git_data{symbols=true}.symbols.files[1].items[1].change)", "modified" },
        .{
            "text(git{show=\"HEAD:src/a.odin\", symbols=true})",
            "HEAD:src/a.odin: 1 definitions (odin)\n3-3  parse_args proc",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("Code: {s}\n", .{case[0]});
        try expect_receiver_text(try project.run("cm-git", case[0], true), false, case[1]);
    }
    for ([_][]const u8{ "git", "git_data" }) |helper| {
        for ([_][]const u8{ "stat", "diff", "patch", "staged" }) |field| {
            const codes = [_][]const u8{
                try arena.print("{s}{{{s}=true}}", .{ helper, field }),
                try arena.print("local args={{}}; args[\"{s}\"]=true; {s}(args)", .{
                    field, helper,
                }),
            };
            for (codes) |code| {
                errdefer std.debug.print("Code: {s}\n", .{code});
                const result = try project.run("cm-git", code, true);
                try expect_receiver_text(
                    result,
                    true,
                    try arena.print("unknown field {s}", .{field}),
                );
                try expect_receiver_text(result, true, "git{} includes a diff stat");
                try expect_receiver_text(result, true, "git diff --cached");
            }
        }
    }
    try expect_receiver_text(
        try project.run("cm-git", "git{branch=\"x\"}", true),
        true,
        "unknown field branch",
    );
    try expect_receiver_text(
        try project.run("cm-git", "git{blame={path=\"src/a.odin\"}, log=3}", true),
        true,
        "blame takes no other field (got log)",
    );
    try expect_receiver_text(
        try project.run("cm-git", "git{show=\"HEAD:src/a.odin\", log=3}", true),
        true,
        "show takes only from=, symbols= and dir= (got log)",
    );
    // audit: a code change is fine (empty text); with a claim elsewhere the file is outside
    // it; rev= is refused.
    try expect_receiver_text(
        try project.run("cm-git", "text(\"[\" .. git{audit=true} .. \"]\")", true),
        false,
        "[]",
    );
    // The reference appends to the agent's claims; here the caller's live run claims.
    try @import("../workers/db.zig").run_put(
        coordination.db,
        testing.allocator,
        &.{ .id = "yw_git", .parent = "sup:s_reference", .state = .running },
        "s_reference",
        null,
    );
    const claimed = try project.run("cm-git", "claim{paths={\"docs\"}}", true);
    errdefer std.debug.print("Claim: {s}\n", .{claimed.text});
    try testing.expect(!claimed.is_error);
    const audit = try project.run(
        "cm-git",
        "text(git{audit=true}); text(git_data{audit=true}.audit.items[1].kind)",
        true,
    );
    try expect_receiver_text(audit, false, "src/a.odin:3 outside-claim\n");
    try expect_receiver_text(audit, false, "outside-claim");
    try expect_receiver_text(
        try project.run("cm-git", "git{audit=true, rev=\"HEAD\"}", true),
        true,
        "audit takes base=",
    );
}

// reference: src/agent_core/nav_hint_test.odin:14
test "reference: navigation hints arrive after script output" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n");
    try project.write("b.py", "class Box:\n    def get(self):\n        return 1\n");
    try project.write("notes.txt", "a\nb\nc\n");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const range = "{\"path\":\"src/a.odin\",\"offset\":4,\"limit\":1}";
    const python = "{\"path\":\"b.py\",\"offset\":3,\"limit\":1}";
    const cases = [_][2][]const u8{
        .{ range, "[in helper 3-5]" },
        .{ "{\"path\":\"src/a.odin\",\"offset\":1,\"limit\":1}", "" },
        .{ range, "[in helper 3-5]" },
        .{ range, "[in helper 3-5]" },
        .{ python, "[in Box.get 2-3]" },
        .{ "{\"path\":\"src/a.odin\"}", "" },
        .{ "{\"path\":\"src/a.odin\",\"symbol\":\"helper\"}", "" },
        .{ "{\"path\":\"notes.txt\",\"offset\":2,\"limit\":1}", "" },
    };
    for (cases) |case| {
        const result = project.harness.run(arena, .read, case[0], false, &project.stop, .direct);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(case[1], result.nav);
    }
    var stopped: std.atomic.Value(bool) = .init(true);
    const refused = project.harness.run(arena, .read, range, false, &stopped, .direct);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("", refused.nav);
    const sed = project.harness.run(
        arena,
        .bash,
        "{\"command\":\"sed -n 3,5p src/a.odin\"}",
        true,
        &project.stop,
        .direct,
    );
    try testing.expect(!sed.failed);
    const sed_hint = "hint: read{path=\"src/a.odin\", offset=3, limit=3}";
    try testing.expect(std.mem.startsWith(u8, sed.nav, sed_hint));
    const cat = project.harness.run(
        arena,
        .bash,
        "{\"command\":\"cat notes.txt\"}",
        true,
        &project.stop,
        .direct,
    );
    try testing.expect(!cat.failed);
    try testing.expectEqualStrings("", cat.nav);
    const nested = try project.run("nav",
        \\local s=tools.read{path="b.py", offset=2, limit=2};
        \\assert(not s:find("[in Box", 1, true), s); text(s)
        \\local b=tools.bash{command="cat src/a.odin"};
        \\assert(not b:find("hint: ", 1, true), b); text(b)
        \\text(#tools.read({path="src/a.odin", offset=4, limit=1}, {structured=true}).lines)
    , false);
    errdefer std.debug.print("navigation run: {s}\n", .{nested.text});
    try testing.expect(!nested.is_error);
    try testing.expectEqual(1, std.mem.count(u8, nested.text, "[in Box.get 2-3]"));
    try testing.expectEqual(1, std.mem.count(u8, nested.text, "hint: read{path=\"src/a.odin\"}"));
    const count = std.mem.find(u8, nested.text, "\n1\n") orelse return error.MissingLineCount;
    const hint = std.mem.find(u8, nested.text, "[in Box.get 2-3") orelse return error.MissingHint;
    try testing.expect(count < hint);
    const direct = project.session.tools().run(arena, .{
        .id = "e",
        .name = "read",
        .args_json = python,
    }, &project.stop);
    try testing.expect(!direct.is_error);
    try testing.expect(std.mem.endsWith(u8, direct.text, "[in Box.get 2-3]"));
}

// reference: src/agent_core/outcome_test.odin:131
test "reference: outcome pass follows actual workspace changes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pass = outcome_pieces.Pieces.initOne(.pass);
    const check = "local ok, rep = check{paths={\"a.txt\"}}; assert(ok, rep); text(rep)";
    const check_line = "\n" ++ outcome_pieces.CHECK_PASS_LINE;
    const pass_line = "\n" ++ outcome_pieces.PASS_LINE;
    for ([_]bool{ true, false }) |in_git| {
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        try project.write("a.txt", "one\n");
        try project.write("src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n" ++
            "@(test)\ntest_one :: proc(t: ^testing.T) {\n\tx := 1\n" ++
            "\ttesting.expect_value(t, x, 2)\n}\n");
        if (in_git) {
            const arena = project.memory.allocator();
            const commands = [_][]const u8{
                "git init -q",
                "git add -A",
                "git -c user.name=test -c user.email=test@example.com commit -qm base",
            };
            for (commands) |command| {
                const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command }, .{});
                const result = project.harness.run(
                    arena,
                    .bash,
                    args,
                    false,
                    &project.stop,
                    .script,
                );
                errdefer std.debug.print("{s}: {s}\n", .{ command, result.text });
                try testing.expect(!result.failed);
            }
        }
        const arena = project.memory.allocator();
        var git_env: std.process.Environ.Map = .init(arena);
        defer git_env.deinit();
        const fixture_dir = try project.fixture.dir.realPathFileAlloc(testing.io, ".", arena);
        const home = try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena);
        try git_env.put("HOME", home);
        try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
        // Ignore the synthetic parent marker and any enclosing checkout.
        try git_env.put("GIT_CEILING_DIRECTORIES", fixture_dir);
        try project.write(".ymir/checks.json",
            \\{"checks":[{"id":"txt","include":["*.txt"],"run":["/bin/sh","-c",
            \\"exit 0","check","{files}"],"per":"file"}],"runners":[{"id":"tests",
            \\"run":["/bin/sh","-c","printf 'ok   pk (1s) \\n'; exit 0","tests","{args}"],
            \\"format":"odin","dirs":["src/{arg}"]}]}
        );
        {
            const session = if (in_git) "pass-git" else "pass";
            try project.start_with(.{ .outcome = pass, .session = session }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = pass;
            if (project.session.codemode.workspace) |*workspace| workspace.git_env = &git_env;
            const first = try outcome_pass_text(&project, check);
            try testing.expect(std.mem.find(u8, first, "Passed after") == null);
            const noop = "tools.bash{command=\"echo same\"}; " ++ check;
            const same = try outcome_pass_text(&project, noop);
            try testing.expect(std.mem.find(u8, same, "Passed after") == null);
            _ = try outcome_pass_text(&project, "tools.bash{command=\"echo two >> a.txt\"}");
            const changed = try outcome_pass_text(&project, check);
            errdefer std.debug.print("after bash, git={}: {s}\n", .{ in_git, changed });
            try testing.expect(std.mem.endsWith(u8, changed, check_line));
            try testing.expect(std.mem.find(u8, changed, outcome_pieces.PASS_LINE) == null);
            const tested = try outcome_pass_text(&project, "local r = tests{packages={'pk'}}; " ++
                "assert(r.ok and r.outcome_note == nil, r.text); text(r.text)");
            try testing.expect(std.mem.endsWith(u8, tested, pass_line));
        }
        {
            try project.start_with(.{ .outcome = pass, .session = "pass-edit" }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = pass;
            const first = try outcome_pass_text(&project, check);
            try testing.expect(std.mem.find(u8, first, outcome_pieces.PASS_LINE) == null);
            const edit = "tools.edit{path=\"a.txt\",oldText=\"one\",newText=\"ONE\"}; " ++ check;
            const edited = try outcome_pass_text(&project, edit);
            try testing.expect(std.mem.endsWith(u8, edited, check_line));
        }
        {
            try project.start_with(.{ .outcome = .empty, .session = "pass-off" }, null, null);
            defer project.session.deinit();
            project.session.codemode.outcome = .empty;
            const edit = "tools.edit{path=\"a.txt\",oldText=\"ONE\",newText=\"one\"}; ";
            const bash = "tools.bash{command=\"echo three >> a.txt\"}; " ++ check;
            const quiet = try outcome_pass_text(&project, edit ++ bash);
            try testing.expect(std.mem.find(u8, quiet, "Passed after") == null);
        }
    }
}

const OutcomePassTestError = error{ OutOfMemory, CodemodeFailed };

fn outcome_pass_text(
    project: *ReferenceProject,
    script: []const u8,
) OutcomePassTestError![]const u8 {
    const result = try project.run("outcome-pass", script, true);
    if (result.is_error) {
        std.debug.print("{s}: {s}\n", .{ script, result.text });
        return error.CodemodeFailed;
    }
    return result.text;
}

// reference: src/agent_core/outcome_test.odin:64
test "reference: failures get source context only with the context piece" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    var numbered: std.ArrayList(u8) = .empty;
    const line_count = 20;
    for (1..line_count + 1) |line| try numbered.print(arena, "a {d}\n", .{line});
    try project.write("src/a.txt", numbered.items);
    try project.write("src/pk/p_test.odin",
        \\package pk
        \\
        \\import "core:testing"
        \\
        \\@(test)
        \\test_one :: proc(t: ^testing.T) {
    ++ "\n\tx := 1\n\ttesting.expect_value(t, x, 2)\n}\n");
    try project.write(".ymir/checks.json",
        \\{"checks":[{"id":"txt","include":["*.txt"],"run":["/bin/sh","-c",
        \\"printf 'src/a.txt:12:3: error: bad thing\n'; exit 1","check","{files}"],"per":"file"}],
        \\"runners":[{"id":"tests","run":["/bin/sh","-c","printf '%b' \"$1\"; exit 1","tests",
        \\"FAIL pk (1s)\n[ERROR] --- [d] [p_test.odin:8:test_one()] want 2, got 1\n\n
    ++ "Finished 2 tests in 1ms. 1 test failed.\\n - pk.test_one\\twant 2, got 1\\n\"," ++
        "\"{args}\"],\"format\":\"odin\",\"dirs\":[\"src/{arg}\"]}]} ");
    const context_header = "Source at the failures";
    const bash_failure =
        \\local r = tools.bash({command="echo 'src/a.txt:3: boom'; exit 2"},{structured=true});
    ++ " assert(r.exit == 2); text(r.text)";
    {
        const pieces: outcome_pieces.Pieces = .initOne(.ctx);
        try project.start_with(.{ .outcome = pieces }, null, null);
        defer project.session.deinit();
        project.session.codemode.outcome = pieces;
        const checked = try project.run("check", "local ok, rep = check{paths={\"src/a.txt\"}}; " ++
            "assert(not ok); text(rep)", true);
        if (checked.is_error) std.debug.print("{s}\n", .{checked.text});
        try testing.expect(!checked.is_error);
        try testing.expect(std.mem.find(u8, checked.text, "bad thing") != null);
        try testing.expect(
            std.mem.find(u8, checked.text, "\n\nSource at the failures:\nsrc/a.txt:7-17\n") != null,
        );
        try testing.expect(std.mem.find(u8, checked.text, "    12\ta 12\n") != null);
        const tested = try project.run("tests", "local r = tests{packages={'pk'}}; " ++
            "assert(not r.ok and r.outcome_note == nil); text(r.text)", true);
        errdefer std.debug.print("tests: {s}\n", .{tested.text});
        try testing.expect(!tested.is_error);
        try testing.expect(
            std.mem.find(u8, tested.text, "Source at the failures:\nsrc/pk/p_test.odin:3-9\n") !=
                null,
        );
        try testing.expect(
            std.mem.find(u8, tested.text, "     8\t\ttesting.expect_value(t, x, 2)") != null,
        );
        const failed = try project.run("bash", bash_failure, true);
        errdefer std.debug.print("bash: {s}\n", .{failed.text});
        try testing.expect(!failed.is_error);
        try testing.expect(std.mem.find(u8, failed.text, "boom") != null);
        try testing.expect(
            std.mem.find(u8, failed.text, "Source at the failures:\nsrc/a.txt:1-8\n") != null,
        );
        const no_source = try project.run(
            "no-source",
            "text(tools.bash({command=\"echo 'src/a.txt:3: fine'\"},{structured=true}).text); " ++
                "text(tools.bash({command=\"echo 'src/none.txt:3: boom'; exit 2\"}," ++
                "{structured=true}).text)",
            true,
        );
        try testing.expect(!no_source.is_error);
        try testing.expect(std.mem.find(u8, no_source.text, "none.txt") != null);
        try testing.expect(std.mem.find(u8, no_source.text, context_header) == null);
    }
    try project.start_with(.{ .outcome = .empty }, null, null);
    defer project.session.deinit();
    project.session.codemode.outcome = .empty;
    const off = try project.run(
        "off",
        "local ok, rep = check{paths={\"src/a.txt\"}}; text(rep); " ++
            "text(tests{packages={'pk'}}.text); " ++
            "text(tools.bash({command=\"echo 'src/a.txt:3: boom'; exit 2\"}," ++
            "{structured=true}).text)",
        true,
    );
    errdefer std.debug.print("context off: {s}\n", .{off.text});
    try testing.expect(!off.is_error);
    try testing.expect(std.mem.find(u8, off.text, "bad thing") != null);
    try testing.expect(std.mem.find(u8, off.text, "boom") != null);
    try testing.expect(std.mem.find(u8, off.text, context_header) == null);
}

// reference: src/agent_core/spill_test.odin:14
test "reference: read and grep admit an external session spill" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const temp = try fixture.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", temp);
    const spills = @import("../harness/spill.zig");
    const root = try spills.root_of(arena, io, &env, temp);
    const pid = std.c.getpid();
    const id = try arena.print("spilltest-{d}", .{pid});
    const dir = try spills.session_folder(arena, root, id);
    const suffix = try arena.print("/ymir-out/{s}", .{id});
    try testing.expectEqualStrings(suffix, dir[dir.len -| suffix.len..]);
    var spill: spills.Spill = .{ .io = io, .dir = dir };
    const path = (try spill.path(arena, "toolu_X")) orelse return error.MissingSpillPath;
    try testing.expect(try spill.write_at(arena, path, "the whole output\n"));
    const home = try std.fs.path.join(arena, &.{ temp, "home" });
    var clock: FakeClock = .{};
    const policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = "/w/proj",
        .project = "/w/proj",
        .home = home,
    });
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    const read_args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    const grep_args = try std.json.Stringify.valueAlloc(arena, .{
        .path = path,
        .pattern = "the whole output",
    }, .{});
    try testing.expect(gate.agent_gate().check(.{
        .id = "toolu_X",
        .name = "read",
        .args = read_args,
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "toolu_X",
        .name = "grep",
        .args = grep_args,
    }) == .allow);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = "/w/proj",
        .home = home,
        .env = &.{},
        .spill_dir = dir,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer harness.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    const result = harness_tools.of(&harness).run(arena, .{
        .id = "toolu_X",
        .name = "read",
        .args_json = read_args,
    }, &stop);
    try reference_success(result, "the whole output");
}

// reference: src/agent_core/tool_catalog_test.odin:14
test "reference: native catalog checks model schemas and worker wait availability" {
    const Role = @import("../workers/tools.zig").Role;
    for ([_]Role{ .main, .worker }) |role| {
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        var coordination: Coordination = undefined;
        try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
            .project_db = ":memory:",
            .planner_db = ":memory:",
            .caller = .{
                .id = if (role == .worker) "fixture-worker" else "sup:s_reference",
                .session = "s_reference",
                .cwd = project.harness.context.root,
                .role = role,
            },
        });
        defer coordination.deinit();
        try project.start_with(.{}, null, &coordination);
        defer project.session.deinit();
        try project.session.describe(.{ .form = if (role == .worker) .worker else .main });
        const schemas = project.session.tools().schemas();
        const arena = project.memory.allocator();
        for (schemas, 0..) |schema, i| {
            for (schemas[0..i]) |previous| {
                try testing.expect(!std.mem.eql(u8, previous.name, schema.name));
            }
            _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, schema.schema, .{});
        }
        const scout = try ledger_schema(schemas, "scout");
        try testing.expect(std.mem.find(u8, scout.schema, "\"json\"") == null);
        for ([_][]const u8{ "explore", "task_context", "wait" }) |name| {
            for (schemas) |schema| try testing.expect(!std.mem.eql(u8, name, schema.name));
        }
        const bash = try ledger_schema(schemas, "bash");
        try testing.expectEqualStrings(
            comptime model_tools.harness(.bash).description ++ " " ++ description.BASH_PREFERENCE,
            bash.description,
        );
        const nested = project.session.codemode.catalog.list();
        var has_wait = false;
        for (nested) |tool| {
            if (std.mem.eql(u8, tool.name, "wait")) has_wait = tool.listed;
            if (std.mem.eql(u8, tool.name, "worker")) {
                try testing.expect(std.mem.find(u8, tool.schema_json, "task_context") == null);
            }
        }
        try testing.expectEqual(role == .worker, has_wait);
    }
}

// reference: src/agent_core/codemode_output_test.odin:286
test "reference: codemode spill preserves the full UTF-8 output" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const result = try project.run(
        "utf8-boundary",
        "text('A'..string.rep('界',40001)..'UTF8 END')",
        true,
    );
    try testing.expect(!result.is_error);
    try testing.expect(std.unicode.utf8ValidateSlice(result.text));
    const cap = @import("../harness/cap.zig").CAP;
    try testing.expect(result.text.len <= cap + 1024);
    try reference_contains(result.text, "bytes cut");
    try testing.expect(std.mem.endsWith(u8, result.text, "UTF8 END"));
    const path_head = "whole output: ";
    const from = std.mem.find(u8, result.text, path_head) orelse return error.MissingSpillPath;
    const rest = result.text[from + path_head.len ..];
    const end = std.mem.find(u8, rest, " — read/grep it") orelse return error.MissingSpillPath;
    const arena = project.memory.allocator();
    const glyph_count = 40_001;
    const expected = try arena.alloc(u8, 1 + glyph_count * "界".len + "UTF8 END".len);
    expected[0] = 'A';
    for (0..glyph_count) |index| {
        @memcpy(expected[1 + index * "界".len ..][0.."界".len], "界");
    }
    @memcpy(expected[expected.len - "UTF8 END".len ..], "UTF8 END");
    const bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        rest[0..end],
        arena,
        .limited(expected.len + 1),
    );
    try testing.expect(std.unicode.utf8ValidateSlice(bytes));
    try testing.expectEqualStrings(expected, bytes);
}

fn reference_contains(actual: []const u8, expected: []const u8) !void {
    if (std.mem.find(u8, actual, expected) == null) {
        std.debug.print("Expected fragment:\n{s}\nActual text:\n{s}\n", .{ expected, actual });
        return error.TestUnexpectedResult;
    }
}

fn reference_success(result: tools_module.Result, expected: []const u8) !void {
    try reference_contains(result.text, expected);
    try testing.expect(!result.is_error);
}
// no reference test: git grep -n 'unknown field raw' a0301b53d -- '*_test.odin'
// expected from: the reference binary, live raw page; see tool_catalog_test.odin:175–203.
test "codemode reference: a public read ignores the raw field" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("fixture", "a\r\n\nb\nlast");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("read-field", "return tools.read{path=\"fixture\", " ++
        "raw=true, offset=2, limit=3}", true);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "path: fixture\nlines: 2-4 of 4\ntext[3\t]{line\ttext:raw}:\n" ++
            "  2\t\n  3\tb\n  4\tlast\n\n(ignored unknown field raw; fields: " ++
            "body, callees, callers, full, kinds, limit, offset, outline, path, region, " ++
            "skeleton, symbol, symbols)",
        result.text,
    );
}

// reference: src/native_eval/native_eval_test.odin:376 and src/native_eval/structured.odin:61
test "codemode reference: a default raw page does not limit an edit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const page_lines = @import("../harness/files.zig").READ_LINES_MAX;
    const prefix = try arena.alloc(u8, 3 * page_lines);
    for (0..page_lines) |index| @memcpy(prefix[index * 3 ..][0..3], "x\r\n");
    const original = try arena.print("{s}old\r\nend", .{prefix});
    try project.write("fixture.txt", original);
    try project.start();
    defer project.session.deinit();

    const page = try project.run("cm-read-raw", "local r=tools.read(" ++
        "{path='fixture.txt'},{structured=true}); " ++
        "return table.concat({r.first,r.last,#r.lines,r.next,r.lines[1],r.lines[#r.lines]}," ++
        "'\\n')", true);
    try testing.expect(!page.is_error);
    try testing.expectEqualStrings(try arena.print("1\n{d}\n{d}\n{d}\nx\nx", .{
        page_lines, page_lines, page_lines + 1,
    }), page.text);

    const edited = try project.run("cm-edit-whole", "return edit_files{" ++
        "paths={'fixture.txt'},steps={{find='old',with='new'}},expect=1}", true);
    try testing.expect(!edited.is_error);
    try testing.expectEqualStrings(
        try arena.print("{s}new\r\nend", .{prefix}),
        try project.read("fixture.txt"),
    );
}

// reference: src/native_eval/native_eval_test.odin:352 and src/native_eval/structured.odin:284
test "codemode reference: structured grep adds the enclosing definition" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("main.c", "int target(void) {\n    return 0;\n}\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-grep-outline", "local r=tools.grep(" ++
        "{pattern='return',path='main.c',literal=true,expand='definition'}," ++
        "{structured=true}); local it=r.items[1]; " ++
        "return table.concat({it.symbol,it.last,it.def.name,it.def.first,it.def.last," ++
        "r.paths[1]},'\\n')", true);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("target\n3\ntarget\n1\n3\nmain.c", result.text);
}

// reference: src/agent_core/code_outline_test.odin:47
test "codemode reference: code_outline classifies hits and names their enclosing declarations" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.odin", "package a\n\n// helper doubles n.\n" ++
        "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n\nuse :: proc() {\n" ++
        "\tx := helper(3) // helper here\n\t_ = x\n}\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-outline", "return tools.code_outline{items={" ++
        "{path='a.odin',line=4,col=1},{path='a.odin',line=9,col=7}," ++
        "{path='a.odin',line=9,col=20},{path='a.odin',line=3,col=4}," ++
        "{path='missing.odin',line=1,col=1},{path='a.odin',line=99,col=1}}}", true);
    try testing.expectEqualStrings(
        "[{\"kind\":\"definition\",\"symbol\":\"helper\",\"symbol_kind\":\"function\"," ++
            "\"first\":4,\"last\":6},{\"kind\":\"call\",\"symbol\":\"use\"," ++
            "\"symbol_kind\":\"function\",\"first\":8,\"last\":11},{\"kind\":\"comment\"," ++
            "\"symbol\":\"use\",\"symbol_kind\":\"function\",\"first\":8,\"last\":11}," ++
            "{\"kind\":\"comment\"},{},{}]",
        result.text,
    );
    try testing.expect(!result.is_error);
    for (project.session.tools().schemas()) |schema| {
        try testing.expect(!std.mem.eql(u8, schema.name, "code_outline"));
    }
    try project.write("../home/.ssh/private.txt", "fixture marker\n");
    const denied = try project.run("cm-outline-denied", "return tools.code_outline{" ++
        "where={text='fixture',hits={{path='../home/.ssh/private.txt',line=1}}}}", true);
    try testing.expect(!denied.is_error);
    try testing.expectEqualStrings(
        "{\"items\":[],\"outside\":[],\"text\":\"where \\\"fixture\\\": " ++
            "0 hits in 0 definitions (tree-sitter)\"}",
        denied.text,
    );
}

// reference: src/agent_core/code_outline.odin:28
test "codemode reference: code_outline refuses missing arguments in dispatch order" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    for ([_][2][]const u8{
        .{ "{refs={}, where={}, items={}}", "code_outline: refs needs a name" },
        .{ "{items=false}", "code_outline: items must be an array of {path, line, col}" },
    }) |example| {
        const script = try project.memory.allocator().print(
            "local ok, why = pcall(tools.code_outline, {s}); assert(not ok); return why",
            .{example[0]},
        );
        const result = try project.run("cm-outline-refusal", script, true);
        try testing.expectEqualStrings(example[1], result.text);
        try testing.expect(!result.is_error);
    }
}

// reference: src/agent_core/code_outline_test.odin:62
test "codemode reference: refs counts identifier uses and reports unsearched files" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nhelper :: proc() {}\n\nuse :: proc() {\n" ++
        "\thelper() // helper\n\tf := helper\n\t_ = \"helper\"\n}\n");
    try project.write("src/b.py", "def helper():\n    pass\n\n# helper\nhelper()\n");
    try project.write("src/c.ts", "export function run() {\n  return helper('helper')\n}\n");
    try project.write("src/notes.txt", "helper\n");
    try project.start();
    defer project.session.deinit();
    const result = try project.run("cm-refs", "local r=refs{name=\"helper\", path=\"src\"}; " ++
        "for _,it in ipairs(r.items) do " ++
        "text(fmt(\"#%s:%d:%d %s %s\", it.path, it.line, it.col, it.kind, it.symbol or \"\")) " ++
        "end; text(fmt(\"#%d %s %s files=%d\", #r.items, r.items[1].kind, " ++
        "r.skipped[1], r.files))", true);
    for ([_][]const u8{
        "#src/a.odin:3:1 definition",
        "#src/a.odin:6:2 use use",
        "#src/a.odin:7:7 use use",
        "#6 definition src/notes.txt files=3",
    }) |want| try reference_success(result, want);
    const receiver = try project.run("cm-refs-receiver", "local r=json.decode(" ++
        "tools.code_outline{refs={name='helper',paths={'src/a.odin','src/b.py'," ++
        "'src/c.ts','src/notes.txt'}}}); return r.text", true);
    try reference_success(receiver, "refs of helper (tree-sitter, by name): 6 in 3 of 4 files");
    try reference_success(receiver, "src/a.odin:6:2 use in use: helper() // helper");
    try reference_success(receiver, "reference scan unavailable, not searched: src/notes.txt");
    const notes_script = "text(refs{name=\"helper\", path=\"src/notes.txt\"})";
    const notes = try project.run("cm-refs", notes_script, true);
    try reference_success(notes, "reference scan unavailable, not searched: src/notes.txt");
    try reference_success(notes, "not proof of absent references");
    const single = try project.run("cm-refs", "local r=refs{name=\"helper\", " ++
        "path=\"src/a.odin\"}; text(r.source); text(r)", true);
    try testing.expect(!single.is_error);
    try testing.expect(std.mem.startsWith(u8, single.text, "lsp\n3 references in 1 file") or
        std.mem.startsWith(u8, single.text, "tree-sitter\nrefs of helper"));
    const invalid = try project.run("cm-refs", "refs{name=\"a b\"}", true);
    try testing.expect(invalid.is_error);
    try reference_contains(invalid.text, "name is one identifier");
}

// reference: src/agent_core/code_outline_test.odin:100
test "codemode reference: where groups hits and rejects a literal before calls run" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\n// no such file here\n" ++
        "open_it :: proc() -> string {\n\treturn \"no such file\"\n}\n");
    try project.write("src/b.py", "class Store:\n    def load(self):\n" ++
        "        raise IOError('no such file')\n\nMSG = 'no such file'\n");
    try project.write("src/notes.txt", "no such file\n");
    try project.start();
    defer project.session.deinit();
    const grouped = try project.run("cm-where", "local r=where{text=\"no such file\", " ++
        "path=\"src\"}; text(r); for _,it in ipairs(r.items) do " ++
        "text(fmt(\"#%s %s %s %d-%d %s\", it.path, it.name, it.kind, it.first, it.last, " ++
        "table.concat(it.lines, \",\"))) end; text(fmt(\"#outside %d\", #r.outside))", true);
    for ([_][]const u8{
        "where \"no such file\": 5 hits in 2 definitions (tree-sitter), 3 outside any\n",
        "open_it (function) src/a.odin:4-6\n  hits at line 5\n" ++
            "     4\topen_it :: proc() -> string {\n",
        "Store.load (method) src/b.py:2-3\n  hits at line 3\n",
        "outside any definition:\n",
        "src/a.odin:3: // no such file here",
        "src/b.py:5: MSG = 'no such file'",
        "src/notes.txt:1: no such file",
        "#src/a.odin open_it function 4-6 5",
        "#src/b.py Store.load method 2-3 3",
        "#outside 3",
    }) |want| try reference_success(grouped, want);
    const receiver = try project.run("cm-where-receiver", "local r=json.decode(" ++
        "tools.code_outline{where={text='no such file',hits={{path='src/a.odin',line=5}," ++
        "{path='src/b.py',line=3},{path='src/notes.txt',line=1}}}}); return r.text", true);
    try reference_success(receiver, "where \"no such file\": " ++
        "3 hits in 2 definitions (tree-sitter), 1 outside any\n");
    try reference_success(receiver, "Store.load (method) src/b.py:2-3\n  hits at line 3\n");
    try reference_success(receiver, "outside any definition:\nsrc/notes.txt:1: no such file");
    const cap_script = "text(where{text=\"o\", path=\"src\", max=1})";
    const capped = try project.run("cm-where", cap_script, true);
    try reference_success(capped, "more definitions (max= or path= narrows");
    const literal = try project.run("cm-where", "text(where{text=\"zzz nothing\"}); where{}", true);
    try testing.expect(literal.is_error);
    try reference_contains(literal.text, ":1:34: where: text is required");
    try reference_contains(literal.text, "no code ran");
    try testing.expect(std.mem.find(u8, literal.text, "No matches") == null);
    const dynamic_script = "local none = {}; text(where{text=\"zzz nothing\"}); where(none)";
    const dynamic = try project.run("cm-where", dynamic_script, true);
    try testing.expect(dynamic.is_error);
    try reference_contains(dynamic.text, "No matches");
    try reference_contains(dynamic.text, "where: text is required");
}

fn reference_explore_files(project: *ReferenceProject) !void {
    try project.write("src/a/a.odin", "package a\n\nadd_two :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n");
    try project.write("src/a/a_test.odin", "package a\n\nuse :: proc() {\n\t_ = add_two(1)\n}\n");
}

// reference: src/agent_core/explore_test.odin:57
test "explore reference: the first search runs once per request and can be off" {
    const Pieces = @import("../harness/explore.zig").Pieces;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try reference_explore_files(&project);
    for ([_]bool{ true, false }) |on| {
        try project.start();
        defer project.session.deinit();
        project.session.codemode.explore.pieces = if (on) Pieces.initOne(.first) else .empty;
        project.session.tools().request("Fix add_two so that it adds.");
        const rounds = 2;
        for (0..rounds) |round| {
            const result = try project.run("explore", "local r=tools.grep({pattern=\"add_two\"," ++
                "path=\"src\"},{structured=true}); text(#r.items); " ++
                "text(tools.grep{pattern=\"add_two\",path=\"src/a/a.odin\"})", false);
            try testing.expect(!result.is_error);
            try testing.expect(std.mem.startsWith(u8, result.text, "2\n"));
            const shown = on and round == 0;
            const ranges = std.mem.count(u8, result.text, "src/a/a.odin:3-5 function add_two");
            try testing.expectEqual(@as(usize, @intFromBool(shown)), ranges);
            if (shown) {
                try reference_contains(result.text, " add_two (tests: src/a/a_test.odin)\n" ++
                    "3: add_two :: proc(n: int) -> int {");
                const occurrence =
                    "{id=\"u1\",op=\"occurrences\",path=\"src/a\",pattern=\"add_two\"}";
                try reference_contains(result.text, occurrence);
                const heading = "Definitions this request names";
                const definition = std.mem.find(u8, result.text, heading) orelse
                    return error.MissingDefinitions;
                // Single-file grep omits the path; the pinned index comparison uses -1.
                const grep = std.mem.find(u8, result.text, "a.odin:3:");
                const index: i64 = if (grep) |found| @intCast(found) else -1;
                try testing.expect(@as(i64, @intCast(definition)) > index);
            }
        }
        if (on) {
            project.session.tools().request("Now rename add_two.");
            const script = "text(tools.grep{pattern=\"x\",path=\"src\"})";
            const result = try project.run("explore", script, false);
            try reference_contains(result.text, "src/a/a.odin:3-5 ");
        }
    }
}

// reference: src/agent_core/explore_test.odin:120
test "explore reference: the result and guide give only one filled template" {
    const explore = @import("../harness/explore.zig");
    const Guide = @import("../agent/guide.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const cwd = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    try reference_explore_files(&project);
    try project.write("src/b/b.odin", "package b\n\nmore :: proc() {\n\t_ = add_two(2)\n}\n");
    for ([_]bool{ true, false }) |on| {
        try project.start();
        defer project.session.deinit();
        project.session.codemode.explore.pieces = if (on) explore.pieces_of("first") else .empty;
        project.session.tools().request("Fix add_two so that it adds.");
        const script = "text(tools.grep{pattern=\"add_two\",path=\"src\"})";
        const result = try project.run("c1", script, false);
        const next = "If you need the callers or the tests of these definitions before you act: " ++
            "this one call returns each line that names them";
        try testing.expectEqual(@as(usize, @intFromBool(on)), std.mem.count(u8, result.text, next));
        const nested = try arena.alloc(Guide.Call, result.nested.len);
        for (nested, result.nested) |*call, made| call.* = .{
            .name = made.name,
            .args = made.args_json,
            .text = made.text,
            .failed = made.failed,
            .refused = made.refused,
            .structured = made.structured,
            .created_plan = made.created_plan,
        };
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        guide.pieces = .initOne(.guide);
        const explored = std.mem.find(u8, result.text, explore.HEAD) != null;
        const line = try guide.turn(arena, .{ .io = testing.io, .cwd = cwd }, &.{.{
            .name = "codemode",
            .args = "{\"code\":\"x\"}",
            .text = result.text,
            .failed = result.is_error,
            .nested = nested,
        }}, explored);
        const occurrences = std.mem.find(u8, line, "op=\"occurrences\",pattern=\"add_two\"");
        try testing.expectEqual(!on, occurrences != null);
        if (on) {
            const expected = "[ymir guide] No change yet. Next: the remaining reads in one " ++
                "call. Edit when you can name the place, the existing code it reuses and " ++
                "the done check; for a question, answer from what you read.";
            try testing.expect(std.mem.startsWith(u8, line, expected));
        }
    }
}

pub const ReferenceSystem = struct {
    pub fn read(project: *ReferenceProject) ![]const u8 {
        return read_with_block(project, "");
    }

    fn read_with_block(project: *ReferenceProject, block: []const u8) ![]const u8 {
        const io = testing.io;
        const gpa = testing.allocator;
        const arena = project.memory.allocator();
        const fake = @import("../providers/fake.zig");
        const Native = @import("../agent/agent.zig");
        const Descriptor = @import("../providers/descriptor.zig").Descriptor;
        const replies = [_]fake.Reply{.{ .script = .{ .text = "done" } }};
        var provider = try fake.Server.init(io, 0, &replies);
        defer provider.deinit(io, gpa);
        var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
        defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
        var url_buffer: [64]u8 = undefined;
        const descriptor: Descriptor = .{
            .id = "fake",
            .base_url = provider.url(&url_buffer),
            .auth = .bearer,
            .wire = .chat,
            .flags = .{ .keepwarm = false },
        };
        var native: Native = .init(gpa, io, project.clock.clock(), .{
            .descriptor = &descriptor,
            .credential = .{ .secret = "test-key" },
            .model = "m",
            .session = "s_reference",
            .parts = .{
                .cwd = try project.fixture.dir.realPathFileAlloc(io, "repo", arena),
                .date = "2026-11-26",
            },
            .keepwarm = false,
        });
        defer native.deinit();
        native.tools = project.session.tools();
        try native.set_tooling_block(block);
        const agent = native.agent();
        try agent.prompt(.{ .text = "go" });
        const poll_count_max = 10_000;
        for (0..poll_count_max) |_| {
            const output = agent.next() orelse return error.MissingTurn;
            switch (output) {
                .done => break,
                .failure, .ended => return error.UnexpectedTurnEnd,
                .pending => try io.sleep(.fromMilliseconds(1), .awake),
                else => {},
            }
        } else return error.TurnTimeout;
        try serving.await(io);
        try testing.expectEqual(1, provider.bodies.items.len);
        const request = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            provider.bodies.items[0],
            .{ .allocate = .alloc_always },
        );
        const messages = request.object.get("messages") orelse return error.MissingMessages;
        if (messages.array.items.len == 0) return error.MissingSystem;
        const system = messages.array.items[0].object;
        const role = system.get("role") orelse return error.MissingSystemRole;
        try testing.expectEqualStrings("system", role.string);
        const content = system.get("content") orelse return error.MissingSystemContent;
        return content.string;
    }
};

// reference: src/agent_core/explore_test.odin:38
test "explore reference: pieces do not change the prompt or tool catalog" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const Snapshot = struct { system: []const u8, catalog: []const types.ToolSchema };
    var values: [2]Snapshot = undefined;
    for ([_]bool{ false, true }, &values) |on, *value| {
        try project.start();
        defer project.session.deinit();
        const explore = @import("../harness/explore.zig");
        project.session.codemode.explore.pieces = if (on) explore.pieces_of("all") else .empty;
        const catalog = project.session.tools().schemas();
        const copy = try arena.dupe(types.ToolSchema, catalog);
        for (copy) |*schema| {
            schema.name = try arena.dupe(u8, schema.name);
            schema.description = try arena.dupe(u8, schema.description);
            schema.schema = try arena.dupe(u8, schema.schema);
        }
        value.* = .{ .system = try ReferenceSystem.read(&project), .catalog = copy };
    }
    const off, const on = values;
    try testing.expectEqualStrings(off.system, on.system);
    try testing.expectEqual(off.catalog.len, on.catalog.len);
    for (off.catalog, on.catalog) |before, after| {
        try testing.expectEqualStrings(before.name, after.name);
        try testing.expectEqualStrings(before.description, after.description);
        try testing.expectEqualStrings(before.schema, after.schema);
    }
}

fn reference_finite_corpus(index: ?usize) !void {
    const cases = [_]struct { code: []const u8, edited: bool = false }{
        .{ .code = "local a=tools.read{path='input.txt'}; " ++
            "local b=tools.grep{pattern='alpha',path='input.txt'}; " ++
            "assert(string.find(a,'alpha',1,true)); assert(string.find(b,'alpha',1,true)); " ++
            "return 'ok'" },
        .{ .code = "local v=json.decode('[{\"n\":2},{\"n\":3}]'); " ++
            "local n=0; for _,x in ipairs(v) do n=n+x.n end; assert(n==5); return 'ok'" },
        .{
            .code = "local s=tools.read{path='input.txt'}; " ++
                "if string.find(s,'alpha',1,true) then " ++
                "tools.edit{path='input.txt',oldText='alpha',newText='ALPHA'} end; return 'ok'",
            .edited = true,
        },
        .{ .code = "local ok=pcall(function() tools.read{path='absent.txt'} end); " ++
            "assert(not ok); return 'ok'" },
    };
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    for (cases, 0..) |case, case_index| {
        if (index) |selected| {
            if (selected != case_index) continue;
        }
        try project.write("input.txt", "alpha\nbeta\n");
        // This fixture calls the evaluator without the agent's trace and result footer.
        const result = try @import("../codemode/codemode.zig").run(
            testing.allocator,
            project.memory.allocator(),
            project.session.codemode.catalog,
            case.code,
            .{ .stop = &project.stop, .io = testing.io },
        );
        try testing.expectEqualStrings("ok", result.text);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(
            if (case.edited) "ALPHA\nbeta\n" else "alpha\nbeta\n",
            try project.read("input.txt"),
        );
        try testing.expectError(error.FileNotFound, project.read("absent.txt"));
    }
}

// reference: src/agent_core/codemode_navigation_test.odin:15
test "codemode reference: missing read path spelling" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/gui/app_md_view.odin", "package gui\n");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const root = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    const missing = "src/gui/app_md_source.odin";
    for ([_]bool{ false, true }) |absolute| {
        const entered = if (absolute)
            try std.fs.path.join(arena, &.{ root, "./" ++ missing })
        else
            "./" ++ missing;
        const quoted = try std.json.Stringify.valueAlloc(arena, entered, .{});
        for ([_][]const u8{ "false", "true" }) |structured| {
            const code = try arena.print(
                "text(tools.read{{path=\"src/gui/app_md_view.odin\"}}); " ++
                    "tools.read({{path={s}}},{{structured={s}}}); " ++
                    "tools.read{{path=\"never.odin\"}}",
                .{ quoted, structured },
            );
            const result = try project.run("read-missing", code, false);
            try testing.expect(result.is_error);
            try reference_contains(result.text, "cannot read " ++ missing ++ ": ");
            try reference_contains(result.text, "Nearest folder that exists: src/gui.");
            try reference_contains(result.text, "Close names there: app_md_view.odin");
            try reference_contains(result.text, "\nsummary: call 2 failed (line 1): read " ++
                missing ++ "; 1 ok (1 read-only); 0 not run\ncalls[1]{n,status,tool,arg:raw}:" ++
                "\n  3,failed,read,never.odin");
            if (!absolute) try testing.expect(std.mem.find(u8, result.text, root) == null);
        }
    }
    const path = try std.fs.path.join(arena, &.{ root, "src/gui/app_md_view.odin" });
    const quoted = try std.json.Stringify.valueAlloc(arena, path, .{});
    const code = try arena.print(
        "text(tools.read({{path={s}, outline=true}},{{structured=true}}).path)",
        .{quoted},
    );
    const result = try project.run("read-outline", code, false);
    const got = std.mem.trim(u8, result.text, " \t\r\n");
    try testing.expectEqualStrings("src/gui/app_md_view.odin", got);
    try testing.expect(!result.is_error);
}

// reference: src/agent_core/tool_catalog_test.odin:232
test "codemode reference: structured scout tree" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.write("src/visible.py", "def visible(): pass\n");
    try project.start();
    defer project.session.deinit();
    const code = "\n\tlocal r=tools.scout({path='src',mode='tree'}, {structured=true})\n" ++
        "\tassert(type(r.items)=='table' and #r.items==1)\n" ++
        "\tassert(r.items[1].path=='visible.py' and type(r.text)=='string')\n" ++
        "\treturn 'structured scout without a format argument'\n" ++
        "\t";
    const result = try project.run("scout-structured", code, false);
    try reference_success(result, "structured scout without a format argument");
}

// reference: src/agent_core/tool_catalog_test.odin:219
test "codemode reference: removed explore tool" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const direct = project.session.tools().run(project.memory.allocator(), .{
        .id = "",
        .name = "explore",
        .args_json = "{}",
    }, &project.stop);
    try reference_contains(direct.text, "no tool");
    try testing.expect(direct.is_error);
    const nested = try project.run("removed-explore", "return tools.explore{}", false);
    try testing.expect(nested.is_error);
}

// reference: src/agent_core/tool_catalog_test.odin:147
test "codemode reference: unknown helper fields" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "alpha\n");
    var skills: SkillSession = .init(testing.allocator, testing.io, &.{});
    defer skills.deinit();
    try project.start_with(.{}, &skills, null);
    defer project.session.deinit();
    const code = "\n" ++
        "\t\tlocal function bad(f, args, want)\n" ++
        "\t\t\targs['bogus'] = 1\n" ++
        "\t\t\tlocal ok, err = pcall(f, args)\n" ++
        "\t\t\tassert(not ok and string.find(tostring(err), want, 1, true), tost" ++
        "ring(err))\n" ++
        "\t\tend\n" ++
        "\t\tbad(check, {paths={'a.txt'}}, 'check: unknown field bogus; fields:" ++
        " paths')\n" ++
        "\t\tbad(region, {path='a.txt', line=1}, 'region: unknown field bogus; " ++
        "fields: path, line, region')\n" ++
        "\t\tbad(wait_mail, {seconds=0}, 'wait_mail: unknown field bogus; field" ++
        "s: seconds, call, timeout')\n" ++
        "\t\tbad(tools.skill, {load='x'}, 'skill: unknown field bogus; fields: " ++
        "load, drop, select, deselect')\n" ++
        "\t\treturn 'unknown fields refused'\n" ++
        "\t";
    const result = try project.run("helper-unknown", code, true);
    try reference_success(result, "unknown fields refused");
}

// reference: src/agent_core/tool_catalog_test.odin:15-69; tool_catalog.odin:45,146-162
test "ledger nested bash catalog bytes" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const base = "Run bash -c in the project; capped output, timeout in seconds " ++
        "(default 120). background=true returns a job id at once; job=ID gives its state " ++
        "and output tail (status_only=true requires job and omits output reads/fields; " ++
        "kill=true still cancels), wait=N waits up to N s for its end, kill=true ends it. " ++
        "Jobs end with the session or a stop.";
    const suffix = " One command or project script; chains of grep, sed, cat, ls or git " ++
        "(;, &&, |) belong in codemode.";
    const script = "for _, tool in ipairs(TOOL_CATALOG) do " ++
        "if tool.name == 'bash' then return tool.description end end; error('missing bash')";
    const on = try project.run("catalog-on", script, true);
    try testing.expect(!on.is_error);
    try testing.expectEqualStrings(base ++ suffix, on.text);

    try project.session.describe(.{ .form = .main, .preferred = true });
    project.session.set_preferred(false);
    const off = try project.run("catalog-off", script, true);
    try testing.expect(!off.is_error);
    try testing.expectEqualStrings(base, off.text);
}

// reference: src/agent_core/tool_catalog_test.odin:174
test "codemode reference: native tool fields" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "alpha\n");
    try project.start_with(.{ .outcome = .empty }, null, null);
    defer project.session.deinit();
    const code = "\n" ++
        "\t\tlocal f = 'bogus'\n" ++
        "\t\tlocal args = {path='a.txt'}; args[f] = 1\n" ++
        "\t\tlocal noted = tools.read(args)\n" ++
        "\t\tassert(string.find(noted, 'alpha', 1, true), noted)\n" ++
        "\t\tassert(string.find(noted, '(ignored unknown field bogus; fields: b" ++
        "ody, callees, callers', 1, true), noted)\n" ++
        "\t\tlocal plain = tools.read{path='a.txt'}\n" ++
        "\t\tassert(not string.find(plain, 'ignored unknown field', 1, true), p" ++
        "lain)\n" ++
        "\t\tlocal w = {path='b.txt', content='beta'}; w.mode = 'x'\n" ++
        "\t\tassert(string.find(tools.write(w), '(ignored unknown field mode; f" ++
        "ields: content, path)', 1, true))\n" ++
        "\t\tlocal ok, err = pcall(tools.edit, {oldText='alpha', newText='gamma" ++
        "'})\n" ++
        "\t\tassert(not ok and string.find(err, 'edit: path is required; fields" ++
        ": edits, newText, oldText, path', 1, true), err)\n" ++
        "\t\tassert(string.find(tools.read{path='a.txt'}, 'alpha', 1, true))\n" ++
        "\t\tlocal typo = {pth='a.txt', oldText='alpha', newText='delta'}\n" ++
        "\t\tassert(string.find(tools.edit(typo), '(took pth as path)', 1, true))\n" ++
        "\t\tlocal s = {path='.'}; s[f] = 1\n" ++
        "\t\tok, err = pcall(tools.scout, s)\n" ++
        "\t\tassert(not ok and string.find(err, 'unknown scout control: bogus'," ++
        " 1, true), err)\n" ++
        "\t\treturn 'native fields checked'\n" ++
        "\t";
    const result = try project.run("native-fields", code, true);
    try reference_success(result, "native fields checked");
    try testing.expectEqualStrings("delta\n", try project.read("a.txt"));
    try testing.expectEqualStrings("beta", try project.read("b.txt"));
    const arena = project.memory.allocator();
    const exposed = try project.run("native-fields", "return json.encode(TOOL_CATALOG)", true);
    try testing.expect(!exposed.is_error);
    const items = try std.json.parseFromSliceLeaky(std.json.Value, arena, exposed.text, .{});
    try testing.expect(items == .array);
    try testing.expect(items.array.items.len > 0);
    for (items.array.items) |item| {
        try testing.expect(item == .object);
        const name = item.object.get("name") orelse return error.MissingName;
        const checked = item.object.get("fields") orelse return error.MissingFields;
        try testing.expect(name == .string);
        try testing.expect(checked == .bool);
        const kind = harness_catalog.kind_of(name.string);
        try testing.expectEqual(kind != null, checked.bool);
    }
}

// reference: src/agent_core/codemode_navigation_test.odin:167
test "codemode reference: missing read recovery and lock" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.fixture.dir.createDirPath(testing.io, "repo/.git");
    try project.fixture.dir.createDirPath(testing.io, "repo/local");
    try project.write(
        "remote.odin",
        "package p\nRemote :: proc() -> int { return 7654 }\n",
    );
    try project.start();
    defer project.session.deinit();
    const recover = "\n" ++
        "local r=tools.read({path='local/guess.odin',symbol='Remote'},{structur" ++
        "ed=true})\n" ++
        "assert(r.recovery.missing_path=='local/guess.odin')\n" ++
        "assert(r.items[1].path=='remote.odin' and string.find(r.items[1].text," ++
        "'7654',1,true))\n" ++
        "local t=tools.read{path='local/guess.odin',symbol='Remote'}\n" ++
        "assert(string.find(t,'does not exist',1,true) and string.find(t,'remot" ++
        "e.odin',1,true))\n" ++
        "text('recovery-script-continued')\n";
    try reference_success(
        try project.run("recover-read", recover, false),
        "recovery-script-continued",
    );
    const arena = project.memory.allocator();
    const remote = try project.fixture.dir.realPathFileAlloc(testing.io, "repo/remote.odin", arena);
    project.gate.resolver.secrets = .{ .items = &.{.{ .path = remote, .tree = false }} };
    const locked = "\n" ++
        "local ok,why=pcall(tools.read,{path='local/guess.odin',symbol='Remote'})\n" ++
        "assert(not ok and string.find(why,'recovery search',1,true) and string" ++
        ".find(why,'blocked',1,true),why)\n" ++
        "assert(not string.find(why,'7654',1,true))\n" ++
        "text('recovery-scope-locked')\n";
    try reference_success(try project.run("lock-recovery", locked, false), "recovery-scope-locked");
}

// reference: src/agent_core/codemode_navigation_test.odin:214
test "codemode reference: real OLS definition after edit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const path = try testing.environ.getAlloc(arena, "PATH");
    const config_module = @import("../lsp/config.zig");
    const ols = try config_module.find_program(arena, testing.io, path, "ols") orelse {
        std.debug.print("Not checked: real OLS freshness; OLS is not installed\n", .{});
        return error.SkipZigTest;
    };
    try project.write("input.odin", "package fixture\n\n" ++
        "Foo :: proc() -> int { return 11 }\nUse :: proc() -> int { return Foo() }\n");
    const config = try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = "ols", .enabled = true, .include = .{"*.odin"}, .command = .{ols} }},
    }, .{});
    try project.write(".ymir/checks.json", config);
    const table = try languages.merge(arena, &.{languages.DEFAULT_JSON});
    try project.start_with(.{ .path = path }, null, null);
    defer project.session.deinit();
    project.session.set_table(&table);
    const code = "\n" ++
        "local before=tools.lsp{action='definition',path='input.odin',line=4,co" ++
        "lumn=31}\n" ++
        "assert(outcome().outcome=='Found',before)\n" ++
        "assert(string.find(before,'return 11',1,true),before)\n" ++
        "tools.edit{path='input.odin',oldText='return 11',newText='return 22'}\n" ++
        "local after=tools.lsp{action='definition',path='input.odin',line=4,col" ++
        "umn=31}\n" ++
        "assert(outcome().outcome=='Found',after)\n" ++
        "assert(string.find(after,'return 22',1,true),after)\n" ++
        "assert(not string.find(after,'return 11',1,true),after)\n" ++
        "text('real-ols-fresh-definition')\n";
    try reference_success(
        try project.run("real-ols-fresh", code, false),
        "real-ols-fresh-definition",
    );
}

// reference: src/agent_core/code_test.odin:15
test "reference: bash changes from below the repository root close the open document" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init_at(.auto, "sub");
    defer project.deinit();
    const io = testing.io;
    const arena = project.memory.allocator();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const config = @import("../lsp/config.zig");
    // skip: missing ols language server on PATH.
    if (try config.find_program(arena, io, path_env, "ols") == null) return error.SkipZigTest;
    try project.write("target.odin", "package sample\nhelper :: proc() {}\n");
    // A real index lets native bash report the deletion instead of fabricating a trailer.
    const init = "{\"command\":\"git -C .. init -q && git -C .. add -- target.odin\"}";
    const setup = project.harness.run(arena, .bash, init, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{setup.text});
    try testing.expect(!setup.failed);
    const table = try languages.merge(arena, &.{languages.DEFAULT_JSON});
    try project.start_with(.{ .path = path_env }, null, null);
    defer project.session.deinit();
    project.session.set_table(&table);
    const tools = project.session.tools();
    const nav = tools.run(arena, .{
        .id = "c0",
        .name = "lsp",
        .args_json = "{\"action\":\"symbols\",\"path\":\"../target.odin\"}",
    }, &project.stop);
    errdefer std.debug.print("Symbols: {s}\n", .{nav.text});
    try testing.expect(!nav.is_error);
    const sessions = project.session.client.sessions.items;
    try testing.expect(sessions.len > 0);
    const path = try project.fixture.dir.realPathFileAlloc(io, "repo/target.odin", arena);
    const uri = try lsp_client.uri_of(arena, path);
    try testing.expect(sessions[0].docs.items.len > 0);
    try testing.expectEqualStrings(uri, sessions[0].docs.items[0].uri);
    const bash = tools.run(arena, .{
        .id = "c1",
        .name = "bash",
        .args_json = "{\"command\":\"rm ../target.odin\"}",
    }, &project.stop);
    errdefer std.debug.print("Bash: {s}\n{s}\n", .{ bash.text, bash.details });
    try testing.expect(!bash.is_error);
    try testing.expect(std.mem.find(u8, bash.text, "[changed: target.odin]") != null);
    const after = project.session.client.sessions.items;
    try testing.expect(after.len > 0);
    for (after[0].docs.items) |doc| try testing.expect(!std.mem.eql(u8, uri, doc.uri));
}

// reference: src/agent_core/code_test.odin:44
test "reference: a read clears its format note during a running check" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const io = testing.io;
    const arena = project.memory.allocator();
    try project.write("a.go", "package a\nvar b=1\n");
    try project.write("busy.txt", "busy\n");
    try project.write("gofmt", "#!/bin/sh\nprintf 'package a\\nvar b = 1\\n'\n");
    const repo_path = try project.fixture.dir.realPathFileAlloc(io, "repo", arena);
    const ready_fifo = try arena.printSentinel("{s}/ready_fifo", .{repo_path}, 0);
    const release_fifo = try arena.printSentinel("{s}/release_fifo", .{repo_path}, 0);
    try testing.expectEqual(@as(c_int, 0), test_mkfifo(ready_fifo, 0o600));
    try testing.expectEqual(@as(c_int, 0), test_mkfifo(release_fifo, 0o600));
    const ready_fd = std.c.open(ready_fifo, .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    if (ready_fd < 0) return error.FifoOpenFailed;
    defer _ = std.c.close(ready_fd);
    const release_fd = std.c.open(release_fifo, .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    if (release_fd < 0) return error.FifoOpenFailed;
    defer _ = std.c.close(release_fd);
    try project.write("busy.sh",
        \\echo ok > ready_fifo
        \\read _ < release_fifo
    );
    const chmod = "{\"command\":\"chmod 700 gofmt\"}";
    const setup = project.harness.run(arena, .bash, chmod, false, &project.stop, .direct);
    try testing.expect(!setup.failed);
    const path = try project.fixture.dir.realPathFileAlloc(io, "repo/gofmt", arena);
    const config = try std.json.Stringify.valueAlloc(arena, .{ .checks = .{
        .{
            .id = "go",
            .include = .{"*.go"},
            .run = .{"/usr/bin/true"},
            .format = .{path},
            .format_on = true,
            .per = "file",
        },
        .{
            .id = "busy",
            .include = .{"busy.txt"},
            .run = .{ "/bin/sh", "busy.sh" },
            .per = "file",
        },
    } }, .{});
    try project.write(".ymir/checks.json", config);
    try project.start();
    defer project.session.deinit();
    const tools = project.session.tools();
    const formatted = tools.run(arena, .{
        .id = "c0",
        .name = "check",
        .args_json = "{\"paths\":[\"a.go\"]}",
    }, &project.stop);
    errdefer std.debug.print("Formatter check: {s}\n", .{formatted.text});
    try testing.expect(!formatted.is_error);
    try testing.expectEqualStrings("package a\nvar b = 1\n", try project.read("a.go"));
    try testing.expectEqual(1, project.session.check_catalog.notes.count());

    var busy_memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer busy_memory.deinit();
    var busy_done: Io.Event = .unset;
    var busy = try io.concurrent(reference_tool_until, .{
        tools,         busy_memory.allocator(),
        tools_module.Call{
            .id = "c1",
            .name = "check",
            .args_json = "{\"paths\":[\"busy.txt\"]}",
        },
        &project.stop, &busy_done,
    });
    defer _ = busy.await(io);
    defer project.stop.store(true, .release);
    var ready_pfd = [1]std.c.pollfd{.{
        .fd = ready_fd,
        .events = std.c.POLL.IN,
        .revents = 0,
    }};
    if (std.c.poll(&ready_pfd, 1, 5_000) <= 0) return error.CheckDidNotStart;
    var ready_buf: [16]u8 = undefined;
    _ = std.c.read(ready_fd, &ready_buf, ready_buf.len);

    var read_memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer read_memory.deinit();
    var read_done: Io.Event = .unset;
    var read_call = try io.concurrent(reference_tool_until, .{
        tools,         read_memory.allocator(),
        tools_module.Call{
            .id = "c2",
            .name = "read",
            .args_json = "{\"path\":\"a.go\"}",
        },
        &project.stop, &read_done,
    });
    defer _ = read_call.await(io);
    const READ_TIMEOUT_S = 2;
    const finished = read_done.waitTimeout(io, .{ .duration = .{
        .raw = .fromSeconds(READ_TIMEOUT_S),
        .clock = .awake,
    } });
    const ran_while_busy = !busy_done.isSet();
    const go = "go\n";
    _ = std.c.write(release_fd, go, go.len);
    const read = read_call.await(io);
    const checked = busy.await(io);
    try finished;
    try testing.expect(ran_while_busy);
    try testing.expect(!checked.is_error);
    try testing.expect(!read.is_error);
    errdefer std.debug.print("Read: {s}\n", .{read.text});
    try testing.expect(std.mem.find(u8, read.text, "1\tpackage a\n") != null);
    try testing.expectEqual(0, project.session.check_catalog.notes.count());
}

fn reference_tool_until(
    tools: Tools,
    arena: Allocator,
    call: tools_module.Call,
    stop: *const std.atomic.Value(bool),
    event: *Io.Event,
) tools_module.Result {
    defer event.set(testing.io);
    return tools.run(arena, call, stop);
}

// reference: src/agent_core/codemode_test.odin:93
test "codemode reference: finite corpus" {
    try reference_finite_corpus(null);
}

// reference: src/agent_core/scout_query_acceptance_test.odin:33
test "scout reference: normal codemode acceptance" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.start_with_session("scout-query-acceptance");
    defer project.session.deinit();
    const result = try project.run(
        "scout-query-acceptance",
        @embedFile("testdata/scout_query/acceptance.lua"),
        false,
    );
    try project.write("acceptance-receipt.jsonl", result.text);
    try reference_success(result, "scout-query-normal-acceptance");
}

// reference: src/agent_core/scout_host_test.odin:44
test "ledger harness reference: scout admits a configured library root" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.fixture.dir.createDirPath(testing.io, "lib/fmt");
    try project.fixture.dir.writeFile(testing.io, .{
        .sub_path = "lib/fmt/fmt.odin",
        .data = "package fmt\n\nshout :: proc() {}\n",
    });
    try project.write("main.odin", "package main\n");
    try project.write(".ymir/roots.json", "{\"roots\": {\"lib\": \"../lib\"}}");
    try project.start();
    defer project.session.deinit();
    const result = try project.session.scout.call(project.memory.allocator(),
        \\{"path":"lib:","queries":[{"id":"s","op":"symbols","symbol":"shout"}]}
    , false);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(!result.failed);
    try reference_contains(result.text, "lib:fmt/fmt.odin");
}

// reference: src/agent_core/scout_host_test.odin:14
test "ledger harness reference: scout honors ignores in a checkout under home" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    const arena = project.memory.allocator();
    const home = try project.fixture.dir.realPathFileAlloc(testing.io, ".", arena);
    var policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = project.harness.context.root,
        .project = project.harness.context.root,
        .home = home,
    });
    policy.mode = .read_only;
    project.gate.put(policy, false);
    try project.write(".git/HEAD", "ref: refs/heads/main\n");
    try project.write(".gitignore", "hidden.py\n");
    try project.write("hidden.py", "def hidden(): pass\n");
    try project.write("visible.py", "def visible(): pass\n");
    try project.start();
    defer project.session.deinit();
    try testing.expect((try project.gate.scout_read_refusal(arena, home)).len > 0);
    const result = try project.session.scout.call(arena,
        \\{"mode":"tree","depth":2,"json":true}
    , false);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(!result.failed);
    try reference_contains(result.text, "\"path\":\"visible.py\"");
    try testing.expect(std.mem.find(u8, result.text, "\"path\":\"hidden.py\"") == null);
    try testing.expect(std.mem.find(u8, result.text, "\"scan_partial\":true") == null);
}

// reference: src/agent_core/scout_watch_test.odin:126
test "ledger harness reference: a refused watch refresh keeps the pending result" {
    var project: ReferenceProject = undefined;
    try project.init(.full);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const request = "{\"watch\":true}";
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
    const key = (try scout_tool.Watches.key(arena, project.harness.context.root, value)) orelse
        return error.MissingWatchKey;
    const watches = &project.session.watches;
    try watches.capture(key, request, false, "previous");
    const gate: @import("agent.zig").Gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: @import("agent.zig").ToolCall) @import("agent.zig").GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    watches.folded();
    const notices = try project.session.scout.refresh(arena, gate, &project.stop);
    try testing.expectEqual(0, notices.len);
    try testing.expectEqualStrings("previous", watches.items[0].body);
    try testing.expect(watches.items[0].pending);
}

/// One native turn of `native` on its fake provider, to its end.
fn watch_turn(native: *ScoutTestProvider.Native) !void {
    const agent = native.agent();
    try agent.prompt(.{ .text = "go" });
    const poll_count_max = 30_000;
    for (0..poll_count_max) |_| {
        const output = agent.next() orelse return error.MissingTurn;
        switch (output) {
            .done => return,
            .failure, .ended => return error.UnexpectedTurnEnd,
            .pending => try Io.sleep(testing.io, .fromMilliseconds(1), .awake),
            else => {},
        }
    }
    return error.TurnTimeout;
}

/// The history messages that are a scout watch notice.
fn watch_notices(native: *ScoutTestProvider.Native) u32 {
    var count: u32 = 0;
    for (native.history.items()) |message| for (message.blocks) |block| {
        if (block == .text and std.mem.startsWith(u8, block.text, "[scout watch result]")) {
            count += 1;
        }
    };
    return count;
}

/// The text blocks of `messages`, joined.
fn watch_history_text(
    arena: Allocator,
    messages: []const @import("../providers/types.zig").Message,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (messages) |message| for (message.blocks) |block| {
        if (block == .text) try out.appendSlice(arena, block.text);
    };
    return out.items;
}

/// The system message of the provider request `index`, as JSON text.
fn watch_system(arena: Allocator, provider: *ScoutTestProvider, index: usize) ![]const u8 {
    const body = provider.server.bodies.items[index];
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
        .allocate = .alloc_always,
    });
    const messages = request.object.get("messages") orelse return error.MissingMessages;
    if (messages.array.items.len == 0) return error.MissingSystem;
    return std.json.Stringify.valueAlloc(arena, messages.array.items[0], .{});
}

// reference: src/agent_core/scout_watch_test.odin:63
test "reference scout watch: a request takes one changed result; a fold resends it once" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init_at(.full, "source");
    defer project.deinit();
    const arena = project.memory.allocator();
    try project.write("source/map.odin", "package sample\nAlpha :: struct {value: int}\n");
    try project.start_with_session("watch");
    defer project.session.deinit();
    const watched = project.session.tools().run(arena, .{
        .id = "map",
        .name = "scout",
        .args_json = "{\"watch\":true}",
    }, &project.stop);
    errdefer std.debug.print("watch:\n{s}\n", .{watched.text});
    try testing.expect(!watched.is_error);
    try testing.expectEqual(1, project.session.watches.count);
    var provider: ScoutTestProvider = undefined;
    try provider.start(&project, &.{
        .{ .script = .{ .text = "unchanged" } },
        .{ .script = .{ .text = "changed" } },
        .{ .script = .{ .text = "again" } },
        .{ .script = .{ .text = "Synthetic summary." } },
        .{ .script = .{ .text = "after fold" } },
        .{ .script = .{ .text = "after fold again" } },
        .{ .script = .{ .tool_name = "scout", .tool = "x", .tool_args = "{\"watch\":false}" } },
        .{ .script = .{ .text = "refused" } },
        .{ .script = .{ .text = "stopped" } },
    });
    defer provider.close();
    const native = &provider.native;
    try native.history.append_text(.user, "Synthetic task.");
    // An unchanged source adds nothing.
    try watch_turn(native);
    try testing.expectEqual(0, watch_notices(native));
    const initial_count = native.history.items().len;
    const old = try watch_history_text(arena, native.history.items());
    const prefix = try watch_system(arena, &provider, 0);
    // A changed source appends one notice; the prefix and the earlier messages stay.
    try project.write("source/map.odin", "package sample\nBeta :: struct {value: int}\n");
    try watch_turn(native);
    try testing.expectEqual(1, watch_notices(native));
    try testing.expectEqualStrings(prefix, try watch_system(arena, &provider, 1));
    const items = native.history.items();
    try reference_contains(try watch_history_text(arena, items[initial_count..]), "Beta");
    try testing.expectEqualStrings(old, try watch_history_text(arena, items[0..initial_count]));
    try watch_turn(native);
    try testing.expectEqual(1, watch_notices(native));
    // An ordinary successful fold marks one resend, not a persistent reminder.
    const fold_at = native.fold_at.load(.acquire);
    native.set_fold_at(1);
    try testing.expect((try native.agent().compact(arena)) == .changed);
    try testing.expectEqual(1, native.folds);
    native.set_fold_at(fold_at);
    const folded = watch_notices(native);
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    // A refusal still blocks a stop; the ordinary gate is not bypassed.
    const gate_types = @import("agent.zig");
    native.gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: gate_types.ToolCall) gate_types.GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    try watch_turn(native);
    try testing.expectEqual(1, project.session.watches.count);
    const refused = refused: {
        for (native.history.items()) |message| for (message.blocks) |block| {
            if (block != .tool_result) continue;
            for (block.tool_result.parts) |part| {
                if (part != .text) continue;
                if (std.mem.find(u8, part.text, "scout refused") != null) break :refused true;
            }
        };
        break :refused false;
    };
    try testing.expect(refused);
    native.gate = project.gate.agent_gate();
    // A local stop does not open the source, even when the watched folder is gone.
    try project.fixture.dir.rename("repo/source", project.fixture.dir, "repo/moved", io);
    const stop = try project.run("stop", "return tools.scout{path='./',watch=false}", false);
    errdefer std.debug.print("stop:\n{s}\n", .{stop.text});
    try testing.expect(!stop.is_error);
    try testing.expectEqual(0, project.session.watches.count);
    try project.fixture.dir.rename("repo/moved", project.fixture.dir, "repo/source", io);
    const stopped = native.history.items().len;
    try project.write("source/map.odin", "package sample\nGamma :: struct {}\n");
    try watch_turn(native);
    try testing.expectEqual(folded + 1, watch_notices(native));
    try testing.expectEqual(stopped + 2, native.history.items().len);
}

// reference: src/agent_core/scout_evidence_fold_test.odin:12
test "ledger harness reference: a fold carries only shown scout evidence" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.start_with_session("scout-evidence-fold");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const result = try project.run("scout-evidence",
        \\text(tools.scout{path='src',queries={{id='o',op='occurrences',pattern='package'}}})
    , false);
    try testing.expect(!result.is_error);
    const start = std.mem.find(u8, result.text, "Evidence ") orelse return error.MissingEvidence;
    const id = std.mem.sliceTo(result.text[start + "Evidence ".len ..], ' ');
    const Message = @import("../providers/types.zig").Message;
    const fold_scout = @import("../agent/fold_scout.zig");
    const store = &project.session.recalls;
    var opts: fold_scout.Options = .{
        .session = "scout-evidence-fold",
        .root = project.harness.context.root,
        .now_ms = project.session.scout.now_ms(),
    };
    const quiet: Message = .{ .role = .user, .blocks = &.{.{ .text = "no scout here" }} };
    opts.run = &.{quiet};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{.{ .role = .user, .blocks = &.{.{ .text = result.text }} }};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{ quiet, .{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "scout-evidence",
        .parts = &.{.{ .text = result.text }},
    } }} } };
    const note = try fold_scout.recovery(arena, store, opts);
    const line = try arena.print("the fold dropped scout context {s} (scope: src); " ++
        "recall it with tools.scout{{recall=\"{s}\"}}", .{ id, id });
    try reference_contains(note, line);
    try testing.expectEqual(1, std.mem.count(u8, note, "Hint: "));
    const run = opts.run;
    opts.run = &.{};
    opts.previous = note;
    try reference_contains(try fold_scout.recovery(arena, store, opts), line);
    opts.previous = "";
    opts.run = run;
    opts.session = "other";
    const other = try fold_scout.recovery(arena, store, opts);
    try testing.expect(std.mem.find(u8, other, "scout context") == null);
}

// reference: src/agent_core/worker_scout_stop_test.odin:10
test "ledger harness reference: worker stop needs no source" {
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const watches = &project.session.watches;
    const paths = "\"paths\":[\"missing-source\",\"missing-second\"]";
    const start = "{" ++ paths ++ ",\"watch\":true}";
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, start, .{});
    const key = (try scout_tool.Watches.key(arena, project.harness.context.root, request)) orelse
        return error.MissingWatchKey;
    try watches.capture(key, start, false, "retained local data");
    const worker = @import("../workers/start_scout.zig");
    const Agent = @import("agent.zig");
    const refusal: Agent.Gate = .{ .check_fn = struct {
        fn check(_: ?*anyopaque, _: Agent.ToolCall) Agent.GateResult {
            return .{ .deny = "scout refused" };
        }
    }.check };
    const stop = "[{\"recipe\":{" ++ paths ++ ",\"watch\":false}}]";
    const refused: worker.Context = .{ .scout = &project.session.scout, .gate = refusal };
    _ = try worker.receive_bounded(arena, refused, stop, "", 0);
    try testing.expectEqual(1, watches.count);
    const notice = try worker.receive_bounded(arena, .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    }, stop, "", 0);
    try testing.expectEqual(0, watches.count);
    try reference_contains(notice, "scout watch stopped");
    try testing.expectEqual(0, project.session.servers.count());
}

// reference: src/agent_core/scout_clone_test.odin:15
test "reference scout: clone evidence into a worker session" {
    const worker = @import("../workers/start_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\nalpha :: proc() -> int {return 7}\n");
    try project.start_with_session("clone-parent");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const sender: worker.Context = .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    };
    const first = try sender.scout.call(arena, try clone_fixture_args(arena, "alpha"), false);
    try testing.expect(!first.failed);
    const id = try clone_evidence_id(first.text);
    for ([_]struct { []const u8, []const u8 }{
        .{ "[{\"clone\":\"s1\",\"evidence\":\"forged\"}]", "only clone=\"<scout id>\"" },
        .{ "[{\"clone\":\"s9-zz\"}]", "unknown or expired scout id" },
    }) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{});
        const refused = try worker.prepare(arena, sender, value, null, "");
        try testing.expect(refused.failed);
        try reference_contains(refused.text, case[1]);
    }
    const seed = try worker.prepare(arena, sender, try clone_selection(arena, id), null, "");
    try testing.expect(!seed.failed);
    try reference_contains(seed.text, "return 7");
    var receiver_store: RecallStore = .init(testing.allocator, "wk".*);
    defer receiver_store.deinit();
    var receiver_scout = project.session.scout;
    receiver_scout.store = &receiver_store;
    receiver_scout.session = "clone-worker";
    const receiver: worker.Context = .{ .scout = &receiver_scout, .gate = sender.gate };
    const notice = try worker.receive_bounded(arena, receiver, seed.text, "", 0);
    try reference_contains(notice, try arena.print(
        "(scope: src; clone of parent {s}, not rerun)",
        .{id},
    ));
    try reference_contains(notice, "Evidence s1-");
    try reference_contains(notice, "Source: unchanged since (1 file checked).");
    try reference_contains(notice, "return 7");
    try project.write("src/a.odin", "package a\nalpha :: proc() -> int {return 8}\n");
    const recall_args = try std.json.Stringify.valueAlloc(arena, .{
        .recall = try clone_evidence_id(notice),
    }, .{});
    const recall = try receiver_scout.call(arena, recall_args, false);
    try testing.expect(!recall.failed);
    try reference_contains(recall.text, "changed or unreadable since: src/a.odin");
    try reference_contains(recall.text, "return 7");
    try reference_contains(recall.text, try arena.print("clone of parent {s}", .{id}));

    const padding: [9000]u8 = @splat('y');
    try project.write("src/big.odin", "package a\nbig :: proc() {\n /* " ++ padding ++ " */\n}\n");
    const large = try sender.scout.call(arena, try clone_fixture_args(arena, "big"), false);
    const big = try clone_selection(arena, try clone_evidence_id(large.text));
    const too_large = try worker.prepare(arena, sender, big, null, "");
    try testing.expect(too_large.failed);
    try reference_contains(too_large.text, "scout clones encode to");
    try reference_contains(too_large.text, "clone a narrower result");

    for ([_][]const u8{ "../outside", "~/home.txt", "/abs", "src/a.odin" }) |path| {
        const wire = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = RecallStore.Record{
            .short = "s1-ab",
            .text = "x",
            .scope = "src",
            .roots = &.{"src"},
            .files = &.{.{ .path = path, .version = 1 }},
        } }}, .{});
        const received = try worker.receive_bounded(arena, receiver, wire, "", 0);
        try testing.expectEqual(
            std.mem.eql(u8, path, "src/a.odin"),
            std.mem.find(u8, received, "clone of parent s1-ab, not rerun") != null,
        );
    }
}

fn clone_fixture_args(arena: Allocator, symbol: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "{{\"path\":\"src\",\"queries\":[" ++
            "{{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"{s}\"}}," ++
            "{{\"id\":\"b\",\"op\":\"body\",\"from\":\"s\"}}],\"view\":\"full\"}}",
        .{symbol},
    );
}

fn clone_selection(arena: Allocator, id: []const u8) !std.json.Value {
    const selection = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = id }}, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, selection, .{});
}

fn clone_evidence_id(body: []const u8) error{MissingEvidence}![]const u8 {
    const prefix = "Evidence ";
    const start = std.mem.find(u8, body, prefix) orelse return error.MissingEvidence;
    return std.mem.sliceTo(body[start + prefix.len ..], ' ');
}

// reference: src/agent_core/worker_scout_bounds_test.odin:109
test "reference worker scout: receiver cannot see denied source" {
    const worker = @import("../workers/start_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    try project.write(
        ".ymir/session.db/never.py",
        "def Denied_Receiver_Fact(): return 'source sentinel'\n",
    );
    try project.start_with_session("yw_denied");
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const path = try arena.print("{s}/.ymir/session.db", .{project.harness.context.root});
    try testing.expect((try project.gate.scout_read_refusal(arena, path)).len > 0);
    const selection = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\[ {"path":".ymir/session.db","watch":true} ]
    , .{});
    const seed = try worker.prepare(arena, null, selection, null, "");
    try testing.expect(!seed.failed);
    const body = try worker.receive_bounded(arena, .{
        .scout = &project.session.scout,
        .gate = project.gate.agent_gate(),
    }, seed.text, "", 0);
    try testing.expectEqual(0, project.session.watches.count);
    try testing.expectEqual(1, std.mem.count(u8, body, "<scout_map>"));
    for ([_][]const u8{ "Denied_Receiver_Fact", "source sentinel", "never.py" }) |fact| {
        try testing.expect(std.mem.find(u8, body, fact) == null);
    }
    try reference_contains(body, "scout blocked");
}

// reference: src/agent_core/scout_evidence_fold_test.odin:52
test "ledger harness reference: a fold keeps scout evidence still shown by a clone" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    const session = "scout-evidence-fold-clone";
    try project.start_with_session(session);
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const result = try project.run("scout-evidence",
        \\text(tools.scout{path='src',queries={{id='o',op='occurrences',pattern='package'}}})
    , false);
    try testing.expect(!result.is_error);
    const prefix = "Evidence ";
    const start = std.mem.find(u8, result.text, prefix) orelse return error.MissingEvidence;
    const id = std.mem.sliceTo(result.text[start + prefix.len ..], ' ');
    const worker = @import("../workers/start_scout.zig");
    const context: worker.Context = .{ .scout = &project.session.scout, .gate = .none };
    const bytes = try std.json.Stringify.valueAlloc(arena, .{.{ .clone = id }}, .{});
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const seed = try worker.prepare(arena, context, request, null, "");
    try testing.expect(!seed.failed);
    const cloned = try worker.receive(arena, context, seed.text);
    const cloned_start = std.mem.find(u8, cloned, prefix) orelse return error.MissingEvidence;
    const cloned_id = std.mem.sliceTo(cloned[cloned_start + prefix.len ..], ' ');
    const shown: types.Message = .{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = "scout-evidence",
        .parts = &.{.{ .text = result.text }},
    } }} };
    const notice: types.Message = .{ .role = .user, .blocks = &.{.{ .text = cloned }} };
    const fold_scout = @import("../agent/fold_scout.zig");
    var opts: fold_scout.Options = .{
        .session = session,
        .root = project.harness.context.root,
        .now_ms = project.session.scout.now_ms(),
        .run = &.{notice},
        .is_notice = struct {
            fn check(_: types.Message, _: usize) bool {
                return true;
            }
        }.check,
    };
    const store = &project.session.recalls;
    const note = try fold_scout.recovery(arena, store, opts);
    try reference_contains(note, try arena.print("scout context {s} ", .{cloned_id}));
    opts.run = &.{shown};
    opts.kept = &.{ notice, shown };
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
    opts.run = &.{};
    opts.previous = note;
    opts.kept = &.{notice};
    try testing.expectEqualStrings("", try fold_scout.recovery(arena, store, opts));
}

// reference: src/agent_core/scout_registry_fold_test.odin:11
test "reference scout: fold carries a named investigation into replay" {
    const fold = @import("../agent/fold.zig");
    const recovery = @import("../agent/fold_scout.zig");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    const arena = project.memory.allocator();
    const filler = try arena.alloc(u8, 9 * (@divFloor(fold.SUMMARY_RESULT_MAX, 9) + 1));
    for (0..@divExact(filler.len, 9)) |index| @memcpy(filler[index * 9 ..][0..9], "evidence ");
    try project.write("src/pricing/fold.odin", try std.mem.concat(arena, u8, &.{
        "package pricing\nfold_body :: proc() {\n // negative input\n /* ", filler, " */\n}\n",
    }));
    const session = "scout-fold";
    try project.start_with_session(session);
    defer project.session.deinit();
    const result = try project.run(session,
        \\text(tools.scout{path='.',queries={{id='orientation',op='orient'},
        \\ {id='named_body',op='body',path='src/pricing/fold.odin',symbol='fold_body'}},
        \\ run={'orientation','named_body'},view='full'})
    , false);
    try testing.expect(!result.is_error);
    try testing.expect(result.text.len > fold.SUMMARY_RESULT_MAX);
    const prefix = "investigation_id: ";
    const start = std.mem.find(u8, result.text, prefix) orelse return error.MissingInvestigation;
    const id = std.mem.sliceTo(result.text[start + prefix.len ..], '\n');
    const scout = &project.session.scout;
    const records = &project.session.recalls;
    try testing.expect(records.live_handle(session, id, scout.now_ms()));

    var provider: ScoutTestProvider = undefined;
    try provider.start(&project, &.{
        .{ .script = .{ .text = "Summarize the source." } },
        .{ .script = .{ .text = "Continue." } },
    });
    defer provider.close();
    const native = &provider.native;
    native.set_fold_at(1);
    native.set_fold_keep(0);
    try native.history.append(.{ .role = .user, .blocks = &.{.{ .tool_result = .{
        .call_id = session,
        .parts = &.{.{ .text = result.text }},
    } }} });
    try native.history.append_text(.user, "Continue with the named investigation.");
    const agent = native.agent();
    try testing.expect((try agent.compact(arena)) == .changed);
    try testing.expectEqual(1, native.folds);
    try testing.expectEqual(2, native.history.items().len);
    const note = native.history.items()[0].blocks[0].text;
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(note, part);
    var options: recovery.Options = .{
        .session = session,
        .root = records.root,
        .now_ms = scout.now_ms(),
        .previous = note,
    };
    const metadata = try recovery.recovery(arena, records, options);
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(metadata, part);
    try testing.expect(metadata.len <= fold.SUMMARY_RESULT_MAX);
    try testing.expect(std.mem.find(u8, metadata, "evidence ") == null);
    const stripped = try recovery.cut(arena, metadata);
    try testing.expectEqualStrings("", std.mem.trim(u8, stripped, " \n\r\t"));
    options.session = "another-session";
    try testing.expectEqualStrings("", try recovery.recovery(arena, records, options));

    const replay = try project.run("scout-replay", try arena.print(
        "local r=tools.scout({{path='.',investigation_id={f},run={{'named_body'}}," ++
            "view='full'}},{{structured=true}}); assert(#r.queries==1); text(json.encode(r))",
        .{std.json.fmt(id, .{})},
    ), false);
    try reference_success(replay, "negative input");
    try native.history.append_text(.user, "Continue again.");
    try testing.expect((try agent.compact(arena)) == .changed);
    try testing.expectEqual(2, native.folds);
    const next = native.history.items()[0].blocks[0].text;
    for ([_][]const u8{ id, "named_body", "orientation" }) |part|
        try reference_contains(next, part);
    try testing.expectEqual(1, std.mem.count(u8, next, recovery.HEAD));
    try provider.serving.await(testing.io);
}

const ScoutTestProvider = struct {
    const Fake = @import("../providers/fake.zig").Server;
    const Native = @import("../agent/agent.zig");
    const Descriptor = @import("../providers/descriptor.zig").Descriptor;
    const Serving = Io.Future(@typeInfo(@TypeOf(Fake.serve)).@"fn".return_type.?);

    server: Fake,
    serving: Serving,
    descriptor: Descriptor,
    url: [64]u8,
    native: Native,

    fn start(
        fixture: *ScoutTestProvider,
        project: *ReferenceProject,
        replies: []const @import("../providers/fake.zig").Reply,
    ) !void {
        const io = testing.io;
        const gpa = testing.allocator;
        fixture.server = try Fake.init(io, 0, replies);
        errdefer fixture.server.deinit(io, gpa);
        fixture.serving = try io.concurrent(Fake.serve, .{ &fixture.server, io, gpa });
        fixture.descriptor = .{
            .id = "fake",
            .base_url = fixture.server.url(&fixture.url),
            .auth = .bearer,
            .wire = .chat,
            .flags = .{ .keepwarm = false },
        };
        fixture.native = .init(gpa, io, project.clock.clock(), .{
            .descriptor = &fixture.descriptor,
            .credential = .{ .secret = "test-key" },
            .model = "m",
            .session = project.session.scout.session,
            .parts = .{ .cwd = project.harness.context.root, .date = "2026-11-26" },
            .keepwarm = false,
        });
        fixture.native.tools = project.session.tools();
        fixture.native.gate = project.gate.agent_gate();
        fixture.native.fold_scout_store = &project.session.recalls;
        fixture.native.watch_scout = &project.session.scout;
    }

    fn close(fixture: *ScoutTestProvider) void {
        fixture.native.deinit();
        fixture.serving.cancel(testing.io) catch |err| std.log.debug("fake provider: {t}", .{err});
        fixture.server.deinit(testing.io, testing.allocator);
    }
};

// reference: src/agent_core/scout_lsp_test.odin:16
test "reference scout: host LSP rows are bounded and busy does not wait" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Lsp = @import("../scout/inventory_page.zig").Lsp;
    var project: ReferenceProject = undefined;
    try project.init(.read_only);
    defer project.deinit();
    const arena = project.memory.allocator();
    for ([_][]const u8{ "a.scout_unknown", "b.scout_unknown", "c.scout_unknown" }) |path| {
        try project.write(path, "source\n");
    }
    try project.start();
    defer project.session.deinit();
    const receiver = &project.session.scout;
    try testing.expect(receiver.inventory_client != null);
    const first = try receiver.call(arena, "{\"mode\":\"definitions\",\"json\":true}", false);
    try testing.expect(!first.failed);
    const page = try std.json.parseFromSliceLeaky(
        struct { lsp: []const Lsp },
        arena,
        first.text,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expectEqual(2, page.lsp.len);
    for (page.lsp) |entry| {
        try testing.expectEqualStrings("unavailable", @tagName(entry.status));
        try testing.expect(entry.recovery.len > 0);
    }
    const args = "{\"path\":\"a.scout_unknown\",\"mode\":\"definitions\",\"json\":true}";
    const busy = busy: {
        const client = &project.session.client;
        client.mutex.lockUncancelable(testing.io);
        defer client.mutex.unlock(testing.io);
        break :busy try receiver.call(arena, args, false);
    };
    try testing.expect(!busy.failed);
    try reference_contains(busy.text, "\"status\":\"busy\"");
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{
            .id = "fixture",
            .enabled = true,
            .include = .{"*.scout_unknown"},
            .command = .{ executable, "ledger_definition" },
        }},
    }, .{}));
    const config = try arena.print("{s}/.ymir/checks.json", .{project.harness.context.root});
    project.session.client.options.checks_files = .{ config, "" };
    const warm = try project.run("scout-lsp-warm",
        \\text(tools.lsp{action="symbols",path="a.scout_unknown"})
    , false);
    try testing.expect(!warm.is_error);
    const recovered = try receiver.call(arena, args, false);
    try testing.expect(!recovered.failed);
    try reference_contains(recovered.text, "\"status\":\"recovery\"");
    try reference_contains(recovered.text, "unranked");
    try reference_contains(recovered.text, "no recognized installed grammar");
}

// reference: src/agent_core/scout_lsp_test.odin:54
test "ledger harness reference: installed OLS confirms a source reference through codemode" {
    const io = testing.io;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    const arena = project.memory.allocator();
    const lookup = try std.process.run(arena, io, .{
        .argv = &.{ "/bin/sh", "-c", "command -v ols" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(3), .clock = .awake }) },
    });
    // skip: missing ols language server on PATH.
    if (!lookup.term.success()) return error.SkipZigTest;
    const ols = std.mem.trim(u8, lookup.stdout, " \t\r\n");
    // skip: missing ols language server on PATH.
    if (!std.fs.path.isAbsolute(ols)) return error.SkipZigTest;
    try project.write("input.odin", "package fixture\nNoise_A :: 1\nNoise_B :: 2\n" ++
        "Noise_C :: 3\nNoise_D :: 4\nNoise_E :: 5\n" ++
        "Scout_Fact :: proc() -> int { return 11 }\n" ++
        "Use_Fact :: proc() -> int { return Scout_Fact() }\n");
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = "ols", .enabled = true, .include = .{"*.odin"}, .command = .{ols} }},
    }, .{}));
    try project.start();
    defer project.session.deinit();
    const result = try project.run("scout-real",
        \\local warm = tools.lsp{action="symbols",path="input.odin"}
        \\local r = tools.scout({path=".",queries={
        \\ {id="symbol",op="symbols",path="input.odin",symbol="Scout_Fact"},
        \\ {id="refs",op="references",from="symbol"}
        \\}},{structured=true})
        \\local refs=r.queries[2]
        \\assert(refs.status=="confirmed",json.encode(r))
        \\assert(not refs.partial,json.encode(r))
        \\local found=false
        \\for _,group in ipairs(refs.groups) do
        \\ for _,span in ipairs(group.ranges) do if span.first==8 then found=true end end
        \\end
        \\assert(found,"missing actual reference: "..json.encode(r))
        \\text("real OLS confirmed declarations and references via agent codemode scout")
    , false);
    try reference_success(result, "real OLS confirmed");
}

const ReferenceFixtureError = Allocator.Error || Io.Dir.WriteFileError || Io.Dir.CreateDirPathError;

/// The fixture's build.sh. The test writes it into the fixture project; the repository holds no
/// shell script (AGENTS.md: all project code is Zig).
const SCOUT_FIXTURE_BUILD_SH =
    \\#!/bin/sh
    \\# Build the billing pricing package.
    \\odin build src/pricing -build-mode:obj
    \\
;

fn write_scout_fixture(project: *ReferenceProject) ReferenceFixtureError!void {
    const fixture_files = [_]struct { []const u8, []const u8 }{
        .{ "README.md", @embedFile("testdata/scout_query/README.md") },
        .{ "AGENTS.md", @embedFile("testdata/scout_query/AGENTS.md") },
        .{ "Makefile", @embedFile("testdata/scout_query/Makefile") },
        .{ "build.sh", SCOUT_FIXTURE_BUILD_SH },
        .{
            "src/pricing/pricing.odin",
            @embedFile("testdata/scout_query/src/pricing/pricing.odin"),
        },
        .{
            "src/pricing/callers.odin",
            @embedFile("testdata/scout_query/src/pricing/callers.odin"),
        },
        .{ "src/pricing/other.odin", @embedFile("testdata/scout_query/src/pricing/other.odin") },
        .{
            "services/reporting/reporting.odin",
            @embedFile("testdata/scout_query/services/reporting/reporting.odin"),
        },
        .{
            "services/reporting/README.md",
            @embedFile("testdata/scout_query/services/reporting/README.md"),
        },
        .{
            "services/reporting/AGENTS.md",
            @embedFile("testdata/scout_query/services/reporting/AGENTS.md"),
        },
        .{ "duplicate/pricing.odin", @embedFile("testdata/scout_query/duplicate/pricing.odin") },
        .{ "tests/pricing_test.odin", @embedFile("testdata/scout_query/tests/pricing_test.odin") },
    };
    for (fixture_files) |file| try project.write(file[0], file[1]);
}

// reference: src/agent_core/contract_test.odin:14
const CONTRACT_ASSERTIONS =
    "local function fits(c, t, where)\n" ++
    "  assert(type(t)=='table', where..': not a table: '..type(t))\n" ++
    "  local ok = {}\n" ++
    "  for _,k in ipairs(c.required or {}) do ok[k]=true; assert(t[k]~=nil, w" ++
    "here..': no '..k) end\n" ++
    "  for _,k in ipairs(c.optional or {}) do ok[k]=true end\n" ++
    "  for k in pairs(t) do assert(ok[k], where..': '..tostring(k)..' is not " ++
    "in the contract') end\n" ++
    "  for i,it in ipairs(c.item and t.items or {}) do fits(c.item, it, where" ++
    "..'.items['..i..']') end\n" ++
    "end\n" ++
    "local function conforms(name, mode, ...)\n" ++
    "  local m\n" ++
    "  for _,x in ipairs(contract(name).returns) do if x.mode==mode then m=x " ++
    "end end\n" ++
    "  assert(m, name..': no mode '..mode)\n" ++
    "  local v = ...\n" ++
    "  if m.shape=='string' then assert(type(v)=='string', name..'.'..mode..'" ++
    ": not a string')\n" ++
    "  elseif m.shape=='table' then fits(m, v, name..'.'..mode)\n" ++
    "  elseif m.shape=='map' then for id,e in pairs(v) do fits(m, e, name..'[" ++
    "'..id..']') end\n" ++
    "  elseif m.shape=='values' then\n" ++
    "    local vs = table.pack(...)\n" ++
    "    assert(vs.n==#m.values, name..': '..vs.n..' values, the contract has" ++
    " '..#m.values)\n" ++
    "    for i,c in ipairs(m.values) do\n" ++
    "      local want = c.type:gsub('%[%]$','')\n" ++
    "      if want=='integer' then assert(math.type(vs[i])=='integer', name.." ++
    "'.'..c.name..': not an integer')\n" ++
    "      else assert(type(vs[i])==want, name..'.'..c.name..': '..type(vs[i]" ++
    ")..', not '..want) end\n" ++
    "      if c.required then fits(c, vs[i], name..'.'..c.name) end\n" ++
    "      if c.item then for j,it in ipairs(vs[i]) do fits(c.item, it, name." ++
    ".'.'..c.name..'['..j..']') end end\n" ++
    "    end\n" ++
    "  end\n" ++
    "  return true\n" ++
    "end\n";

const SCOUT_CONTRACT_SCRIPT =
    "\n" ++
    "local s={structured=true}\n" ++
    "local aliases={path='src/codemode',queries={{id='c',op='search',text='ym" ++
    "ir_lua_run'},{id='pref',op='symbols',symbol='prefetch_start'},{id='pbody" ++
    "',op='body',from='pref'}},view='full'}\n" ++
    "local canonical={path='src/codemode',queries={{id='c',op='occurrences',p" ++
    "attern='ymir_lua_run'},{id='pref',op='symbols',symbol='prefetch_start'}," ++
    "{id='pbody',op='body',from='pref'}},view='full'}\n" ++
    "-- Compare evidence, not session-specific handles.\n" ++
    "for _,request in ipairs({aliases,canonical}) do\n" ++
    " local plain=tools.scout(request)\n" ++
    " assert(plain:find('c (occurrences)',1,true) and plain:find('PREFETCH_BO" ++
    "DY',1,true),plain)\n" ++
    "end\n" ++
    "local expected=tools.scout(canonical,s).queries\n" ++
    "for _,result in ipairs({tools.scout(aliases,s),tools.scout(aliases,s),to" ++
    "ols.scout(canonical,s)}) do\n" ++
    " conforms('scout','queries',result)\n" ++
    " for i,q in ipairs(result.queries) do\n" ++
    "  assert(q.id==expected[i].id and q.op==expected[i].op and q.status=='ok" ++
    "' and not q.partial)\n" ++
    "  assert(json.encode(q.groups)==json.encode(expected[i].groups),'alias e" ++
    "vidence differs')\n" ++
    " end\n" ++
    " assert(result.queries[1].groups[1].ranges[1].text:find('ymir_lua_run',1" ++
    ",true))\n" ++
    " assert(result.queries[3].groups[1].ranges[1].text:find('PREFETCH_BODY'," ++
    "1,true))\n" ++
    "end\n" ++
    "local discovered=contract('scout')\n" ++
    "for _,key in ipairs({'json','mode','depth','offset','limit','queries','e" ++
    "xpand','run','watch','investigation_id'}) do\n" ++
    " assert(discovered.args.types[key], 'missing scout mode field '..key)\n" ++
    "end\n" ++
    "assert(discovered.returns[2].fields.queries.item.required[1]=='id')\n" ++
    "local native_json=tools.scout{path='.',json=true}\n" ++
    "assert(json.decode(native_json).queries,'native JSON mode')\n" ++
    "local plain_args={path='src/pricing',queries={{id='price_body',op='body'" ++
    ",path='src/pricing/pricing.odin',symbol='price_total'}},view='full'}\n" ++
    "for _,plain in ipairs({tools.scout(plain_args),tools.scout(plain_args)})" ++
    " do\n" ++
    " assert(type(plain)=='string' and plain:find('price_body',1,true) and pl" ++
    "ain:find('negative input',1,true),plain)\n" ++
    " assert(plain:find('src/pricing/pricing.odin',1,true) and not plain:find" ++
    "('Query index:',1,true),plain)\n" ++
    " for _,noise in ipairs({'Usage:','Retention:','Coverage:','partial=false" ++
    "','Expand with expand='}) do assert(not plain:find(noise,1,true),plain) " ++
    "end\n" ++
    " local _,bodies=plain:gsub('negative input','')\n" ++
    " assert(bodies==1,'body must appear once: '..plain)\n" ++
    "end\n" ++
    "local args={path='.'}\n" ++
    "conforms('scout','queries',tools.scout(args,s))\n" ++
    "assert(args.json==nil,'structured transport must not mutate caller argum" ++
    "ents')\n" ++
    "conforms('scout','queries',tools.scout(nil,s))\n" ++
    "local r=tools.scout({path='.',queries={{id='files',op='files'}},run={'fi" ++
    "les'}},s)\n" ++
    "conforms('scout','queries',r)\n" ++
    "assert(r.investigation.status=='available')\n" ++
    "local id=r.investigation.id\n" ++
    "conforms('scout','listing',tools.scout({path='.',investigation_id=id,run" ++
    "=json.array{}},s))\n" ++
    "conforms('scout','queries',tools.scout({path='.',investigation_id=id,que" ++
    "ries={{id='files',op='files',limit=1}},run={'files'},view='full'},s))\n" ++
    "conforms('scout','legacy',tools.scout({path='src',mode='tree'},s))\n" ++
    "conforms('scout','legacy',tools.scout({path='src',mode='tree'},s))\n" ++
    "conforms('scout','stopped',tools.scout({path='src',watch=false},s))\n" ++
    "assert(contract('scout').args.types.queries:find('op:',1,true))\n" ++
    "assert(contract('scout').args.types.expand:find('result_id:',1,true))\n" ++
    "local help=signature('async.scout')\n" ++
    "assert(help:find('No universal text field',1,true) and help:find('Query " ++
    "fields:',1,true),help)\n" ++
    "assert(help:find('search aliases occurrences',1,true) and help:find('tex" ++
    "t aliases pattern',1,true),help)\n" ++
    "local first=assert(help:find(\"text(tools.scout{path='.'})\",1,true))\n" ++
    "local last=assert(help:find('Query fields:',first,true))\n" ++
    "text(help:sub(first,last-1))\n";

const SCOUT_EVIDENCE_SCRIPT =
    "\n" ++
    "local args={path='src/pricing',queries={{id='body',op='body',path='src/p" ++
    "ricing/pricing.odin',symbol='price_total'}},run={'body'},view='full'}\n" ++
    "text(tools.scout(args))\n" ++
    "local sync=tools.scout(args,{structured=true})\n" ++
    "local async_result=tools.scout(args,{structured=true})\n" ++
    "for _,r in ipairs({sync,async_result}) do\n" ++
    " assert(r.queries[1].groups[1].ranges[1].text:find('negative input',1,tr" ++
    "ue))\n" ++
    " text({id=r.investigation.id,names=r.investigation.names,queries=r.queri" ++
    "es,partial=r.partial})\n" ++
    "end\n";

const PLANNER_CONTRACT_SCRIPT =
    "\n" ++
    "conforms('plan_create', 'values', plan_create{title='Chain', steps={'One" ++
    "','Two'}})\n" ++
    "conforms('step_done', 'values', step_done{step=1})\n" ++
    "local rep = tests{packages={'pk'}}\n" ++
    "assert(rep.ok==false and #rep.failures==1, rep.text)\n" ++
    "conforms('tests', 'report', rep)\n" ++
    "text('conforms')";

// reference: src/agent_core/contract_test.odin:46
test "reference contracts: Scout modes and recipes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try write_scout_fixture(&project);
    try project.write("src/codemode/fixture.odin", "package fixture\nymir_lua_run :: proc() {}\n" ++
        "prefetch_start :: proc() { /* PREFETCH_BODY */ }\n");
    try project.start_with_session("scout-contract");
    defer project.session.deinit();
    const alias_reply = try project.run("alias", "text(tools.scout{path='src/codemode'," ++
        "queries={{id='c',op='search',text='ymir_lua_run'},{id='pref',op='symbols'," ++
        "symbol='prefetch_start'},{id='pbody',op='body',from='pref'}},view='full'})", false);
    try reference_success(alias_reply, "PREFETCH_BODY");
    const result = try project.run("contract", CONTRACT_ASSERTIONS ++ SCOUT_CONTRACT_SCRIPT, false);
    errdefer std.debug.print("Scout contract: {s}\n", .{result.text});
    try testing.expect(!result.is_error);
    const arena = project.memory.allocator();
    var published: std.ArrayList(u8) = .empty;
    const recipe_lines_max = 120;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, result.text, " \r\n\t"), '\n');
    for (0..recipe_lines_max) |index| {
        const line = lines.next() orelse break;
        if (index + 1 == recipe_lines_max) return error.TooManyRecipes;
        if (std.mem.find(u8, line, "async.") != null) continue;
        if (published.items.len != 0) try published.append(arena, '\n');
        try published.appendSlice(arena, line);
    }
    const recipes = try project.run("recipes", published.items, false);
    errdefer std.debug.print("Scout recipes: {s}\n", .{recipes.text});
    try testing.expect(!recipes.is_error);
    const evidence = try project.run("evidence", SCOUT_EVIDENCE_SCRIPT, false);
    errdefer std.debug.print("Scout evidence: {s}\n", .{evidence.text});
    try testing.expect(!evidence.is_error);
}

const NATIVE_CONTRACT_SCRIPT =
    "\nlocal s = {structured=true}\nconforms('read', 'text', tools.read{path=" ++
    "'src/a.odin'})\nconforms('read', 'lines', tools.read({path='src/a.odin'" ++
    ", offset=2, limit=2}, s))\nconforms('read', 'definitions', tools.read({" ++
    "path='src/a.odin', symbol='parse_args'}, s))\nconforms('read', 'definit" ++
    "ions', tools.read({path='src/a.odin', outline=true}, s))\nconforms('rea" ++
    "d', 'bodies', tools.read({path='src', symbols={'parse_args','nope'}}, " ++
    "s))\nconforms('grep', 'lines', tools.grep({pattern='parse_args', path='" ++
    "src', context=1}, s))\nconforms('grep', 'bodies', tools.grep({pattern='" ++
    "parse_args', path='src', body=true}, s))\nconforms('find', 'paths', too" ++
    "ls.find({pattern='*.odin', path='src'}, s))\nconforms('ls', 'paths', to" ++
    "ols.ls({path='.'}, s))\nconforms('bash', 'run', tools.bash({command='ec" ++
    "ho hi; exit 3'}, s))\nconforms('check', 'values', check{paths={'src/a.o" ++
    "din'}})\nconforms('git', 'text', git{})\nconforms('git_data', 'data', gi" ++
    "t_data{})\nconforms('git_data', 'data', git_data{blame={path='src/a.odi" ++
    "n', from=1}})\n-- the small operations: a bounded projection, selected " ++
    "numbered lines, a reference summary\nlocal g = tools.grep({pattern='par" ++
    "se_args', path='src'}, s)\nlocal p = pick(g, {'text'}, 1)\nconforms('pic" ++
    "k', 'data', p)\nassert(p.shown==1 and p.items[1].path=='src/a.odin' and" ++
    " p.items[1].line==3 and p.truncated==true and #g.items==2, p.text)\nloc" ++
    "al okp, why = pcall(pick, g, {'txt'})\nassert(not okp and why:find('pic" ++
    "k: unknown field txt; fields: ', 1, true), why)\nlocal rl = read_lines{" ++
    "path='src/a.odin', lines={3, '1-2', 9}}\nconforms('read_lines', 'data'," ++
    " rl)\nassert(#rl.items==3 and rl.items[1].line==1 and rl.items[3].text=" ++
    "='parse_args :: proc() { x := 1 }' and rl.missing[1]==9, rl.text)\nloca" ++
    "l absent = read_lines{path='src/a.odin', lines={'100-130'}}\nassert(#ab" ++
    "sent.missing==31 and absent.missing[31]==130, absent.text)\nlocal many " ++
    "= {}; for i=1,401 do many[i]=100+i end\nlocal bounded, why_bound = pcal" ++
    "l(read_lines, {path='src/a.odin', lines=many})\nassert(not bounded and " ++
    "why_bound:find('more than 400 lines',1,true), tostring(why_bound))\nloc" ++
    "al empty = pick({items={}, truncated=true}, {'path','line'})\nassert(em" ++
    "pty.total==nil and empty.shown==0 and empty.truncated)\nassert(pick({it" ++
    "ems={}, more=true}, {'path'}).truncated)\nassert(pick({items={}, partia" ++
    "l=true}, {'path'}).total==nil)\nlocal optional = pick({items={{path='a'" ++
    ",line=1,text='x'}}}, {'symbol'})\nassert(optional.shown==1 and optional" ++
    ".items[1].symbol==nil and optional.items[1].path=='a')\nlocal rf = refs" ++
    "{name='parse_args', path='src'}\nconforms('refs', 'data', rf)\nassert(rf" ++
    ".summary:find('2 references of parse_args in 1 files', 1, true) and rf" ++
    ".summary:find('src/a.odin 2 (1 def, ', 1, true) and rf.by_file[1].tota" ++
    "l==2, rf.summary)\n-- arguments: the native schema for tools, the helpe" ++
    "r's own check for helpers\nlocal r = contract('tools.read')\nassert(r.ki" ++
    "nd=='tool' and r.args.source=='native schema' and r.args.variants[1].r" ++
    "equired[1]=='path', r.text)\nassert(contract('check').kind=='helper' an" ++
    "d contract('check').args.source=='tools.check schema')\nlocal tf = tabl" ++
    "e.concat(contract('tests').args.variants[1].fields, ', ')\nlocal ok, wh" ++
    "y = pcall(tests, {verbose=true})\nassert(not ok and string.find(why, 'f" ++
    "ields: '..tf, 1, true), why)\nassert(#contract('decision').args.variant" ++
    "s==2)\nlocal db = contract('db').args.variants[1]\nassert(db.required==n" ++
    "il or db.required==json.null, 'db: its required list is an expression:" ++
    " unknown')\nassert(contract('scout').returns[2].required[1]=='queries' " ++
    "and not contract('scout').returns[2].unknown and contract('lessons').a" ++
    "rgs.lenient)\nassert(contract('wait_mail').returns[1].unknown)\nassert(n" ++
    "ot pcall(contract, 'no_such_tool'))\nassert(signature('tools.read'):fin" ++
    "d('contract(\"tools.read\")', 1, true) and signature('tests'):find('cont" ++
    "ract(\"tests\")', 1, true))\n-- the library root form: in the path tools'" ++
    " signatures only\nfor _, n in ipairs({'read', 'tools.grep', 'find', 'ls" ++
    "', 'scout'}) do assert(signature(n):find('NAME:REL', 1, true), n) end\n" ++
    "assert(not signature('edit'):find('NAME:REL', 1, true))\n-- the native " ++
    "namespace names the tool, never the helper of the same name\nlocal nc =" ++
    " contract('tools.check')\nassert(nc.kind=='tool' and nc.args.source=='n" ++
    "ative schema' and nc.returns[1].shape=='string' and nc.returns[2].requ" ++
    "ired[1]=='text', nc.text)\nassert(contract('check').returns[1].shape=='" ++
    "values')\ntext(tostring(contract('read')))";

// reference: src/agent_core/contract_test.odin:147
test "reference contracts: live native tool results" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/a.odin", "package a\n\nparse_args :: proc() {}\n\n" ++
        "main :: proc() { parse_args() }\n");
    const initialized = project.harness.run(
        project.memory.allocator(),
        .bash,
        "{\"command\":\"git init -q && git add -A && " ++
            "git -c user.name=test -c user.email=test@example.com commit -qm base\"}",
        false,
        &project.stop,
        .script,
    );
    try testing.expect(!initialized.failed);
    try project.write("src/a.odin", "package a\n\nparse_args :: proc() { x := 1 }\n\n" ++
        "main :: proc() { parse_args() }\n");
    const arena = project.memory.allocator();
    var git_env: std.process.Environ.Map = .init(arena);
    defer git_env.deinit();
    try git_env.put("HOME", try project.fixture.dir.realPathFileAlloc(testing.io, "home", arena));
    try git_env.put("PATH", "/opt/homebrew/bin:/usr/bin:/bin");
    try project.start();
    defer project.session.deinit();
    project.session.codemode.env = git_env;
    const code = CONTRACT_ASSERTIONS ++ NATIVE_CONTRACT_SCRIPT;
    const result = try project.run("contract", code, false);
    try reference_success(result, "read returns lines (structured=true without");
}

// reference: src/agent_core/contract_test.odin:228
test "reference contracts: live planner and test reports" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n" ++
        "@(test)\ntest_one :: proc(t: ^testing.T) {\n\tx := 1\n" ++
        "\ttesting.expect_value(t, x, 2)\n}\n");
    const failed = "FAIL pk (1s)\n[ERROR] --- [d] [p_test.odin:8:test_one()] want 2, got 1\n\n" ++
        "Finished 2 tests in 1ms. 1 test failed.\n - pk.test_one\twant 2, got 1\n";
    const arena = project.memory.allocator();
    const config = try std.json.Stringify.valueAlloc(arena, .{
        .runners = .{.{
            .id = "tests",
            .run = .{ "/bin/sh", "-c", "printf '%s' \"$1\"; exit 1", "tests", failed, "{args}" },
            .format = "odin",
            .dirs = .{"src/{arg}"},
        }},
    }, .{});
    try project.write(".ymir/checks.json", config);
    const root = try project.fixture.dir.realPathFileAlloc(testing.io, "repo", arena);
    var coordination: Coordination = undefined;
    try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
        .project_db = try arena.printSentinel("{s}/.ymir/project.db", .{root}, 0),
        .planner_db = try arena.printSentinel("{s}/planner.db", .{root}, 0),
        .caller = .{ .id = "sup:s_contract", .session = "s_contract", .cwd = root, .role = .main },
    });
    defer coordination.deinit();
    try project.start_with(.{ .session = "s_contract" }, null, &coordination);
    defer project.session.deinit();
    const code = CONTRACT_ASSERTIONS ++ PLANNER_CONTRACT_SCRIPT;
    const result = try project.run("contract", code, false);
    try reference_success(result, "conforms");
}
// reference: src/agent_core/guide_test.odin:680
test "ledger tools: default revert without a revert bit" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.txt", "one\n");
    try project.start();
    defer project.session.deinit();
    try testing.expect(!outcome_pieces.DEFAULT.contains(.revert));
    try testing.expect(outcome_pieces.revert_on(outcome_pieces.DEFAULT));
    const code = "local e = tools.edit({path='a.txt', oldText='one', newText='two'}, " ++
        "{structured=true}); e:revert(); local m = mark{}; " ++
        "tools.edit{path='a.txt', oldText='one', newText='three'}; revert(m)";
    const result = try project.run("c1", code, false);
    errdefer std.debug.print("Revert result: {s}\n", .{result.text});
    try testing.expectEqualStrings("one\n", try project.read("a.txt"));
    const without = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    try testing.expect(!outcome_pieces.revert_on(without));
}

fn ledger_lua_coordination(
    project: *ReferenceProject,
    coordination: *Coordination,
    role: @import("../workers/tools.zig").Role,
    id: []const u8,
    session: []const u8,
) !void {
    const arena = project.memory.allocator();
    const root = project.harness.context.root;
    try coordination.open(testing.allocator, testing.io, project.clock.clock(), .{
        .project_db = try arena.printSentinel("{s}/project.db", .{root}, 0),
        .planner_db = try arena.printSentinel("{s}/planner.db", .{root}, 0),
        .ymir_db = try arena.printSentinel("{s}/ymir.db", .{root}, 0),
        .caller = .{ .id = id, .session = session, .cwd = root, .role = role },
    });
}

// reference: src/agent_core/lua_owner_test.odin:147
test "ledger Lua owner: decisions returns the direct call text" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    var coordination: Coordination = undefined;
    try ledger_lua_coordination(&project, &coordination, .main, "sup:s1", "s1");
    defer coordination.deinit();
    try project.start_with(.{ .session = "s1" }, null, &coordination);
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const want = try coordination.coordinator.call(arena, .decisions, "{\"query\":\"db\"}");
    try testing.expect(!want.failed);
    const script = "return tools.decisions{query=\"db\"}";
    // Compare the script's result without the agent's workspace trace footer.
    const got = try codemode_module.run(
        testing.allocator,
        arena,
        project.session.codemode.catalog,
        script,
        .{ .stop = &project.stop, .coordination = coordination.helpers() },
    );
    try testing.expect(!got.failed);
    try testing.expectEqualStrings(want.text, got.text);
}

const ledger_ask_script = "return tools.ask_user{questions={{question=\"Which db?\"," ++
    "options={{label=\"SQLite\",recommended=true},{label=\"Postgres\"}}}}}";

const LedgerAsk = struct {
    const Mode = enum { immediate, delayed, stop };

    fn run_script(
        session: *SessionCatalog,
        arena: Allocator,
        stop: *std.atomic.Value(bool),
        done: *Io.Event,
    ) Allocator.Error!catalog_module.Result {
        defer done.set(testing.io);
        return codemode_module.run(
            testing.allocator,
            arena,
            session.codemode.catalog,
            ledger_ask_script,
            .{
                .stop = stop,
                .io = testing.io,
                .timeout_ms = 3000,
                .coordination = session.codemode.coordination,
            },
        );
    }

    fn run(mode: Mode) !void {
        const io = testing.io;
        var project: ReferenceProject = undefined;
        try project.init(.auto);
        defer project.deinit();
        var coordination: Coordination = undefined;
        try ledger_lua_coordination(&project, &coordination, .main, "sup:s1", "s1");
        defer coordination.deinit();
        var card: ask_card.Card = .init(testing.allocator, io);
        defer card.deinit();
        coordination.ask_card = &card;
        try project.start_with(.{ .session = "s1" }, null, &coordination);
        defer project.session.deinit();
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = project.memory.allocator();
        var done: Io.Event = .unset;
        var job = try io.concurrent(run_script, .{
            &project.session, memory.allocator(), &project.stop, &done,
        });
        defer _ = job.cancel(io) catch |err| std.log.debug("ask script: {t}", .{err});
        defer project.stop.store(true, .release);
        const publish_wait_ms_max = 30_000;
        const posted = for (0..publish_wait_ms_max) |_| {
            if (try card.take_posted(arena)) |posted| break posted;
            if (done.isSet()) break null;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else null;
        try testing.expect(posted != null);
        if (mode == .stop) {
            project.stop.store(true, .release);
            try done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        } else {
            if (mode == .delayed) try io.sleep(.fromMilliseconds(3500), .awake);
            try card.resolve("{\"answers\":[{\"picked\":[0]}]}");
        }
        const result = try job.await(io);
        errdefer std.debug.print("ask script output:\n{s}\n", .{result.text});
        if (mode == .stop) {
            try testing.expect(std.mem.find(u8, result.text, "The user answered:") == null);
        } else {
            try testing.expect(!result.failed);
            try testing.expect(std.mem.find(u8, result.text, "The user answered:") != null);
            try testing.expect(std.mem.find(u8, result.text, "SQLite") != null);
        }
    }
};

// reference: src/agent_core/lua_owner_test.odin:159
test "ledger Lua owner: ask answers before and after the script deadline" {
    try LedgerAsk.run(.immediate);
    try LedgerAsk.run(.delayed);
}

// reference: src/agent_core/lua_owner_test.odin:182
test "ledger Lua owner: stop ends an open ask without an answer" {
    try LedgerAsk.run(.stop);
}

pub fn ledger_schema(schemas: []const types.ToolSchema, name: []const u8) !types.ToolSchema {
    for (schemas) |schema| if (std.mem.eql(u8, schema.name, name)) return schema;
    return error.MissingToolSchema;
}

// reference: src/agent_core/tool_catalog_test.odin:371
test "ledger tools: worker provider catalog in codemode-only mode" {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.start_with_session("yw_x");
    defer project.session.deinit();
    try project.session.describe(.{ .form = .worker });
    const full = project.session.tools().schemas();
    const only = native_agent.schemas_for(full, .codemode);
    try testing.expectEqual(1, only.len);
    try testing.expectEqualStrings("codemode", only[0].name);
    const off = native_agent.schemas_for(full, .all);
    try testing.expect(off.len > 1);
    const default = native_agent.schemas_for(full, tools_module.Mode.all);
    try testing.expectEqual(off.len, default.len);
    for (default, off) |left, right| try testing.expectEqualStrings(left.name, right.name);
    const arena = project.memory.allocator();
    var without: std.ArrayList(types.ToolSchema) = .empty;
    for (full) |schema| {
        if (!std.mem.eql(u8, schema.name, "codemode")) try without.append(arena, schema);
    }
    try testing.expectEqual(
        native_agent.schemas_for(without.items, .all).len,
        native_agent.schemas_for(without.items, .codemode).len,
    );
    const direct = "Direct calls stay for one isolated operation or a project script; ";
    const on = try arena.dupe(u8, only[0].description);
    try reference_contains(on, direct);
    try testing.expect(prompt.preferred_of(only));
    project.session.set_tools_only(true);
    const filtered = native_agent.schemas_for(project.session.tools().schemas(), .codemode);
    const split = std.mem.cut(u8, on, direct) orelse return error.MissingDirectClause;
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ split[0], split[1] }),
        filtered[0].description,
    );
    try testing.expect(prompt.preferred_of(filtered));
    try testing.expect(!prompt.preferred_of(&.{.{
        .name = "codemode",
        .description = "Run Lua 5.4 code.",
        .schema = "{}",
    }}));
    const refusal = try arena.print(native_agent.CODEMODE_ONLY_REFUSAL, .{ "read", "read" });
    try reference_contains(refusal, "codemode");
    try reference_contains(refusal, "tools.read{");
    const head = "Direct tool calls are off for this model: read did not run.";
    try testing.expect(std.mem.startsWith(u8, refusal, head));
    try testing.expect(std.mem.find(u8, refusal, "YMIR_") == null);
}

const ledger_tooling_none = [_][2][]const u8{
    .{ "a.hs", "main = 1\n" }, .{ "b.hs", "x = 2\n" }, .{ "README.md", "# r\n" },
};
const ledger_tooling_lua = [_][2][]const u8{
    .{ "a.lua", "local x = 1\n" }, .{ "b.lua", "return 2\n" }, .{ "README.md", "# r\n" },
};
fn ledger_git_init(project: *ReferenceProject) !void {
    const arena = project.memory.allocator();
    const args = "{\"command\":\"git init -q && git add -- .\"}";
    const result = project.harness.run(arena, .bash, args, false, &project.stop, .direct);
    errdefer std.debug.print("Git fixture: {s}\n", .{result.text});
    try testing.expect(!result.failed);
}

const ledger_tooling_config =
    \\{"servers":[{"id":"fakels","include":["*.hs"],"command":["/usr/bin/true"]}]}
;

const ledger_tooling_both = [_][2][]const u8{
    .{ "a.hs", "main = 1\n" }, .{ "a.lua", "local x = 1\n" },
};
const ledger_tooling_shell = [_][2][]const u8{
    .{ "a.sh", "echo 1\n" }, .{ "b.sh", "echo 2\n" },
};

fn ledger_tooling_case(
    fixture: []const [2][]const u8,
    server: bool,
    tree_sitter: []const u8,
    lsp_extension: []const u8,
) !void {
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    for (fixture) |file| try project.write(file[0], file[1]);
    try ledger_git_init(&project);
    if (server) try project.write(".ymir/checks.json", ledger_tooling_config);
    const arena = project.memory.allocator();
    try project.start();
    defer project.session.deinit();
    const root = project.harness.context.root;
    const block = try project.session.tooling_block(arena, root);
    try project.session.describe(.{ .form = .main });
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    const system = try ReferenceSystem.read_with_block(&project, block);
    try testing.expect(std.mem.find(u8, system, "Use lsp") == null);
    try reference_contains(system, "Check edited code before builds/tests.");
    const has_tree_sitter = tree_sitter.len != 0;
    const has_lsp = lsp_extension.len != 0;
    const has_block = std.mem.find(u8, system, "<code_tooling>") != null;
    try testing.expectEqual(has_tree_sitter or has_lsp, has_block);
    const tree_line = try arena.print("Tree-sitter covers {s}:", .{tree_sitter});
    const lsp_line = try arena.print("LSP covers {s}:", .{lsp_extension});
    try testing.expectEqual(has_tree_sitter, std.mem.find(u8, system, tree_line) != null);
    try testing.expectEqual(has_lsp, std.mem.find(u8, system, lsp_line) != null);
    try testing.expectEqual(has_tree_sitter, std.mem.find(u8, desc, description.TS_LINE) != null);
    try testing.expectEqual(has_lsp, std.mem.find(u8, desc, description.LSP_LINE) != null);
    try reference_contains(desc, "Scout: text(tools.scout{");
}

// reference: src/agent_core/tooling_test.odin:38
test "ledger tools: tooling without a grammar or server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_none, false, "", "");
}

// reference: src/agent_core/tooling_test.odin:39
test "ledger tools: tooling with a Lua grammar only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_lua, false, ".lua", "");
}

// reference: src/agent_core/tooling_test.odin:40
test "ledger tools: tooling with a Haskell server only" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&.{.{ "a.hs", "main = 1\n" }}, true, "", ".hs");
}

// reference: src/agent_core/tooling_test.odin:41
test "ledger tools: tooling with a Lua grammar and Haskell server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_both, true, ".lua", ".hs");
}

// reference: src/agent_core/tooling_test.odin:28
test "ledger tools: tooling with an outline-free grammar and outside a checkout" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try ledger_tooling_case(&ledger_tooling_shell, false, "", "");
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.fixture.dir.deleteDir(testing.io, ".git");
    try project.start();
    defer project.session.deinit();
    const arena = project.memory.allocator();
    const block = try project.session.tooling_block(arena, project.harness.context.root);
    try project.session.describe(.{ .form = .main });
    const system = try ReferenceSystem.read_with_block(&project, block);
    try testing.expect(std.mem.find(u8, system, "<code_tooling>") == null);
    const desc = (try ledger_schema(project.session.tools().schemas(), "codemode")).description;
    try reference_contains(desc, description.TS_LINE);
    try reference_contains(desc, description.LSP_LINE);
}

fn ledger_language_table(
    project: *ReferenceProject,
    id: []const u8,
    mode: []const u8,
) !languages.Table {
    const arena = project.memory.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const server = .{ .id = id, .command = .{ program, mode } };
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .servers = .{.{ .id = id, .command = server.command, .include = .{"*.fixture"} }},
    }, .{}));
    const layer = try std.json.Stringify.valueAlloc(arena, .{.{
        .id = "fixture",
        .extensions = .{".fixture"},
        .lsp = server,
    }}, .{});
    return languages.merge(arena, &.{layer});
}

// reference: src/agent_core/codemode_navigation_test.odin:114
test "ledger tools: edit moves an LSP definition in the same script" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("input.fixture", "Foo old\n");
    const server_id = "codemode-local-fixture";
    const table = try ledger_language_table(&project, server_id, "ledger_definition");
    try project.start();
    defer project.session.deinit();
    project.session.set_table(&table);
    const code =
        \\local before=tools.lsp{action='definition',path='input.fixture',line=1,column=1}
        \\assert(outcome().outcome=='Found' and outcome().count==1)
        \\assert(string.find(before,'Foo old',1,true))
        \\tools.edit{path='input.fixture',oldText=[=[Foo old
        \\]=],newText=[=[padding
        \\Foo new
        \\]=]}
        \\local after=tools.lsp{action='definition',path='input.fixture',line=2,column=1}
        \\assert(outcome().outcome=='Found' and outcome().count==1)
        \\assert(string.find(after,'input.fixture:2:1: Foo new',1,true),after)
        \\assert(not string.find(after,'Foo old',1,true))
        \\text(after)
    ;
    const result = try project.run("edit-definition", code, true);
    try reference_success(result, "input.fixture:2:1: Foo new");
    try testing.expectEqualStrings("padding\nFoo new\n", try project.read("input.fixture"));
}

// reference: src/agent_core/codemode_navigation_test.odin:59
test "ledger tools: initialize failure hint stays out of caught Lua text" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("input.fixture", "Foo\n");
    const table = try ledger_language_table(&project, "hint-fixture", "ledger_reject");
    try project.start_with_outcome(.empty);
    defer project.session.deinit();
    project.session.client.introduced.store(true, .release);
    project.session.set_table(&table);
    const code =
        \\local ok,e=pcall(tools.lsp,{action='symbols',path='input.fixture'})
        \\local want='lsp: hint-fixture did not start: initialize: fixture failure'
        \\assert(not ok and e==want,tostring(e))
        \\assert(outcome().outcome=='Failed' and outcome().count==0)
        \\tools.write{path='caught.txt',content=e}
        \\text('script finished')
    ;
    const result = try project.run("pcall-lsp", code, false);
    try reference_success(result, "script finished\nSyntax-only fallback:");
    try testing.expectEqual(1, std.mem.count(u8, result.text, "Syntax-only fallback:"));
    try testing.expectEqualStrings(
        "lsp: hint-fixture did not start: initialize: fixture failure",
        try project.read("caught.txt"),
    );
    try testing.expectEqualStrings("launch\n", try project.read("launches"));
    const requests = try project.read("requests");
    try testing.expectEqual(1, std.mem.count(u8, requests, "\"method\":\"initialize\""));
}

// reference: src/agent_core/codemode_navigation_test.odin:257
test "ledger tools: unanswered diagnostics do not give a clean check" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var project: ReferenceProject = undefined;
    try project.init(.auto);
    defer project.deinit();
    try project.write("a.fixture", "x\n");
    try project.write("a.dead", "x\n");
    try project.write("a.fake", "synthetic");
    const arena = project.memory.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const silent = .{
        .id = "silentls",
        .command = .{ program, "ledger_silent" },
        .push_grace_ms = 300,
    };
    const dead = .{ .id = "deadls", .command = .{"/usr/bin/true"} };
    try project.write(".ymir/checks.json", try std.json.Stringify.valueAlloc(arena, .{
        .checks = .{.{
            .id = "evidence-fake",
            .include = .{"*.fake"},
            .run = .{ "/usr/bin/true", "{files}" },
            .per = "file",
        }},
        .servers = .{
            .{
                .id = silent.id,
                .command = silent.command,
                .include = .{"*.fixture"},
                .push_grace_ms = silent.push_grace_ms,
            },
            .{ .id = dead.id, .command = dead.command, .include = .{"*.dead"} },
        },
    }, .{}));
    const layer = try std.json.Stringify.valueAlloc(arena, .{
        .{ .id = "fixture", .extensions = .{".fixture"}, .lsp = silent },
        .{ .id = "dead", .extensions = .{".dead"}, .lsp = dead },
    }, .{});
    const table = try languages.merge(arena, &.{layer});
    try project.start();
    defer project.session.deinit();
    project.session.set_table(&table);
    const direct = project.session.tools().run(arena, .{
        .id = "direct",
        .name = "check",
        .args_json = "{\"paths\":[\"a.fixture\"]}",
    }, &project.stop);
    try reference_contains(direct.text, "lsp silentls: no diagnostics of a.fixture (");
    try reference_contains(direct.text, "; not a clean result)");
    const code =
        \\local function o() return tostring(outcome() and outcome().outcome) end
        \\local function contains(t, s) return string.find(t, s, 1, true) end
        \\local ok,t=check{paths={'a.fixture'}}
        \\assert(not ok and o()~='Clean' and contains(t,'; not a clean result)'), o()..': '..t)
        \\ok,t=check{paths={'a.fake','a.fixture'}}
        \\assert(not ok and o()~='Clean', 'mixed: '..o()..': '..t)
        \\ok,t=check{paths={'a.dead'}}
        \\assert(not ok and o()~='Clean' and contains(t,'lsp deadls: no diagnostics of a.dead'),
        \\  'dead: '..o()..': '..t)
        \\ok,t=check{paths={'a.fake','a.dead'}}
        \\assert(not ok and o()~='Clean', 'mixed dead: '..o()..': '..t)
        \\ok,t=check{paths={'a.fake'}}
        \\assert(ok and o()=='Clean', 'clean: '..o()..': '..t)
        \\text('unanswered-not-clean')
    ;
    try reference_success(try project.run("unanswered-check", code, true), "unanswered-not-clean");
}
