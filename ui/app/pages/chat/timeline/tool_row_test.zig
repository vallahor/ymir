//! Tests of the tool rows' icons, verbs and labels.

const std = @import("std");
const tool_row = @import("tool_row.zig");
const timeline_file = @import("ymir_client").timeline;

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// reference: src/gui/app_tools_test.odin:11-26 (test_tool_exit_and_label)
test "tool row: exit code and label" {
    var exit = tool_row.exit_code("a\nb\n\nCommand exited with code 2\n");
    try expectEqualStrings("a\nb", exit.body);
    try expectEqual(2, exit.code.?);
    try expectEqual(null, tool_row.exit_code("all fine\n").code);
    try expectEqual(null, tool_row.exit_code("echo Command exited with code 3").code);
    exit = tool_row.exit_code("Command exited with code 127");
    try expectEqualStrings("", exit.body);
    try expectEqual(127, exit.code.?);
    var buffer: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
    try expectEqualStrings("Ran", tool_row.tool_label("bash", &buffer));
    const delegate = tool_row.tool_label("mcp__agent__delegate_task", &buffer);
    try expectEqualStrings("Delegate task", delegate);
    try expectEqualStrings("Lsp diagnostics", tool_row.tool_label("lsp_diagnostics", &buffer));
    try expectEqualStrings("Subagent", tool_row.tool_label("ymir_subagent", &buffer));
    try expectEqualStrings("Subagent", tool_row.tool_label("subagent", &buffer));
    try expectEqualStrings("Subagent", tool_row.tool_label("ymir_subagent", &buffer));
    try expectEqualStrings("Subagent", tool_row.tool_label("subagent", &buffer));
    try expectEqual(.bot, tool_row.tool_icon("acp_delegate_wait"));
}

// reference: src/gui/app_tools_test.odin:33-59 (test_cmd_icon)
test "tool row: a command shows what it does" {
    const Case = struct { command: []const u8, icon: @import("titan").command.Icon };
    const cases = [_]Case{
        .{ .command = "lldb ./build/ymir", .icon = .bug },
        .{ .command = "cd src && python3 -m pdb x.py", .icon = .bug },
        .{ .command = "go test ./...", .icon = .flask_conical },
        .{ .command = "cd ~/p && ./test.sh agent 2>&1 | tail", .icon = .flask_conical },
        .{ .command = "npm run test", .icon = .flask_conical },
        .{ .command = "RUST_LOG=1 cargo build --release", .icon = .hammer },
        .{ .command = "./build.sh && ./test.sh", .icon = .hammer },
        .{ .command = "git diff --stat", .icon = .git_branch },
        .{ .command = "sudo brew install fd", .icon = .package },
        .{ .command = "docker ps", .icon = .container },
    };
    for (cases) |case| try expectEqual(case.icon, tool_row.cmd_icon(case.command).?);
    try expectEqual(null, tool_row.cmd_icon("echo hi"));
    try expectEqual(.terminal, tool_row.tool_row_icon("bash", "echo hi"));
}

// reference: src/gui/app_tools_test.odin:61-78 (test_bash_reads_like_a_tool)
test "tool row: a shell read reads like a tool" {
    const read = tool_row.bash_kind("cd src && sed -n 10,20p 'app.odin'");
    try expectEqual(.read, read.kind);
    try expectEqualStrings("app.odin", read.target);
    try expectEqual(.search, tool_row.bash_kind("rg -n foo src").kind);
    try expectEqual(.list, tool_row.bash_kind("ls -la").kind);
    // A pipeline stays a command.
    try expectEqual(.run, tool_row.bash_kind("cat a | wc -l").kind);
    var buffer: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
    const reading = tool_row.tool_verb("bash", "cat README.md", .running, &buffer);
    try expectEqualStrings("Reading", reading);
    const read_done = tool_row.tool_verb("bash", "cat README.md", .completed, &buffer);
    try expectEqualStrings("Read", read_done);
    try expectEqualStrings("Ran", tool_row.tool_verb("bash", "make test", .completed, &buffer));
}

// no reference test: git grep -n 'tool_last_line' a0301b53d -- 'src/gui/*test*' (none)
test "tool row: the last output line" {
    try expectEqualStrings("step 3", tool_row.last_line("step 1\nstep 2\n  step 3 \r\n\n"));
    try expectEqualStrings("", tool_row.last_line(" \n"));
    var buf: [64]u8 = undefined;
    try expectEqualStrings("done", tool_row.strip_ansi_line("\x1b[32mdone\x1b[0m", &buf));
    try expectEqualStrings("100%", tool_row.strip_ansi_line("50%\r100%", &buf));
}

