//! A tool row's icon, verb and label, by the tool's name and, for a shell command, by what
//! the command does: `cat f` reads f, `rg x` searches, `ls` lists, `make` builds.
//! reference: src/gui/app_tools.odin:139-443 (tool_icon .. tool_as)

const std = @import("std");
const ymui = @import("ymui");
const timeline_file = @import("ymir_client").timeline;

const Icon = ymui.command.Icon;
const State = timeline_file.State;

/// The bytes of a label made from a tool name; a longer name is cut.
pub const LABEL_BYTES_MAX = 64;

/// The words of a command that `cmd_icon` reads; more are not looked at.
const WORDS_MAX = 16;

/// The `cd dir &&` prefixes that a command may start with; more read as a command.
const CD_MAX = 8;

const ICONS: std.StaticStringMap(Icon) = .initComptime(.{
    .{ "bash", .terminal },                          .{ "read", .eye },
    .{ "edit", .square_pen },                        .{ "write", .file_plus },
    .{ "grep", .search },                            .{ "find", .search },
    .{ "ls", .search },                              .{ "ffgrep", .search },
    .{ "fffind", .search },                          .{ "tool_search", .search },
    .{ "search_context", .search },                  .{ "codemode", .zap },
    .{ "ask_user", .message_circle_question },       .{ "web_fetch", .globe },
    .{ "web_search", .globe },                       .{ "fetch", .globe },
    .{ "compress", .layers },                        .{ "decompress", .layers },
    .{ "acp_status", .layers },                      .{ "acp_cache", .layers },
    .{ "ymir_plan", .list_todo },                    .{ "plan", .list_todo },
    .{ "ymir_msg", .send },                          .{ "msg", .send },
    .{ "ymir_wait", .timer },                        .{ "wait", .timer },
    .{ "ymir_worker", .box },                        .{ "worker", .box },
    .{ "ymir_claim", .lock },                        .{ "claim", .lock },
    .{ "ymir_link", .link },                         .{ "read_link", .link },
    .{ "checkpoint", .history },                     .{ "rewind", .history },
    .{ "check", .circle_check },                     .{ "lsp", .search },
    .{ "ymir_decisions", .message_circle_question }, .{ "decisions", .message_circle_question },
});

/// The Lucide icon of a tool by its name.
/// reference: src/gui/app_tools.odin:139-191 (tool_icon)
pub fn tool_icon(name: []const u8) Icon {
    if (ICONS.get(name)) |icon| return icon;
    if (std.mem.startsWith(u8, name, "acp_delegate") or
        std.mem.startsWith(u8, name, "subagent") or
        std.mem.find(u8, name, "delegate") != null) return .bot;
    if (std.mem.startsWith(u8, name, "todo_")) return .list_todo;
    return .wrench;
}

const LABELS: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "bash", "Ran" },                     .{ "read", "Read" },
    .{ "edit", "Edited" },                  .{ "write", "Wrote" },
    .{ "ffgrep", "Searched" },              .{ "grep", "Searched" },
    .{ "fffind", "Found" },                 .{ "find", "Found" },
    .{ "ls", "Listed" },                    .{ "codemode", "Script" },
    .{ "ask_user", "Asked" },               .{ "acp_delegate", "Delegated" },
    .{ "acp_delegate_wait", "Waited for" }, .{ "acp_delegate_cancel", "Cancelled" },
    .{ "ymir_plan", "Plan" },               .{ "plan", "Plan" },
    .{ "ymir_msg", "Sent to" },             .{ "msg", "Sent to" },
    .{ "ymir_wait", "Waited for" },         .{ "wait", "Waited for" },
    .{ "ymir_worker", "Worker" },           .{ "worker", "Worker" },
    .{ "ymir_claim", "Claimed" },           .{ "claim", "Claimed" },
    .{ "ymir_link", "Read link" },          .{ "read_link", "Read link" },
    .{ "check", "Checked" },                .{ "lsp", "Looked up" },
    .{ "ymir_decisions", "Decisions" },     .{ "decisions", "Decisions" },
});

