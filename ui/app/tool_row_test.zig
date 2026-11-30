//! Tests of the tool rows' icons, verbs and labels.

const std = @import("std");
const tool_row = @import("tool_row.zig");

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
    try expectEqual(.bot, tool_row.tool_icon("acp_delegate_wait"));
}

// reference: src/gui/app_tools_test.odin:33-59 (test_cmd_icon)
test "tool row: a command shows what it does" {
    const Case = struct { command: []const u8, icon: @import("ymui").command.Icon };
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
}