// reference: src/gui/app_tools.odin:359-451 (tool_verb, subagent_name, tool_subagent_link)
test "tool row: server tool_verb, delegate refs, subagent names and links" {
    var buf: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
    try expectEqualStrings(
        "Asked",
        tool_row.tool_verb_with_server("msg", "", .completed, "Asked", &buf),
    );
    try expectEqualStrings(
        "Asking",
        tool_row.tool_verb_with_server("msg", "", .running, "Asked", &buf),
    );
    try expectEqualStrings(
        "Waiting for",
        tool_row.tool_verb_with_server("ymir_wait", "", .running, "Waited for", &buf),
    );
    try expectEqualStrings(
        "Checking",
        tool_row.tool_verb_with_server("check", "", .running, "Checked", &buf),
    );
    try expectEqualStrings(
        "Failed to edit",
        tool_row.tool_verb_with_server("edit", "", .failed, "Edited", &buf),
    );
    try std.testing.expect(tool_row.is_delegate_ref("acp_delegate_wait"));
    try std.testing.expect(tool_row.is_delegate_ref("acp_delegate_cancel"));
    try std.testing.expect(!tool_row.is_delegate_ref("acp_delegate"));
    var name_buf: [64]u8 = undefined;
    try expectEqualStrings(
        "lexer: Run tests",
        tool_row.subagent_name("lexer", "Run tests", &name_buf),
    );
    try expectEqualStrings("Run tests", tool_row.subagent_name("", "Run tests", &name_buf));
    try expectEqualStrings(
        "lexer",
        tool_row.subagent_link_name("msg", "run_1", "lexer · check logs"),
    );
    try expectEqualStrings(
        "",
        tool_row.subagent_link_name("acp_delegate", "run_1", "lexer · check logs"),
    );
    try expectEqualStrings("", tool_row.subagent_link_name("msg", "", "lexer · check logs"));
}

// reference: src/gui/app_tools.odin:603-633 (tool_clock, tool_silent, quiet_since_start)
test "tool row: live and completed clock and silence warning" {
    var cbuf: [tool_row.CLOCK_BYTES_MAX]u8 = undefined;
    const live = tool_row.tool_clock(.running, 10_000, 0, null, 0, 22_350, &cbuf);
    try expectEqualStrings("0:12", live.text);
    try expectEqual(@as(?u64, 650), live.next_tick_ms);
    const done = tool_row.tool_clock(.completed, 10_000, 75_000, 65_000, 0, 90_000, &cbuf);
    try expectEqualStrings("1:05", done.text);
    try expectEqual(@as(?u64, null), done.next_tick_ms);
    const ended = tool_row.tool_clock(.completed, 10_000, 15_000, null, 0, 90_000, &cbuf);
    try expectEqualStrings("0:05", ended.text);
    try std.testing.expect(tool_row.quiet_since_start(10_000, 10_500));
    try std.testing.expect(!tool_row.quiet_since_start(10_000, 15_000));
    var sbuf: [64]u8 = undefined;
    try expectEqualStrings(
        "",
        tool_row.tool_silent("bash", .running, 10_000, 120_000, false, &sbuf),
    );
    try expectEqualStrings(
        "No output for 2:00",
        tool_row.tool_silent("bash", .running, 10_000, 130_000, false, &sbuf),
    );
    // The text beside the clock is i18n.odin:819 (tool_silent_all), not "No output".
    try expectEqualStrings(
        "No output yet",
        tool_row.tool_silent("bash", .running, 10_000, 130_000, true, &sbuf),
    );
    try expectEqualStrings(
        "",
        tool_row.tool_silent("ask_user", .running, 10_000, 300_000, false, &sbuf),
    );
    try expectEqualStrings(
        "",
        tool_row.tool_silent("acp_delegate_wait", .running, 10_000, 300_000, false, &sbuf),
    );
}

// reference: src/gui/app_tool_groups_test.odin:164-181 (test_working_line: the silence part)
test "tool row: a quiet running tool says how long, or no output yet beside its clock" {
    var sbuf: [64]u8 = undefined;
    const heard: i64 = 1_000_000;
    const silent_ms = tool_row.SILENT_MS;
    try expectEqualStrings(
        "",
        tool_row.tool_silent("bash", .running, heard, heard + silent_ms - 1, false, &sbuf),
    );
    try expectEqualStrings(
        "No output for 3:12",
        tool_row.tool_silent("bash", .running, heard, heard + 192_000, false, &sbuf),
    );
    // Silent since it started: beside the run's clock only that, not the same time twice.
    try std.testing.expect(tool_row.quiet_since_start(1_000_000, heard));
    try expectEqualStrings(
        "No output yet",
        tool_row.tool_silent("bash", .running, heard, heard + 192_000, true, &sbuf),
    );
    try std.testing.expect(!tool_row.quiet_since_start(900_000, heard));
    try expectEqualStrings(
        "No output for 3:12",
        tool_row.tool_silent("bash", .running, heard, heard + 192_000, false, &sbuf),
    );
    try expectEqualStrings(
        "",
        tool_row.tool_silent("acp_delegate_wait", .running, heard, heard + 192_000, false, &sbuf),
    );
    try expectEqualStrings(
        "",
        tool_row.tool_silent("bash", .completed, heard, heard + 192_000, false, &sbuf),
    );
}