/// A readable label: known tools by what they did, MCP tools without their `mcp__server__`
/// prefix, snake_case as words with a capital first letter.
/// reference: src/gui/app_tools.odin:194-247 (tool_label)
pub fn tool_label(name: []const u8, buffer: *[LABEL_BYTES_MAX]u8) []const u8 {
    if (LABELS.get(name)) |label| return label;
    var rest = name;
    if (std.mem.startsWith(u8, rest, "mcp__")) {
        rest = rest["mcp__".len..];
        if (std.mem.find(u8, rest, "__")) |k| rest = rest[k + 2 ..];
    }
    if (rest.len == 0) return name;
    const shown = rest[0..@min(rest.len, LABEL_BYTES_MAX)];
    for (shown, buffer[0..shown.len]) |c, *out| out.* = if (c == '_') ' ' else c;
    buffer[0] = std.ascii.toUpper(buffer[0]);
    return buffer[0..shown.len];
}

pub const BashKind = enum { run, read, search, list };

pub const Bash = struct {
    kind: BashKind,
    /// The file a read reads.
    target: []const u8 = "",
};

/// The command after its `cd dir &&` prefixes; null: a `cd` with no `&&` after it.
fn after_cd(command: []const u8) ?[]const u8 {
    var rest = std.mem.trim(u8, command, " \t\r\n");
    for (0..CD_MAX) |_| {
        if (!std.mem.startsWith(u8, rest, "cd ")) return rest;
        const k = std.mem.find(u8, rest, "&&") orelse return null;
        rest = std.mem.trim(u8, rest[k + 2 ..], " \t\r\n");
    }
    return null;
}

/// What a shell command does, read like a tool. Pipes, chains and redirections stay a command.
/// reference: src/gui/app_tools.odin:329-356 (bash_kind)
pub fn bash_kind(command: []const u8) Bash {
    const rest = after_cd(command) orelse return .{ .kind = .run };
    const separators = [_][]const u8{ "|", ";", "&&", "||", ">", "<", "$(", "`", "\n" };
    for (separators) |separator| {
        if (std.mem.find(u8, rest, separator) != null) return .{ .kind = .run };
    }
    var words = std.mem.tokenizeAny(u8, rest, " \t\r");
    const first = words.next() orelse return .{ .kind = .run };
    const second = words.peek() orelse "";
    var last_arg: []const u8 = "";
    var count: u32 = 1;
    while (words.next()) |word| {
        count += 1;
        if (!std.mem.startsWith(u8, word, "-")) last_arg = word;
    }
    const target = std.mem.trim(u8, last_arg, "'\"");
    const Program = enum {
        cat,
        head,
        tail,
        less,
        bat,
        nl,
        sed,
        rg,
        grep,
        ag,
        ack,
        git,
        ls,
        find,
        fd,
        tree,
    };
    const program = std.meta.stringToEnum(Program, first) orelse return .{ .kind = .run };
    switch (program) {
        .cat, .head, .tail, .less, .bat, .nl => {
            if (last_arg.len > 0) return .{ .kind = .read, .target = target };
        },
        .sed => {
            const lines = count > 2 and std.mem.eql(u8, second, "-n");
            if (lines and last_arg.len > 0) return .{ .kind = .read, .target = target };
        },
        .rg, .grep, .ag, .ack => return .{ .kind = .search },
        .git => if (std.mem.eql(u8, second, "grep")) return .{ .kind = .search },
        .ls, .find, .fd, .tree => return .{ .kind = .list },
    }
    return .{ .kind = .run };
}

/// The one-word test runners of the default languages list (`test_commands` with one word).
/// reference: src/languages/languages.json (javascript, python, cpp, php, ruby)
const TEST_RUNNERS: std.StaticStringMap(void) = .initComptime(.{
    .{"vitest"},   .{"jest"},  .{"mocha"},   .{"pytest"}, .{"py.test"},
    .{"unittest"}, .{"ctest"}, .{"phpunit"}, .{"rspec"},
});

