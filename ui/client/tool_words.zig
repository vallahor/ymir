//! The words of a tool call, one set for both clients: its label, its verb in the tense of its
//! state, what a shell command does (`cat f` reads f, `rg x` searches), and one plain line of
//! terminal output.
//! reference: src/gui/app_tools.odin:194-443 (tool_label .. tool_as)

const std = @import("std");
const State = @import("timeline.zig").State;

/// The bytes of a label made from a tool name; a longer name is cut.
pub const LABEL_BYTES_MAX = 64;

/// The `cd dir &&` prefixes that a command may start with; more read as a command.
const CD_MAX = 8;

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
    .{ "ymir_subagent", "Subagent" },       .{ "subagent", "Subagent" },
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
pub fn after_cd(command: []const u8) ?[]const u8 {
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

const LIVE_VERBS: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "bash", "Running" },                  .{ "read", "Reading" },
    .{ "edit", "Editing" },                  .{ "write", "Writing" },
    .{ "ffgrep", "Searching" },              .{ "grep", "Searching" },
    .{ "fffind", "Finding" },                .{ "find", "Finding" },
    .{ "ls", "Listing" },                    .{ "codemode", "Running script" },
    .{ "ask_user", "Asking" },               .{ "acp_delegate", "Delegating" },
    .{ "acp_delegate_wait", "Waiting for" }, .{ "ymir_wait", "Waiting for" },
    .{ "wait", "Waiting for" },              .{ "ymir_msg", "Sending to" },
    .{ "msg", "Sending to" },                .{ "check", "Checking" },
});

/// The row's verb in the tense of its state: "Running" while it runs, "Ran" after; a failed
/// edit, write or read says so. reference: src/gui/app_tools.odin:359-409 (tool_verb)
pub fn tool_verb(
    name: []const u8,
    command: []const u8,
    state: State,
    buffer: *[LABEL_BYTES_MAX]u8,
) []const u8 {
    return tool_verb_with_server(name, command, state, "", buffer);
}

/// The row's verb, honoring a server-supplied `tool_verb` for Ymir's own tools while keeping
/// failed-file and live tense overrides. reference: src/gui/app_tools.odin:359-409 (tool_verb)
pub fn tool_verb_with_server(
    name: []const u8,
    command: []const u8,
    state: State,
    server_verb: []const u8,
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
    if (server_verb.len > 0) {
        if (live) {
            const YmirTool = enum { ymir_wait, wait, ymir_msg, msg, check };
            if (std.meta.stringToEnum(YmirTool, name)) |yt| switch (yt) {
                .ymir_wait, .wait => return "Waiting for",
                .ymir_msg, .msg => if (std.mem.eql(u8, server_verb, "Asked")) return "Asking",
                .check => return "Checking",
            };
        }
        return server_verb;
    }
    if (live) {
        if (LIVE_VERBS.get(shown)) |verb| return verb;
    }
    return tool_label(shown, buffer);
}

/// Strips ANSI escapes and `\r` overwrites from one line into `buffer`.
/// reference: src/gui/app_tools.odin:636-642 (tool_last_line)
pub fn strip_ansi_line(raw: []const u8, buffer: []u8) []const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == 0x1b and i + 1 < raw.len and raw[i + 1] == '[') {
            var j = i + 2;
            while (j < raw.len and (raw[j] < 0x40 or raw[j] > 0x7e)) : (j += 1) {}
            i = if (j < raw.len) j + 1 else raw.len;
        } else if (c == 0x1b and i + 1 < raw.len and raw[i + 1] == ']') {
            var j = i + 2;
            while (j < raw.len and raw[j] != 0x07 and
                !(raw[j] == 0x1b and j + 1 < raw.len and raw[j + 1] == '\\')) : (j += 1)
            {}
            i = if (j < raw.len and raw[j] == 0x07) j + 1 else @min(j + 2, raw.len);
        } else if (c == 0x1b) {
            const charset = i + 1 < raw.len and std.mem.findScalar(u8, "()*+", raw[i + 1]) != null;
            i += if (charset) 3 else 2;
        } else if (c == '\r') {
            if (i + 1 < raw.len and raw[i + 1] != '\n') out_len = 0;
            i += 1;
        } else {
            if (out_len < buffer.len) {
                buffer[out_len] = c;
                out_len += 1;
            }
            i += 1;
        }
    }
    return std.mem.trim(u8, buffer[0..out_len], " \t\r");
}