// reference: src/gui/app_tool_groups_test.odin:61-90 (test_tool_group_summary: the counts)
test "tool row: a group summary counts each read and edited file once" {
    var s: tool_row.GroupSummary = .{};
    const items = [_]struct { []const u8, []const u8, bool }{
        .{ "bash", "make", false },   .{ "bash", "cat a.go", false },
        .{ "read", "a.go", false },   .{ "read", "b.go", false },
        .{ "bash", "rg foo", false }, .{ "ffgrep", "", false },
        .{ "ls", "", false },         .{ "edit", "a.go", false },
        .{ "write", "c.go", false },  .{ "edit", "a.go", true },
        .{ "codemode", "", false },
    };
    for (items) |item| s.add(item[0], item[1], item[2]);
    // "Explored 2 files, 2 searches, 1 directory, ran 1 command, 1 other tool, edited 2 files"
    try expectEqual(2, s.read.count);
    try expectEqual(2, s.searches);
    try expectEqual(1, s.dirs);
    try expectEqual(1, s.cmds);
    try expectEqual(1, s.others);
    try expectEqual(2, s.files());
    try expectEqual(3, s.edits);
    try expectEqual(1, s.failed);
    var twice: tool_row.GroupSummary = .{};
    twice.add("edit", "x", false);
    twice.add("edit", "x", false);
    // "Edited 1 file"
    try expectEqual(1, twice.files());
    try expectEqual(0, twice.failed);
}

// reference: src/gui/app_tools.odin:50-136 (tool_outs_find, tool_out, tool_plain)
test "tool row: parse_ansi_plain, ToolOuts cache, and LuaDisplayCache" {
    const gpa = std.testing.allocator;
    var parsed = try tool_row.parse_ansi_plain(
        gpa,
        "bash",
        "\x1b[1;31merr\x1b[0m\t\x1b[2;38;2;10;20;30mrgb\x1b[0m\nCommand exited with code 2\n",
    );
    defer parsed.deinit(gpa);
    try expectEqualStrings("err    rgb", parsed.plain);
    try expectEqual(@as(?u32, 2), parsed.exit);
    try expectEqual(@as(usize, 2), parsed.spans.len);
    try expectEqual(@as(u32, 0), parsed.spans[0].start);
    try expectEqual(@as(u32, 3), parsed.spans[0].end);
    try std.testing.expect(parsed.spans[0].bold);
    try expectEqual(@as(u32, 7), parsed.spans[1].start);
    try expectEqual(@as(u32, 10), parsed.spans[1].end);
    try std.testing.expect(parsed.spans[1].dim);
    try expectEqual(@as(u8, 10), parsed.spans[1].fg.r);

    var outs: tool_row.ToolOuts = .{};
    defer outs.deinit(gpa);
    try std.testing.expect(outs.find(0) == null);
    const o1 = try outs.get_or_prepare(gpa, 0, "bash", "\x1b[32mok\x1b[0m\n", true, null);
    try expectEqualStrings("ok", o1.output.plain);
    try std.testing.expect(outs.find(0) != null);

    var lua_cache: tool_row.LuaDisplayCache = .{};
    defer lua_cache.deinit(gpa);
    const cached = (try lua_cache.lookup_or_put(gpa, "local x = 1", "x=1")).?;
    try expectEqualStrings("x=1", cached);
}

test "tool row: ToolOuts evicts only the least recently used entry" {
    const gpa = std.testing.allocator;
    var outs: tool_row.ToolOuts = .{};
    defer outs.deinit(gpa);

    for (0..tool_row.TOOL_OUT_CACHE_MAX) |i| {
        _ = try outs.get_or_prepare(gpa, @intCast(i), "bash", "a\tb\n", true, null);
    }
    // Touch row 0 so row 1 becomes the least recently used entry.
    _ = try outs.get_or_prepare(gpa, 0, "bash", "a\tb\n", true, null);
    _ = try outs.get_or_prepare(
        gpa,
        tool_row.TOOL_OUT_CACHE_MAX,
        "bash",
        "x\ty\n",
        true,
        null,
    );
    try expectEqual(@as(usize, tool_row.TOOL_OUT_CACHE_MAX), outs.entries.count());
    try std.testing.expect(outs.find(0) != null);
    try std.testing.expect(outs.find(1) == null);
    try std.testing.expect(outs.find(tool_row.TOOL_OUT_CACHE_MAX) != null);
}