/// The toolchain programs of the default languages list (`tools`).
/// reference: src/languages/languages.json (go, rust, javascript, python, zig, odin, swift,
/// csharp, elixir)
const TOOLCHAINS: std.StaticStringMap(void) = .initComptime(.{
    .{"go"},  .{"cargo"}, .{"npm"}, .{"pnpm"}, .{"yarn"}, .{"bun"},   .{"deno"},
    .{"pip"}, .{"pip3"},  .{"uv"},  .{"zig"},  .{"odin"}, .{"swift"}, .{"dotnet"},
    .{"mix"},
});

const PROGRAM_ICONS: std.StaticStringMap(Icon) = .initComptime(.{
    .{ "lldb", .bug },          .{ "gdb", .bug },                  .{ "dlv", .bug },
    .{ "rr", .bug },            .{ "valgrind", .bug },             .{ "strace", .bug },
    .{ "ltrace", .bug },        .{ "dtrace", .bug },               .{ "pdb", .bug },
    .{ "ipdb", .bug },          .{ "debugpy", .bug },              .{ "make", .hammer },
    .{ "cmake", .hammer },      .{ "ninja", .hammer },             .{ "meson", .hammer },
    .{ "bazel", .hammer },      .{ "gradle", .hammer },            .{ "mvn", .hammer },
    .{ "xcodebuild", .hammer }, .{ "git", .git_branch },           .{ "jj", .git_branch },
    .{ "gh", .git_branch },     .{ "docker", .container },         .{ "podman", .container },
    .{ "kubectl", .container }, .{ "docker-compose", .container }, .{ "curl", .globe },
    .{ "wget", .globe },        .{ "http", .globe },               .{ "xh", .globe },
});

/// The icon of what a shell command does, by its first program (after `cd dir &&`, VAR=x,
/// sudo, time, env) and its subcommand; null: a command of another kind.
/// reference: src/gui/app_tools.odin:280-327 (cmd_icon)
pub fn cmd_icon(command: []const u8) ?Icon {
    var rest = after_cd(command) orelse return null;
    for ([_][]const u8{ "&&", "||", "|", ";", "\n" }) |separator| {
        if (std.mem.find(u8, rest, separator)) |k| rest = rest[0..k];
    }
    var buffer: [WORDS_MAX][]const u8 = undefined;
    var count: usize = 0;
    var tokens = std.mem.tokenizeAny(u8, rest, " \t\r");
    while (count < WORDS_MAX) {
        const word = tokens.next() orelse break;
        buffer[count] = word;
        count += 1;
    }
    var words = buffer[0..count];
    while (words.len > 0) {
        const word = words[0];
        const prefix = std.mem.findScalar(u8, word, '=') != null or
            std.mem.eql(u8, word, "sudo") or std.mem.eql(u8, word, "time") or
            std.mem.eql(u8, word, "env");
        if (!prefix) break;
        words = words[1..];
    }
    if (words.len == 0) return null;
    var program = words[0];
    if (std.mem.findScalarLast(u8, program, '/')) |k| program = program[k + 1 ..];
    var sub: []const u8 = if (words.len > 1) words[1] else "";
    // An interpreter that runs a module: the module is the program.
    if (std.mem.eql(u8, sub, "-m") and words.len > 2) {
        program = words[2];
        words = words[2..];
        sub = if (words.len > 1) words[1] else "";
    }
    if (std.mem.eql(u8, sub, "run") and words.len > 2) sub = words[2];
    if (std.mem.startsWith(u8, sub, "--inspect")) return .bug;
    if (TEST_RUNNERS.has(program)) return .flask_conical;
    if (PROGRAM_ICONS.get(program)) |icon| return icon;
    const package_manager = std.mem.eql(u8, program, "brew") or
        std.mem.eql(u8, program, "apt") or std.mem.eql(u8, program, "apt-get");
    if (package_manager or TOOLCHAINS.has(program)) {
        if (std.mem.startsWith(u8, sub, "test")) return .flask_conical;
        if (std.mem.startsWith(u8, sub, "build")) return .hammer;
        const Install = enum { install, add, i, get };
        if (std.meta.stringToEnum(Install, sub) != null) return .package;
    }
    if (std.mem.find(u8, program, "test") != null) return .flask_conical;
    if (std.mem.find(u8, program, "build") != null) return .hammer;
    if (std.mem.find(u8, program, "debug") != null) return .bug;
    return null;
}