/// A finished script with `code`, `output` and the JSON text of its arguments.
fn script_row(code: []const u8, output: []const u8, args: []const u8) timeline_file.RowView {
    return .{
        .index = 0,
        .id = "t",
        .turn = "",
        .kind = .tool_call,
        .state = .completed,
        .title = "codemode",
        .body = output,
        .extra = args,
        .block = "",
        .subject = code,
        .patch = "",
        .detail = .{ .tool = .{ .verb = .codemode } },
        .body_code = &.{},
        .block_code = &.{},
        .patch_code = &.{},
    };
}

/// Longer than the two parts of an output that a summary reads.
const LONG_TEXT: []const u8 = &@as([20 * 1024]u8, @splat('x'));

test "script summary: the text of the model, else the receipts, else the calls in the code" {
    const Case = struct {
        code: []const u8,
        output: []const u8 = "",
        args: []const u8 = "{}",
        state: timeline_file.State = .completed,
        has_calls: bool = false,
        want: []const u8,
    };
    const net = "net: 2 files +14 -3: a.zig +10 -3, b.zig +4 -0";
    const cases = [_]Case{
        .{
            .code = "edit{}",
            .output = net,
            .args = "{\"code\":\"edit{}\",\"toolSummary\":\"Rename \\\"a\\\"\\nmore\"}",
            .want = "Rename \"a\"",
        },
        // The key in the text of the code is not the key of the arguments.
        .{
            .code = "x()",
            .args = "{\"code\":\"x{\\\"toolSummary\\\":\\\"no\\\"}\"}",
            .want = "known",
        },
        .{
            .code = "edit{path=p}",
            .output = net,
            .has_calls = true,
            .want = "Edit 2 files (+14 -3)",
        },
        .{
            .code = "write{path=p}",
            .output = "net: 1 file +1 -0: a.zig created",
            .want = "Edit 1 file (+1 -0)",
        },
        .{
            .code = "edit{path=p}",
            .output = "net: no file changed",
            .want = "Edit (no file changed)",
        },
        // The receipt says that no edit took effect: the calls say what failed.
        .{
            .code = "edit{path=p}",
            .output = "net: no file changed",
            .has_calls = true,
            .want = "known",
        },
        .{ .code = "local c = check{}\nreturn c", .output = "ok: true", .want = "Check ok" },
        .{ .code = "return tests{}", .output = "ok: false\nfailed: 2", .want = "Tests failed" },
        .{ .code = "return tests{}", .output = "12 passed", .want = "Tests" },
        .{
            .code = "edit{path=p}\ncheck{}\ntests{}",
            .output = "check_ok: true\nexit 0\n" ++ net,
            .has_calls = true,
            .want = "Edit 2 files (+14 -3) · Check and tests ok",
        },
        // One failure decides, also when a later check passes.
        .{ .code = "check{}", .output = "exit 1\nok: true", .want = "Check failed" },
        .{
            .code = "local a = read{path=p}",
            .output = "[script error]\nline 1: no a",
            .state = .failed,
            .want = "Read · Script error",
        },
        // The failure of a command, or of a nested value, is not the failure of the check.
        .{
            .code = "check{}\nrun{cmd=c}",
            .output = "exit 1\ncheck_ok: true",
            .want = "Run · Check ok",
        },
        .{ .code = "check{}\nrun{cmd=c}", .output = "ok: false", .want = "Run · Check" },
        .{ .code = "check{}", .output = "row:\n  ok: false\nok: true", .want = "Check ok" },
        // The summary reads the two ends of a long output, and does not guess the part between.
        .{ .code = "check{}", .output = "ok: true\n" ++ LONG_TEXT, .want = "Check" },
        .{ .code = "check{}", .output = LONG_TEXT ++ "\nok: false", .want = "Check failed" },
        .{ .code = "edit{}", .output = LONG_TEXT ++ "\n" ++ net, .want = "Edit 2 files (+14 -3)" },
        .{
            .code = "x()",
            .args = "{\"code\":\"" ++ LONG_TEXT ++ "\",\"toolSummary\":\"Last\"}",
            .want = "Last",
        },
        // A name in a string, in a comment, of a field or of a new function is no call.
        .{
            .code = "-- read{}\nlocal s = \"edit{}\"\nx.run()\nfunction git() end\ngrep{pattern=s}",
            .want = "Search",
        },
        .{ .code = "read{path=p}", .output = "one", .has_calls = true, .want = "known" },
        .{ .code = "local a = 1", .want = "known" },
        .{ .code = "check{}", .output = "ok: true", .state = .running, .want = "Check" },
    };
    for (cases) |case| {
        var row = script_row(case.code, case.output, case.args);
        row.state = case.state;
        var line: tool_row.FactLine = .{};
        const summary = tool_row.script_summary(row, "known", case.has_calls, &line);
        try expectEqualStrings(case.want, summary);
    }
}