/// The tool a row reads as: a bash command that reads, searches or lists reads as read, grep
/// or ls. reference: src/gui/app_tools.odin:422-434 (tool_as)
pub fn tool_as(name: []const u8, command: []const u8) []const u8 {
    if (!std.mem.eql(u8, name, "bash")) return name;
    return switch (bash_kind(command).kind) {
        .read => "read",
        .search => "grep",
        .list => "ls",
        .run => name,
    };
}

/// A tool row's icon: the tool's, but a command that debugs, tests, builds, installs, runs git
/// or docker or fetches a URL shows what it does.
/// reference: src/gui/app_tools.odin:270-276 (tool_row_icon)
pub fn tool_row_icon(name: []const u8, command: []const u8) Icon {
    const shown = tool_as(name, command);
    if (std.mem.eql(u8, shown, "bash")) {
        if (cmd_icon(command)) |icon| return icon;
    }
    return tool_icon(shown);
}

const LIVE_VERBS: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "bash", "Running" },                  .{ "read", "Reading" },
    .{ "edit", "Editing" },                  .{ "write", "Writing" },
    .{ "ffgrep", "Searching" },              .{ "grep", "Searching" },
    .{ "fffind", "Finding" },                .{ "find", "Finding" },
    .{ "ls", "Listing" },                    .{ "codemode", "Running script" },
    .{ "ask_user", "Asking" },               .{ "acp_delegate", "Delegating" },
    .{ "acp_delegate_wait", "Waiting for" },
});

/// The row's verb in the tense of its state: "Running" while it runs, "Ran" after; a failed
/// edit, write or read says so. reference: src/gui/app_tools.odin:359-409 (tool_verb)
pub fn tool_verb(
    name: []const u8,
    command: []const u8,
    state: State,
    buffer: *[LABEL_BYTES_MAX]u8,
) []const u8 {
    const shown = tool_as(name, command);
    if (state == .failed) {
        const Changed = enum { edit, write, read };
        if (std.meta.stringToEnum(Changed, shown)) |changed| return switch (changed) {
            .edit => "Failed to edit",
            .write => "Failed to write",
            .read => "Failed to read",
        };
    }
    const live = state == .running or state == .pending;
    if (live) {
        if (LIVE_VERBS.get(shown)) |verb| return verb;
    }
    return tool_label(shown, buffer);
}

/// A bash result's exit status: the text the agent's bash tool ends a failed command with.
pub const Exit = struct {
    /// The output without the status line.
    body: []const u8,
    code: ?u32,
};

/// Separates the "Command exited with code N" line from a bash output.
/// reference: src/gui/app_tools.odin:73-86 (exit_code)
pub fn exit_code(output: []const u8) Exit {
    const mark = "Command exited with code ";
    const text = std.mem.trimEnd(u8, output, "\n ");
    const k = std.mem.findLast(u8, text, mark) orelse return .{ .body = output, .code = null };
    if (k > 0 and text[k - 1] != '\n') return .{ .body = output, .code = null };
    const digits = text[k + mark.len ..];
    if (digits.len == 0 or digits.len > 4) return .{ .body = output, .code = null };
    var code: u32 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return .{ .body = output, .code = null };
        code = code * 10 + (c - '0');
    }
    return .{ .body = std.mem.trimEnd(u8, text[0..k], "\n"), .code = code };
}

/// The last line a tool printed: a folded running tool shows it under its header.
/// reference: src/gui/app_tools.odin:636-642 (tool_last_line)
pub fn last_line(output: []const u8) []const u8 {
    var text = std.mem.trimEnd(u8, output, " \t\r\n");
    if (std.mem.findScalarLast(u8, text, '\n')) |k| text = text[k + 1 ..];
    return std.mem.trim(u8, text, " \t\r");
}