test "script facts: files with their counts, commands with their status, returned fields" {
    const output = "ok: true\nrows[2]{a,b}:\n  1,2\n=== log ===\nx: 1";
    var script = script_row("", output, "{}");
    var facts: tool_row.ScriptFacts = .init(script);
    var call = script_row("a.zig", "", "{}");
    call.detail = .{ .tool = .{ .verb = .read } };
    facts.add(call);
    call.detail = .{ .tool = .{ .verb = .edit } };
    call.patch = "@@ -1 +1,2 @@\n-one\n+two\n+three\n";
    facts.add(call);
    call = script_row("make\nmore", "boom\nCommand exited with code 2", "{}");
    call.detail = .{ .tool = .{ .verb = .bash } };
    call.state = .failed;
    facts.add(call);
    call = script_row("", "", "{}");
    call.detail = .{ .tool = .{ .verb = .other } };
    call.title = "tests";
    facts.add(call);
    try expectEqualStrings("Read a.zig · Edited a.zig +2 -1", facts.files.text());
    try expectEqualStrings("make (exit 2) · Tests (ok)", facts.commands.text());
    try expectEqualStrings("ok: true · rows · log", facts.returned.text());

    // The patch of the script has the edits of its calls: they do not count twice.
    script.patch = "=a.zig\n@@ -1 +1 @@\n-one\n+two\n=b.zig\n@@ -0,0 +1 @@\n+x";
    facts = .init(script);
    call.detail = .{ .tool = .{ .verb = .edit } };
    call.subject = "a.zig";
    facts.add(call);
    try expectEqualStrings("Edited a.zig +1 -1 · Edited b.zig +1 -0", facts.files.text());

    // The receipt decides: a completed edit that left no change is no edited file. A call that
    // did not complete says so, with a receipt and without one.
    for ([_][]const u8{ "net: no file changed", "" }) |receipt| {
        facts = .init(script_row("", receipt, "{}"));
        call = script_row("a.zig", "", "{}");
        call.detail = .{ .tool = .{ .verb = .edit } };
        if (receipt.len > 0) facts.add(call);
        call.state = .failed;
        facts.add(call);
        call.detail = .{ .tool = .{ .verb = .read } };
        facts.add(call);
        call.state = .running;
        facts.add(call);
        const want = "Edit a.zig (failed) · Read a.zig (failed) · Read a.zig (running)";
        try expectEqualStrings(want, facts.files.text());
    }

    // A check that completes can say that it failed.
    facts = .init(script_row("", "", "{}"));
    call = script_row("", "ok: false\nfailed: 2", "{}");
    call.detail = .{ .tool = .{ .verb = .other } };
    call.title = "tests";
    facts.add(call);
    try expectEqualStrings("Tests (failed)", facts.commands.text());

    // At the limit of the patch text a file shows without counts, and the line says it is cut.
    script = script_row("", "", "{}");
    script.patch = "=a.zig\n@@ -1 +1 @@\n-one\n+two\n=b.zig\n@@ -0,0 +1 @@\n+x\n+" ++ LONG_TEXT;
    facts = .init(script);
    try expectEqualStrings("Edited a.zig +1 -1 · Edited b.zig · …", facts.files.text());
    facts = .init(script_row("", "", "{}"));
    call = script_row("a.zig", "", "{}");
    call.detail = .{ .tool = .{ .verb = .edit } };
    call.patch = "@@ -0,0 +1 @@\n+" ++ LONG_TEXT;
    facts.add(call);
    try expectEqualStrings("Edited a.zig", facts.files.text());

    // A line that is full ends with a mark, not in the middle of a part.
    call = script_row("a_path_of_some_length.zig", "", "{}");
    call.detail = .{ .tool = .{ .verb = .read } };
    for (0..40) |_| facts.add(call);
    try std.testing.expect(std.mem.endsWith(u8, facts.files.text(), ".zig · …"));
}
