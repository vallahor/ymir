//! A tool row's icon, verb and label, by the tool's name and, for a shell command, by what
//! the command does: `cat f` reads f, `rg x` searches, `ls` lists, `make` builds.
//! reference: src/gui/app_tools.odin:139-443 (tool_icon .. tool_as)

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const timeline_file = ymir_client.timeline;

const Icon = titan.command.Icon;
const State = timeline_file.State;

const RowView = timeline_file.RowView;
const lua_format = ymir_client.lua_format;
const script_card = ymir_client.script_card;
const clip_utf8 = ymir_client.markdown.clip_utf8;

const tool_words = ymir_client.tool_words;
pub const LABEL_BYTES_MAX = tool_words.LABEL_BYTES_MAX;
pub const tool_label = tool_words.tool_label;
pub const BashKind = tool_words.BashKind;
pub const Bash = tool_words.Bash;
pub const bash_kind = tool_words.bash_kind;
pub const tool_as = tool_words.tool_as;
pub const tool_verb = tool_words.tool_verb;
pub const tool_verb_with_server = tool_words.tool_verb_with_server;
pub const strip_ansi_line = tool_words.strip_ansi_line;

/// The words of a command that `cmd_icon` reads; more are not looked at.
const WORDS_MAX = 16;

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
    .{ "ymir_subagent", .box },                      .{ "subagent", .box },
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
    var rest = tool_words.after_cd(command) orelse return null;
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

/// Whether `name` is a communication tool row that stays visible outside a folded work group.
pub fn is_visible_comm_tool(name: []const u8) bool {
    const CommTool = enum { msg, ymir_msg };
    return std.meta.stringToEnum(CommTool, name) != null;
}

/// Verb and human-readable subject derived from Ymir tool JSON arguments when the server does
/// not supply preformatted verb/subject fields.
pub const YmirSummary = struct {
    verb: []const u8 = "",
    subject: []const u8 = "",
};

const YmirArgTool = enum { msg, ymir_msg, wait, ymir_wait };
const MsgAction = enum { call, reply, send, list, sent };

/// Derives a readable verb and subject from a Ymir tool's JSON arguments (`row.extra`).
/// Never returns raw JSON.
pub fn ymir_tool_summary(
    name: []const u8,
    extra_json: []const u8,
    state: State,
    subject_buf: []u8,
) YmirSummary {
    const tool = std.meta.stringToEnum(YmirArgTool, name) orelse return .{};
    const trimmed = std.mem.trim(u8, extra_json, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return .{};
    var fba_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        fba.allocator(),
        trimmed,
        .{},
    ) catch return .{};
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;
    const live = state == .running or state == .pending;

    switch (tool) {
        .msg, .ymir_msg => {
            const action_str = json_string(obj, "action");
            const action = std.meta.stringToEnum(MsgAction, action_str) orelse .send;
            const verb: []const u8 = switch (action) {
                .call => if (live) "Asking" else "Asked",
                .reply => if (live) "Replying to" else "Replied to",
                .send, .list, .sent => if (live) "Sending to" else "Sent to",
            };
            const raw_to = json_string(obj, "to");
            const is_sup = raw_to.len == 0 or std.mem.startsWith(u8, raw_to, "sup:");
            const to_label: []const u8 = if (is_sup)
                "orchestrator"
            else if (std.mem.eql(u8, raw_to, "oracle"))
                "oracle"
            else
                raw_to;
            const text_val = json_string(obj, "text");
            const line_end = std.mem.findScalar(u8, text_val, '\n') orelse text_val.len;
            const first = std.mem.trim(u8, text_val[0..line_end], " \t\r");
            var writer: std.Io.Writer = .fixed(subject_buf);
            if (first.len > 0) {
                writer.print("{s} · {s}", .{ to_label, first }) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else {
                writer.writeAll(to_label) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            }
            return .{ .verb = verb, .subject = writer.buffered() };
        },
        .wait, .ymir_wait => {
            const verb: []const u8 = if (live) "Waiting for" else "Waited for";
            const wait_for = json_string(obj, "for");
            const arg = json_string(obj, "arg");
            const secs = json_number(obj, "seconds");
            var target_buf: [128]u8 = undefined;
            var tw: std.Io.Writer = .fixed(&target_buf);
            if (wait_for.len > 0 and arg.len > 0) {
                tw.print("{s} #{s}", .{ wait_for, arg }) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else if (wait_for.len > 0) {
                tw.writeAll(wait_for) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else if (obj.get("mail")) |mv| {
                if (mv == .bool and mv.bool) tw.writeAll("mail") catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            }
            const target = tw.buffered();
            var dur_buf: [32]u8 = undefined;
            const dur = if (secs) |s| format_wait_duration(&dur_buf, s) else "";
            var writer: std.Io.Writer = .fixed(subject_buf);
            if (target.len > 0 and dur.len > 0) {
                writer.print("{s} · up to {s}", .{ target, dur }) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else if (target.len > 0) {
                writer.writeAll(target) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            } else if (dur.len > 0) {
                writer.print("up to {s}", .{dur}) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            }
            return .{ .verb = verb, .subject = writer.buffered() };
        },
    }
}

/// How much of a script call its card shows: its line; the files, commands and returned fields;
/// or also the code and the raw output.
pub const ToolDisclosure = enum { compact, summary, full };

const PART_SEPARATOR = " · ";
/// The bytes of one path, command or value in a line of a script.
const PART_BYTES_MAX = 120;
/// The bytes of a source that `ScriptVerb.of_source` reads. The line of a script draws in each
/// frame, so what it reads of a source, an output or a patch has a limit.
const SOURCE_SCAN_BYTES_MAX = 4 * 1024;
/// The bytes at each end of an output, or of the arguments, that a script summary reads.
const OUTPUT_SCAN_BYTES_MAX = 4 * 1024;
/// The bytes of all patches together that the lines of one open script count.
const PATCH_SCAN_BYTES_MAX = 16 * 1024;

/// The full lines at the start of `output`, at most `OUTPUT_SCAN_BYTES_MAX` bytes. A first line
/// that is longer is cut.
fn head_of(output: []const u8) []const u8 {
    if (output.len <= OUTPUT_SCAN_BYTES_MAX) return output;
    const head = output[0..OUTPUT_SCAN_BYTES_MAX];
    return head[0 .. std.mem.findScalarLast(u8, head, '\n') orelse head.len];
}

/// The full lines at the end of `output`, at most `OUTPUT_SCAN_BYTES_MAX` bytes: the receipts of
/// the server are there. Empty when the last line is longer.
fn tail_of(output: []const u8) []const u8 {
    if (output.len <= OUTPUT_SCAN_BYTES_MAX) return output;
    const tail = output[output.len - OUTPUT_SCAN_BYTES_MAX ..];
    return tail[if (std.mem.findScalar(u8, tail, '\n')) |at| at + 1 else tail.len..];
}

/// One line of text in a fixed buffer. A part that does not fit ends the line with "…".
pub const FactLine = struct {
    bytes: [script_card.LINE_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    is_cut: bool = false,

    const CUT = PART_SEPARATOR ++ "…";

    pub fn text(line: *const FactLine) []const u8 {
        return line.bytes[0..line.len];
    }

    fn part(line: *FactLine, comptime fmt: []const u8, args: anytype) void {
        if (line.is_cut) return;
        const room = line.bytes[line.len .. line.bytes.len - CUT.len];
        const lead = if (line.len > 0) PART_SEPARATOR else "";
        if (std.mem.print(room, "{s}" ++ fmt, .{lead} ++ args)) |written| {
            line.len += @intCast(written.len);
        } else |err| switch (err) {
            error.NoSpaceLeft => line.cut(),
        }
    }

    /// Ends the line: it has more parts than it shows.
    fn cut(line: *FactLine) void {
        if (line.is_cut) return;
        const mark = if (line.len > 0) CUT else "…";
        @memcpy(line.bytes[line.len..][0..mark.len], mark);
        line.len += @intCast(mark.len);
        line.is_cut = true;
    }
};

/// What a script does, by the calls in its code.
const ScriptVerb = enum {
    read,
    search,
    edit,
    git,
    run,
    check,
    tests,

    const CALLS: std.StaticStringMap(ScriptVerb) = .initComptime(.{
        .{ "read", .read },    .{ "grep", .search }, .{ "symbols", .search },
        .{ "files", .search }, .{ "edit", .edit },   .{ "write", .edit },
        .{ "git", .git },      .{ "run", .run },     .{ "bash", .run },
        .{ "check", .check },  .{ "tests", .tests },
    });

    fn label(verb: ScriptVerb) []const u8 {
        return switch (verb) {
            .read => "Read",
            .search => "Search",
            .edit => "Edit",
            .git => "Git",
            .run => "Run",
            .check => "Check",
            .tests => "Tests",
        };
    }

    /// The verbs of the calls in `source`; a name in a string or a comment is no call.
    fn of_source(source: []const u8) std.EnumSet(ScriptVerb) {
        var verbs: std.EnumSet(ScriptVerb) = .empty;
        const scanned = source[0..@min(source.len, SOURCE_SCAN_BYTES_MAX)];
        var lexer: lua_format.Lexer = .{ .source = scanned };
        var is_name_free = true;
        var pending: ?ScriptVerb = null;
        // Code that does not parse, or that ends at the limit, keeps the verbs before it.
        while (lexer.next() catch null) |token| {
            switch (token.kind) {
                .brace_open, .paren_open => if (pending) |verb| verbs.insert(verb),
                else => {},
            }
            pending = if (token.kind == .name and is_name_free)
                CALLS.get(scanned[token.start..token.end])
            else
                null;
            is_name_free = switch (token.kind) {
                .dot, .colon, .kw_function => false,
                else => true,
            };
        }
        return verbs;
    }
};

/// The `net:` line that the server adds to the output of a script with effects.
const NetReceipt = union(enum) {
    /// The calls changed no file, also when one of them is an edit.
    no_change,
    changed: Changed,

    const Changed = struct {
        files: u32,
        add: u32,
        del: u32,
        /// Each path with its own counts.
        paths: []const u8,
    };

    /// null: `output` has no such line.
    fn of(output: []const u8) ?NetReceipt {
        var lines = std.mem.splitBackwardsScalar(u8, tail_of(output), '\n');
        while (lines.next()) |line| {
            const text = std.mem.cutPrefix(u8, line, "net: ") orelse continue;
            if (std.mem.eql(u8, text, "no file changed")) return .no_change;
            return .{ .changed = parse(text) orelse return null };
        }
        return null;
    }

    fn parse(text: []const u8) ?Changed {
        const counts, const paths = std.mem.cut(u8, text, ": ") orelse return null;
        var words = std.mem.tokenizeScalar(u8, counts, ' ');
        const files = words.next() orelse return null;
        const noun = words.next() orelse return null;
        if (!std.mem.startsWith(u8, noun, "file")) return null;
        const add = words.next() orelse return null;
        const del = words.next() orelse return null;
        if (add[0] != '+' or del[0] != '-') return null;
        return .{
            .files = std.fmt.parseInt(u32, files, 10) catch return null,
            .add = std.fmt.parseInt(u32, add[1..], 10) catch return null,
            .del = std.fmt.parseInt(u32, del[1..], 10) catch return null,
            .paths = paths,
        };
    }
};

/// The code of a line `exit N` or `exit: N`; null for other text.
fn exit_line(line: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, line, "exit")) return null;
    const digits = std.mem.trimStart(u8, line["exit".len..], ": ");
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// Whether an output says that its checks passed: its top `ok` fields and `exit` lines, where one
/// failure decides; null: it does not say it. With `has_commands` a plain `ok` or `exit` can be
/// that of a command, so only a field with the name of a check counts.
fn output_verdict(output: []const u8, has_commands: bool) ?bool {
    var verdict: ?bool = null;
    for ([_][]const u8{ head_of(output), tail_of(output) }) |part| {
        var lines = std.mem.splitScalar(u8, part, '\n');
        while (lines.next()) |raw| {
            const passed = line_verdict(std.mem.trimEnd(u8, raw, " \t\r"), has_commands) orelse
                continue;
            if (!passed) return false;
            verdict = true;
        }
    }
    // The lines between the two parts can have a failure.
    return if (output.len <= 2 * OUTPUT_SCAN_BYTES_MAX) verdict else null;
}

fn line_verdict(line: []const u8, has_commands: bool) ?bool {
    if (exit_line(line)) |code| return if (has_commands) null else code == 0;
    const key, const value = std.mem.cut(u8, line, ": ") orelse return null;
    const is_named = std.mem.endsWith(u8, key, "_ok") and
        (std.mem.startsWith(u8, key, "check") or std.mem.startsWith(u8, key, "test"));
    const is_plain = std.mem.eql(u8, key, "ok") or std.mem.endsWith(u8, key, "_ok");
    if (!is_named and (has_commands or !is_plain)) return null;
    if (std.mem.eql(u8, value, "true")) return true;
    return if (std.mem.eql(u8, value, "false")) false else null;
}

fn has_script_error(output: []const u8) bool {
    for ([_][]const u8{ head_of(output), tail_of(output) }) |part| {
        var lines = std.mem.splitScalar(u8, part, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "[script error]")) return true;
        }
    }
    return false;
}

/// The `toolSummary` that the model gave in the arguments `args` (JSON); null: none. In the text
/// of another argument the quotes have a backslash, so the key matches only as a key.
fn given_summary(args: []const u8, buffer: *[script_card.LINE_BYTES_MAX]u8) ?[]const u8 {
    if (args.len <= OUTPUT_SCAN_BYTES_MAX) return given_in(args, buffer);
    // The code between the two parts is long; the key is before it or after it.
    return given_in(args[0..OUTPUT_SCAN_BYTES_MAX], buffer) orelse
        given_in(args[args.len - OUTPUT_SCAN_BYTES_MAX ..], buffer);
}

fn given_in(args: []const u8, buffer: *[script_card.LINE_BYTES_MAX]u8) ?[]const u8 {
    const key = "\"toolSummary\":";
    const at = std.mem.find(u8, args, key) orelse return null;
    const value = args[at + key.len ..];
    if (value.len == 0 or value[0] != '"') return null;
    var end: usize = 1;
    while (end < value.len and value[end] != '"') : (end += 1) {
        if (value[end] == '\\') end += 1;
    }
    if (end >= value.len) return null;
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    const text = std.json.parseFromSliceLeaky(
        []const u8,
        fixed.allocator(),
        value[0 .. end + 1],
        .{},
    ) catch return null; // Longer than a line, or not JSON: the summary comes from the calls.
    const line = script_card.first_line(text);
    return if (line.len > 0) line else null;
}

/// The line of script `row`: the summary of the model, else what its receipts say that it did,
/// else `known` (the summary of its calls), else the verbs of its code. With no call in the code
/// either, `known` is the first line of the code.
pub fn script_summary(
    row: RowView,
    known: []const u8,
    has_calls: bool,
    line: *FactLine,
) []const u8 {
    if (given_summary(row.extra, &line.bytes)) |given| return given;
    const phase = script_card.Phase.of(row);
    if (phase == .running and (has_calls or row.status_text.len > 0)) return known;
    const verbs = ScriptVerb.of_source(script_card.source_of(row));
    const output = if (phase == .running) "" else row.body;
    const net: ?NetReceipt = .of(output);
    const has_commands = verbs.contains(.run) or verbs.contains(.git);
    const verdict = output_verdict(output, has_commands);
    const checks = verbs.contains(.check) or verbs.contains(.tests);
    const has_change = if (net) |receipt| receipt == .changed else false;
    if (has_calls and !has_change and (verdict == null or !checks)) return known;

    if (!has_calls) {
        for ([_]ScriptVerb{ .read, .search }) |verb| {
            if (verbs.contains(verb)) line.part("{s}", .{verb.label()});
        }
    }
    const has_edit = !has_calls and verbs.contains(.edit);
    if (net) |receipt| switch (receipt) {
        .changed => |sum| {
            const noun = if (sum.files == 1) "file" else "files";
            line.part("Edit {d} {s} (+{d} -{d})", .{ sum.files, noun, sum.add, sum.del });
        },
        .no_change => if (has_edit) line.part("Edit (no file changed)", .{}),
    } else if (has_edit) line.part("Edit", .{});
    if (!has_calls) {
        for ([_]ScriptVerb{ .git, .run }) |verb| {
            if (verbs.contains(verb)) line.part("{s}", .{verb.label()});
        }
    }
    if (checks) {
        const name = if (!verbs.contains(.tests))
            "Check"
        else if (!verbs.contains(.check))
            "Tests"
        else
            "Check and tests";
        const result = if (verdict) |passed| if (passed) " ok" else " failed" else "";
        line.part("{s}{s}", .{ name, result });
    }
    if (phase.is_failure() and has_script_error(output)) line.part("Script error", .{});
    return if (line.len > 0) line.text() else known;
}

/// What an open script did: the files that it read and changed, its commands with their status,
/// and the fields that it returned. An empty line has nothing to show.
pub const ScriptFacts = struct {
    files: FactLine = .{},
    commands: FactLine = .{},
    returned: FactLine = .{},
    /// The script itself does not say what it changed: its calls do.
    edits_from_calls: bool = false,
    /// What is left of `PATCH_SCAN_BYTES_MAX`.
    patch_bytes_left: u32 = PATCH_SCAN_BYTES_MAX,

    pub fn init(script: RowView) ScriptFacts {
        var facts: ScriptFacts = .{};
        if (NetReceipt.of(script.body)) |net| {
            switch (net) {
                .changed => |sum| facts.files.part("Edited {s}", .{
                    clip_utf8(sum.paths, 3 * PART_BYTES_MAX),
                }),
                .no_change => {},
            }
        } else if (script.patch.len > 0) {
            facts.add_patch(script.patch);
        } else {
            facts.edits_from_calls = true;
        }
        if (script_card.Phase.of(script) == .passed)
            facts.add_returned(script_card.output_of(script));
        return facts;
    }

    /// Adds `call`, a call of the script. A call that did not complete says so.
    pub fn add(facts: *ScriptFacts, call: RowView) void {
        const subject = clip_utf8(script_card.first_line(head_of(call.subject)), PART_BYTES_MAX);
        switch (call.detail.tool.verb) {
            .read => if (subject.len > 0) switch (call.state) {
                .completed => facts.files.part("Read {s}", .{subject}),
                .pending, .running => facts.files.part("Read {s} (running)", .{subject}),
                .failed => facts.files.part("Read {s} (failed)", .{subject}),
            },
            .edit, .write => if (subject.len > 0) switch (call.state) {
                .completed => if (facts.edits_from_calls) {
                    facts.add_edit(subject, facts.counts_of(call.patch));
                },
                .pending, .running => facts.files.part("Edit {s} (running)", .{subject}),
                .failed => facts.files.part("Edit {s} (failed)", .{subject}),
            },
            .bash, .shell_list => facts.add_command(subject, call),
            .other => if (ScriptVerb.CALLS.get(call.title)) |verb| switch (verb) {
                .git, .run, .check, .tests => facts.add_command(verb.label(), call),
                .read, .search, .edit => {},
            },
            .ls, .codemode, .ask_user => {},
        }
    }

    fn add_command(facts: *ScriptFacts, name: []const u8, call: RowView) void {
        if (facts.commands.is_cut) return;
        const code = exit_code(tail_of(call.body)).code orelse
            exit_line(script_card.first_line(head_of(call.body)));
        if (code) |number| {
            facts.commands.part("{s} (exit {d})", .{ name, number });
        } else facts.commands.part("{s} ({s})", .{
            name,
            switch (call.state) {
                .running, .pending => "running",
                .failed => "failed",
                // A check completes also when what it checked is not ok.
                .completed => if (output_verdict(call.body, false) == false) "failed" else "ok",
            },
        });
    }

    /// The counts of `patch`; none when the patches of the script are too long to count.
    fn counts_of(facts: *ScriptFacts, patch: []const u8) PatchCounts {
        if (facts.files.is_cut or patch.len > facts.patch_bytes_left) return .{};
        facts.patch_bytes_left -= @intCast(patch.len);
        return .of(patch);
    }

    fn add_edit(facts: *ScriptFacts, path: []const u8, counts: PatchCounts) void {
        if (counts.add + counts.del == 0) return facts.files.part("Edited {s}", .{path});
        facts.files.part("Edited {s} +{d} -{d}", .{ path, counts.add, counts.del });
    }

    /// The files of the patch of a script: before the lines of each one is a line with its path.
    fn add_patch(facts: *ScriptFacts, patch: []const u8) void {
        var path: []const u8 = "";
        var counts: PatchCounts = .{};
        const is_whole = patch.len <= PATCH_SCAN_BYTES_MAX;
        const scanned = if (is_whole) patch else patch[0..PATCH_SCAN_BYTES_MAX];
        var lines = std.mem.splitScalar(u8, scanned, '\n');
        while (lines.next()) |line| {
            // The last line of a part can have half a path.
            if (!is_whole and lines.index == null) break;
            if (line.len > 0 and line[0] == timeline_file.PATCH_PATH_MARK) {
                if (path.len > 0) facts.add_edit(path, counts);
                path = clip_utf8(line[1..], PART_BYTES_MAX);
                counts = .{};
            } else counts.add_line(line);
        }
        // At the limit the last file is not counted to its end, and more files can follow.
        if (path.len > 0) facts.add_edit(path, if (is_whole) counts else .{});
        if (!is_whole) facts.files.cut();
    }

    /// The names of the top fields of `output`, each with its value when that is short.
    fn add_returned(facts: *ScriptFacts, output: []const u8) void {
        const value_bytes_max = 24;
        const scanned = head_of(output);
        defer if (scanned.len < output.len) facts.returned.cut();
        var in_sections = false;
        var lines = std.mem.splitScalar(u8, scanned, '\n');
        while (lines.next()) |line| {
            if (std.mem.cutPrefix(u8, line, "=== ")) |rest| {
                const name = std.mem.cutSuffix(u8, rest, " ===") orelse continue;
                in_sections = true;
                facts.returned.part("{s}", .{clip_utf8(name, PART_BYTES_MAX)});
                continue;
            }
            // The lines of a section are its own text, not fields.
            if (in_sections) continue;
            var end: usize = 0;
            while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) {
                end += 1;
            }
            if (end == 0 or end == line.len or RECEIPTS.has(line[0..end])) continue;
            const value = switch (line[end]) {
                ':' => std.mem.trim(u8, line[end + 1 ..], " \r"),
                '[' => "",
                else => continue,
            };
            if (value.len == 0 or value.len > value_bytes_max) {
                facts.returned.part("{s}", .{line[0..end]});
            } else facts.returned.part("{s}: {s}", .{ line[0..end], value });
        }
    }

    /// The lines that the server adds to the output: no field of the script.
    const RECEIPTS: std.StaticStringMap(void) = .initComptime(.{
        .{"net"},   .{"tree"},    .{"verified"}, .{"note"},
        .{"shown"}, .{"summary"}, .{"trace"},    .{"not_run"},
    });
};

const PatchCounts = struct {
    add: u32 = 0,
    del: u32 = 0,

    fn of(patch: []const u8) PatchCounts {
        var counts: PatchCounts = .{};
        var lines = std.mem.splitScalar(u8, patch, '\n');
        while (lines.next()) |line| counts.add_line(line);
        return counts;
    }

    fn add_line(counts: *PatchCounts, line: []const u8) void {
        if (line.len == 0) return;
        switch (line[0]) {
            '+' => counts.add += 1,
            '-' => counts.del += 1,
            else => {},
        }
    }
};

fn json_string(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const val = obj.get(key) orelse return "";
    return if (val == .string) val.string else "";
}

fn json_number(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn format_wait_duration(buf: *[32]u8, seconds: f64) []const u8 {
    if (seconds <= 0) return "";
    const total: u64 = @intFromFloat(@round(seconds));
    if (total >= 3600 and total % 3600 == 0) {
        return std.mem.print(buf, "{d} h", .{total / 3600}) catch "";
    }
    if (total >= 60 and total % 60 == 0) {
        return std.mem.print(buf, "{d} min", .{total / 60}) catch "";
    }
    return std.mem.print(buf, "{d} s", .{total}) catch "";
}

/// Whether `name` is a delegate wait or cancel call whose title is a bare run id.
/// reference: src/gui/app_tools.odin:412-414 (is_delegate_ref)
pub fn is_delegate_ref(name: []const u8) bool {
    const RefTool = enum { acp_delegate_wait, acp_delegate_cancel };
    return std.meta.stringToEnum(RefTool, name) != null;
}

/// Formats a subagent label as `"agent: task"` when `agent` is nonempty, else `task`.
/// reference: src/gui/app_tools.odin:417-419 (subagent_name)
pub fn subagent_name(agent: []const u8, task: []const u8, buffer: []u8) []const u8 {
    if (agent.len == 0) {
        const len = @min(task.len, buffer.len);
        @memcpy(buffer[0..len], task[0..len]);
        return buffer[0..len];
    }
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{s}: {s}", .{ agent, task }) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return writer.buffered();
}

/// Extracts the leading subagent name from a subagent tool row title (`"lexer · ..."`).
/// Empty when the row has no run id or is an `acp_delegate*` row whose whole line opens it.
/// reference: src/gui/app_tools.odin:445-451 (tool_subagent_link)
pub fn subagent_link_name(tool_name: []const u8, run_id: []const u8, title: []const u8) []const u8 {
    if (run_id.len == 0 or std.mem.startsWith(u8, tool_name, "acp_delegate")) return "";
    const sep = std.mem.find(u8, title, " · ") orelse title.len;
    return title[0..sep];
}

/// Formats elapsed seconds as `"M:SS"` or `"H:MM:SS"`.
pub const CLOCK_BYTES_MAX = 24;

pub fn format_clock(buffer: *[CLOCK_BYTES_MAX]u8, total_s: i64) []const u8 {
    const clamped: u64 = @intCast(@max(total_s, 0));
    const hours = clamped / 3600;
    const minutes = (clamped % 3600) / 60;
    const seconds = clamped % 60;
    if (hours > 0) {
        return std.mem.print(buffer, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, seconds }) catch
            unreachable;
    }
    return std.mem.print(buffer, "{d}:{d:0>2}", .{ minutes, seconds }) catch unreachable;
}

pub const ClockResult = struct {
    text: []const u8 = "",
    /// While running, milliseconds until the next whole-second tick.
    next_tick_ms: ?u64 = null,
};

/// A tool's running time (`"0:12"`) while running, or elapsed time once ended; empty when unknown.
/// reference: src/gui/app_tools.odin:603-613 (tool_clock)
pub fn tool_clock(
    state: State,
    started_ms: i64,
    ended_ms: i64,
    duration_ms: ?i64,
    ts_ms: i64,
    now_ms: i64,
    buffer: *[CLOCK_BYTES_MAX]u8,
) ClockResult {
    if (state == .running) {
        const start = if (started_ms != 0) started_ms else ts_ms;
        if (start == 0) return .{};
        const ms = @max(now_ms - start, 0);
        const rem: u64 = @intCast(@mod(ms, 1000));
        return .{
            .text = format_clock(buffer, @divTrunc(ms, 1000)),
            .next_tick_ms = 1000 - rem,
        };
    }
    if (duration_ms) |dur| {
        if (dur >= 0) return .{ .text = format_clock(buffer, @divTrunc(dur, 1000)) };
    }
    if (started_ms != 0 and ended_ms >= started_ms) {
        return .{ .text = format_clock(buffer, @divTrunc(ended_ms - started_ms, 1000)) };
    }
    return .{};
}

/// A running tool with no new output this long shows a silence warning.
/// reference: src/gui/app_tools.odin:615 (SILENT_MS)
pub const SILENT_MS: i64 = 120_000;

/// Nothing new heard since the tool started (its silence is its whole run).
/// reference: src/gui/app_tools.odin:631-633 (quiet_since_start)
pub fn quiet_since_start(started_ms: i64, heard_ms: i64) bool {
    return started_ms != 0 and heard_ms >= started_ms and (heard_ms - started_ms) < 1000;
}

/// `"No output for 3:12"` (or `"No output yet"` when `beside` is true) for a running tool that has
/// been quiet for at least `SILENT_MS`, else `""`. Tools that wait by design are skipped.
/// reference: src/gui/app_tools.odin:621-628 (tool_silent)
pub fn tool_silent(
    name: []const u8,
    state: State,
    heard_ms: i64,
    now_ms: i64,
    beside: bool,
    buffer: *[64]u8,
) []const u8 {
    if (state != .running or heard_ms == 0) return "";
    if (std.mem.startsWith(u8, name, "acp_delegate") or
        std.mem.startsWith(u8, name, "subagent") or
        std.mem.eql(u8, name, "ask_user")) return "";
    const ms = now_ms - heard_ms;
    if (ms < SILENT_MS) return "";
    // reference: src/i18n/i18n.odin:819 (tool_silent_all)
    if (beside) return "No output yet";
    var clock_buf: [CLOCK_BYTES_MAX]u8 = undefined;
    const elapsed = format_clock(&clock_buf, @divTrunc(ms, 1000));
    return std.mem.print(buffer, "No output for {s}", .{elapsed}) catch unreachable;
}

/// The most paths a group summary keeps apart; a path past it counts as a new one.
pub const GROUP_PATHS_MAX = 256;

/// Paths seen once each, for one summary call.
pub const PathSet = struct {
    paths: [GROUP_PATHS_MAX][]const u8 = undefined,
    count: u32 = 0,

    fn put(set: *PathSet, path: []const u8) void {
        const kept = @min(set.count, GROUP_PATHS_MAX);
        for (set.paths[0..kept]) |seen| {
            if (std.mem.eql(u8, seen, path)) return;
        }
        if (kept < GROUP_PATHS_MAX) set.paths[kept] = path;
        set.count +|= 1;
    }
};

/// What a run of tools did: files read and edited (each once), searches, directories,
/// commands, other tools, and failures. Add the tools in order with `add`.
/// reference: src/gui/app_tool_groups.odin:83-108 (tool_group_summary)
pub const GroupSummary = struct {
    read: PathSet = .{},
    edited: PathSet = .{},
    searches: u32 = 0,
    dirs: u32 = 0,
    cmds: u32 = 0,
    edits: u32 = 0,
    others: u32 = 0,
    failed: u32 = 0,
    added: u32 = 0,
    deleted: u32 = 0,

    /// Counts the tool `name` on `subject` (its path or command).
    pub fn add(s: *GroupSummary, name: []const u8, subject: []const u8, failed: bool) void {
        s.add_with_patch(name, subject, failed, "");
    }

    /// Counts the tool `name` on `subject` and adds `patch` diff lines for successful edits.
    /// reference: a0301b53d:src/gui/app_tool_groups.odin:83-105, app_tools.odin:437-441
    pub fn add_with_patch(
        s: *GroupSummary,
        name: []const u8,
        subject: []const u8,
        failed: bool,
        patch: []const u8,
    ) void {
        if (failed) s.failed +|= 1;
        const shown = tool_as(name, subject);
        const Kind = enum { read, grep, ffgrep, find, fffind, ls, bash, edit, write };
        const kind = std.meta.stringToEnum(Kind, shown) orelse {
            s.others +|= 1;
            return;
        };
        switch (kind) {
            .read => {
                // `cat f` reads f.
                const bash = std.mem.eql(u8, name, "bash");
                s.read.put(if (bash) bash_kind(subject).target else subject);
            },
            .grep, .ffgrep, .find, .fffind => s.searches +|= 1,
            .ls => s.dirs +|= 1,
            .bash => s.cmds +|= 1,
            .edit, .write => {
                s.edits +|= 1;
                // A failed edit changed nothing.
                if (!failed) {
                    s.edited.put(subject);
                    if (patch.len > 0) {
                        const counts = ymir_client.diff.patch_counts(patch);
                        s.added +|= counts.add;
                        s.deleted +|= counts.del;
                    }
                }
            },
        }
    }

    /// The files edited or written, each once.
    pub fn files(s: *const GroupSummary) u32 {
        return s.edited.count;
    }
};

/// A bash result's exit status: the text the agent's bash tool ends a failed command with.
pub const Exit = struct {
    /// The output without the status line.
    body: []const u8,
    code: ?u32,
};

/// Separates the "Command exited with code N" line from a bash output.
/// reference: src/gui/app_tools.odin:73-86 (exit_code)
/// The guide line that the runner appends for the model at the end of a result
/// (server/src/agent/guide.zig PREFIX).
const GUIDE_MARK = "[ymir guide] ";

/// `output` without the model's guide at its end: the user reads the tool's own output.
pub fn without_guide(output: []const u8) []const u8 {
    if (std.mem.startsWith(u8, output, GUIDE_MARK)) return "";
    const at = std.mem.find(u8, output, "\n" ++ GUIDE_MARK) orelse return output;
    return output[0..at];
}

pub fn exit_code(output: []const u8) Exit {
    const mark = "Command exited with code ";
    const text = std.mem.trimEnd(u8, without_guide(output), "\n ");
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

/// ANSI terminal color span in a parsed tool output.
/// reference: src/term/term.odin:9-17 (Color, Span)
pub const AnsiSpan = struct {
    start: u32 = 0,
    end: u32 = 0,
    fg: titan.command.Rgba = .{},
    bold: bool = false,
    dim: bool = false,
};

/// Standard 16 terminal colors (GitHub dark dimmed): 0-7 normal, 8-15 bright.
/// reference: src/term/term.odin:20-25 (PALETTE)
pub const ANSI_PALETTE: [16]titan.command.Rgba = .{
    .{ .r = 84, .g = 93, .b = 104, .a = 255 },
    .{ .r = 240, .g = 112, .b = 104, .a = 255 },
    .{ .r = 87, .g = 171, .b = 90, .a = 255 },
    .{ .r = 198, .g = 144, .b = 38, .a = 255 },
    .{ .r = 83, .g = 155, .b = 245, .a = 255 },
    .{ .r = 182, .g = 128, .b = 240, .a = 255 },
    .{ .r = 57, .g = 197, .b = 207, .a = 255 },
    .{ .r = 144, .g = 157, .b = 171, .a = 255 },
    .{ .r = 99, .g = 110, .b = 123, .a = 255 },
    .{ .r = 255, .g = 147, .b = 138, .a = 255 },
    .{ .r = 107, .g = 201, .b = 110, .a = 255 },
    .{ .r = 218, .g = 170, .b = 63, .a = 255 },
    .{ .r = 108, .g = 182, .b = 255, .a = 255 },
    .{ .r = 220, .g = 189, .b = 251, .a = 255 },
    .{ .r = 86, .g = 212, .b = 221, .a = 255 },
    .{ .r = 205, .g = 217, .b = 229, .a = 255 },
};

fn color_256(n: i32) titan.command.Rgba {
    if (n < 0 or n > 255) return .{};
    if (n < 16) return ANSI_PALETTE[@intCast(n)];
    if (n < 232) {
        const c: usize = @intCast(n - 16);
        const lv = [6]u8{ 0, 95, 135, 175, 215, 255 };
        return .{ .r = lv[c / 36], .g = lv[(c / 6) % 6], .b = lv[c % 6], .a = 255 };
    }
    const g: u8 = @intCast(8 + (n - 232) * 10);
    return .{ .r = g, .g = g, .b = g, .a = 255 };
}

fn apply_sgr(cur: *AnsiSpan, params: []const u8) void {
    if (params.len == 0) {
        cur.fg = .{};
        cur.bold = false;
        cur.dim = false;
        return;
    }
    var nums: [16]i32 = undefined;
    var n: usize = 0;
    var v: i32 = 0;
    var has = false;
    for (0..params.len + 1) |k| {
        if (k == params.len or params[k] == ';' or params[k] == ':') {
            if (n < nums.len) {
                nums[n] = if (has) v else 0;
                n += 1;
            }
            v = 0;
            has = false;
        } else if (params[k] >= '0' and params[k] <= '9') {
            v = @min(v * 10 + (params[k] - '0'), 9999);
            has = true;
        }
    }
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const p = nums[k];
        if (p == 0) {
            cur.fg = .{};
            cur.bold = false;
            cur.dim = false;
        } else if (p == 1) {
            cur.bold = true;
        } else if (p == 2) {
            cur.dim = true;
        } else if (p == 22) {
            cur.bold = false;
            cur.dim = false;
        } else if (p >= 30 and p <= 37) {
            cur.fg = ANSI_PALETTE[@intCast(p - 30)];
        } else if (p >= 90 and p <= 97) {
            cur.fg = ANSI_PALETTE[@intCast(p - 90 + 8)];
        } else if (p == 39) {
            cur.fg = .{};
        } else if (p == 38 or p == 48) {
            var fg: titan.command.Rgba = .{};
            if (k + 2 < n and nums[k + 1] == 5) {
                fg = color_256(nums[k + 2]);
                k += 2;
            } else if (k + 4 < n and nums[k + 1] == 2) {
                fg = .{
                    .r = @intCast(std.math.clamp(nums[k + 2], 0, 255)),
                    .g = @intCast(std.math.clamp(nums[k + 3], 0, 255)),
                    .b = @intCast(std.math.clamp(nums[k + 4], 0, 255)),
                    .a = 255,
                };
                k += 4;
            } else {
                k = n;
            }
            if (p == 38) cur.fg = fg;
        }
    }
}

fn finish_ansi_span(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(AnsiSpan),
    cur: *AnsiSpan,
    at: u32,
) std.mem.Allocator.Error!void {
    if (at > cur.start and (cur.fg.a > 0 or cur.bold or cur.dim)) {
        var span = cur.*;
        span.end = at;
        try out.append(gpa, span);
    }
    cur.start = at;
}

/// Prepared plain text, ANSI color spans, and bash exit code of a tool output.
/// reference: src/gui/app_tools.odin:118-136 (tool_plain)
pub const PlainOutput = struct {
    plain: []u8 = &.{},
    spans: []AnsiSpan = &.{},
    exit: ?u32 = null,
    /// When true, `plain` is byte-identical to `raw[0..plain_len]` (no escapes/CR/tab rewrite).
    raw_prefix: bool = false,
    plain_len: usize = 0,

    pub fn deinit(self: *PlainOutput, gpa: std.mem.Allocator) void {
        if (self.plain.len > 0) gpa.free(self.plain);
        if (self.spans.len > 0) gpa.free(self.spans);
        self.* = .{};
    }
};

/// Parses a tool's raw output into plain text (bash exit line stripped, ANSI escapes removed,
/// `\r` overwrites applied, tabs expanded to 4 spaces with shifted span offsets, trailing `\n`
/// trimmed) plus its ANSI color spans.
/// reference: src/gui/app_tools.odin:118-136 (tool_plain), src/term/term.odin:29-82 (parse)
pub fn parse_ansi_plain(
    gpa: std.mem.Allocator,
    tool_name: []const u8,
    raw: []const u8,
) std.mem.Allocator.Error!PlainOutput {
    return parse_ansi_plain_opts(gpa, tool_name, raw, true);
}

pub fn parse_ansi_plain_opts(
    gpa: std.mem.Allocator,
    tool_name: []const u8,
    raw: []const u8,
    expand_tabs: bool,
) std.mem.Allocator.Error!PlainOutput {
    var body = without_guide(raw);
    var code: ?u32 = null;
    if (std.mem.eql(u8, tool_name, "bash")) {
        const parsed = exit_code(body);
        body = parsed.body;
        code = parsed.code;
    }

    const has_ansi_or_cr = std.mem.findScalar(u8, body, 0x1b) != null or
        std.mem.findScalar(u8, body, '\r') != null;
    const has_tabs = expand_tabs and std.mem.findScalar(u8, body, '\t') != null;
    if (!has_ansi_or_cr and !has_tabs) {
        const trimmed = std.mem.trimEnd(u8, body, "\n");
        const owned: []u8 = if (trimmed.len > 0) try gpa.dupe(u8, trimmed) else &.{};
        return .{
            .plain = owned,
            .spans = &.{},
            .exit = code,
            .raw_prefix = true,
            .plain_len = trimmed.len,
        };
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var spans: std.ArrayList(AnsiSpan) = .empty;
    errdefer spans.deinit(gpa);

    if (has_ansi_or_cr) {
        var cur: AnsiSpan = .{};
        var line_start: usize = 0;
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == 0x1b and i + 1 < body.len and body[i + 1] == '[') {
                var j = i + 2;
                while (j < body.len and (body[j] < 0x40 or body[j] > 0x7e)) : (j += 1) {}
                if (j >= body.len) {
                    i = body.len;
                    continue;
                }
                if (body[j] == 'm') {
                    try finish_ansi_span(gpa, &spans, &cur, @intCast(buf.items.len));
                    apply_sgr(&cur, body[i + 2 .. j]);
                    cur.start = @intCast(buf.items.len);
                }
                i = j + 1;
            } else if (c == 0x1b and i + 1 < body.len and body[i + 1] == ']') {
                var j = i + 2;
                while (j < body.len and body[j] != 0x07 and
                    !(body[j] == 0x1b and j + 1 < body.len and body[j + 1] == '\\')) : (j += 1)
                {}
                i = if (j < body.len and body[j] == 0x07) j + 1 else @min(j + 2, body.len);
            } else if (c == 0x1b) {
                const charset = i + 1 < body.len and
                    std.mem.findScalar(u8, "()*+", body[i + 1]) != null;
                i += if (charset) 3 else 2;
            } else if (c == '\r') {
                if (i + 1 < body.len and body[i + 1] == '\n') {
                    i += 1;
                    continue;
                }
                if (i + 1 < body.len) {
                    try finish_ansi_span(gpa, &spans, &cur, @intCast(buf.items.len));
                    while (spans.items.len > 0 and
                        spans.items[spans.items.len - 1].start >= line_start)
                    {
                        _ = spans.pop();
                    }
                    if (spans.items.len > 0 and spans.items[spans.items.len - 1].end > line_start) {
                        spans.items[spans.items.len - 1].end = @intCast(line_start);
                    }
                    buf.shrinkRetainingCapacity(line_start);
                    cur.start = @intCast(line_start);
                }
                i += 1;
            } else if (c == '\n') {
                try buf.append(gpa, '\n');
                line_start = buf.items.len;
                i += 1;
            } else {
                try buf.append(gpa, c);
                i += 1;
            }
        }
        try finish_ansi_span(gpa, &spans, &cur, @intCast(buf.items.len));
    } else {
        try buf.appendSlice(gpa, body);
    }

    // Expand tabs to 4 spaces and shift ANSI span offsets accordingly.
    if (expand_tabs and std.mem.findScalar(u8, buf.items, '\t') != null) {
        var expanded: std.ArrayList(u8) = .empty;
        errdefer expanded.deinit(gpa);
        const shift = try gpa.alloc(u32, buf.items.len + 1);
        defer gpa.free(shift);
        for (buf.items, 0..) |ch, k| {
            shift[k] = @intCast(expanded.items.len);
            if (ch == '\t') {
                try expanded.appendSlice(gpa, "    ");
            } else {
                try expanded.append(gpa, ch);
            }
        }
        shift[buf.items.len] = @intCast(expanded.items.len);
        for (spans.items) |*sp| {
            sp.start = shift[sp.start];
            sp.end = shift[sp.end];
        }
        buf.deinit(gpa);
        buf = expanded;
    }

    while (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\n') {
        buf.items.len -= 1;
    }
    const final_len: u32 = @intCast(buf.items.len);
    for (spans.items) |*sp| {
        if (sp.start > final_len) sp.start = final_len;
        if (sp.end > final_len) sp.end = final_len;
    }

    const plain_slice: []u8 = if (buf.items.len > 0) try buf.toOwnedSlice(gpa) else blk: {
        buf.deinit(gpa);
        break :blk &.{};
    };
    errdefer if (plain_slice.len > 0) gpa.free(plain_slice);
    const spans_slice: []AnsiSpan = if (spans.items.len > 0) try spans.toOwnedSlice(gpa) else blk: {
        spans.deinit(gpa);
        break :blk &.{};
    };
    return .{
        .plain = plain_slice,
        .spans = spans_slice,
        .exit = code,
        .raw_prefix = false,
        .plain_len = plain_slice.len,
    };
}

/// Bounded per-row LRU cache of parsed tool outputs (plain text + ANSI spans + bash exit code).
/// reference: src/gui/app_tools.odin:25-114 (TOOL_OUT_CACHE_MAX, Tool_Out, Tool_Outs)
pub const TOOL_OUT_CACHE_MAX = 256;

pub fn presentation_label(kind: timeline_file.Presentation) []const u8 {
    return switch (kind) {
        .source => "Code",
        .source_unknown => "Code (no grammar)",
        .source_cut => "Code (highlight limit)",
        .patch => "Patch",
        .patch_cut => "Patch (highlight limit)",
        .stdout => "Command output",
        .stdout_ansi => "Command output (ANSI)",
        .failed => "Failed output",
    };
}

pub const ToolOut = struct {
    kind: ?timeline_file.Presentation = null,
    raw_len: usize = 0,
    raw_hash: u64 = 0,
    expand_tabs: bool = true,
    last_used: u64 = 0,
    output: PlainOutput = .{},

    pub fn deinit(self: *ToolOut, gpa: std.mem.Allocator) void {
        self.output.deinit(gpa);
        self.* = .{};
    }
};

fn prepare_output(
    gpa: std.mem.Allocator,
    tool_name: []const u8,
    raw: []const u8,
    expand_tabs: bool,
    presentation: ?timeline_file.Presentation,
) std.mem.Allocator.Error!PlainOutput {
    const kind = presentation orelse return parse_ansi_plain_opts(gpa, tool_name, raw, expand_tabs);
    switch (kind) {
        .source, .source_cut, .source_unknown => {
            // Source spans index the original bytes, including tabs. Not a terminal stream.
            const body = std.mem.trimEnd(u8, without_guide(raw), "\n");
            return .{ .plain = try gpa.dupe(u8, body), .raw_prefix = true, .plain_len = body.len };
        },
        .stdout_ansi => return parse_ansi_plain_opts(gpa, tool_name, raw, expand_tabs),
        .stdout, .failed, .patch, .patch_cut => {
            var clean = try parse_ansi_plain_opts(gpa, tool_name, raw, expand_tabs);
            gpa.free(clean.spans);
            clean.spans = &.{};
            return clean;
        },
    }
}

pub const ToolOuts = struct {
    entries: std.hash_map.Auto(u32, ToolOut) = .empty,
    clock: u64 = 0,

    pub fn find(self: *const ToolOuts, row: u32) ?*const ToolOut {
        return self.entries.getPtr(row);
    }

    pub fn clear(self: *ToolOuts, gpa: std.mem.Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.deinit(gpa);
        self.entries.clearRetainingCapacity();
        self.clock = 0;
    }

    pub fn deinit(self: *ToolOuts, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.entries.deinit(gpa);
    }

    fn evict_lru(self: *ToolOuts, gpa: std.mem.Allocator) void {
        var oldest_key: ?u32 = null;
        var oldest_tick: u64 = std.math.maxInt(u64);
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.last_used <= oldest_tick) {
                oldest_tick = kv.value_ptr.last_used;
                oldest_key = kv.key_ptr.*;
            }
        }
        if (oldest_key) |key| {
            if (self.entries.fetchRemove(key)) |removed| {
                var entry = removed.value;
                entry.deinit(gpa);
            }
        }
    }

    pub fn get_or_prepare(
        self: *ToolOuts,
        gpa: std.mem.Allocator,
        row: u32,
        tool_name: []const u8,
        raw: []const u8,
        expand_tabs: bool,
        kind: ?timeline_file.Presentation,
    ) std.mem.Allocator.Error!*const ToolOut {
        self.clock +|= 1;
        const tick = self.clock;
        const h = std.hash.Wyhash.hash(0, raw);
        if (self.entries.getPtr(row)) |existing| {
            if (existing.raw_len == raw.len and existing.raw_hash == h and
                existing.expand_tabs == expand_tabs and existing.kind == kind)
            {
                existing.last_used = tick;
                return existing;
            }
            const output = try prepare_output(gpa, tool_name, raw, expand_tabs, kind);
            existing.deinit(gpa);
            existing.* = .{
                .kind = kind,
                .raw_len = raw.len,
                .raw_hash = h,
                .expand_tabs = expand_tabs,
                .last_used = tick,
                .output = output,
            };
            return existing;
        }
        if (self.entries.count() >= TOOL_OUT_CACHE_MAX) self.evict_lru(gpa);
        var prepared: ToolOut = .{
            .kind = kind,
            .raw_len = raw.len,
            .raw_hash = h,
            .expand_tabs = expand_tabs,
            .last_used = tick,
            .output = try prepare_output(gpa, tool_name, raw, expand_tabs, kind),
        };
        errdefer prepared.deinit(gpa);
        try self.entries.put(gpa, row, prepared);
        return self.entries.getPtr(row).?;
    }
};

/// Bounded Lua script display cache: hashes source with exact-source collision guard and
/// enforces both entry count and source byte caps.
/// reference: src/gui/app_tools.odin:678-697 (LUA_INPUT_CACHE_MAX, tool_lua_display)
pub const LUA_INPUT_CACHE_MAX = 64;
pub const LUA_DISPLAY_MAX_BYTES = 64 * 1024;

pub const LuaDisplayEntry = struct {
    source: []u8 = &.{},
    summary: []u8 = &.{},

    pub fn deinit(self: *LuaDisplayEntry, gpa: std.mem.Allocator) void {
        if (self.source.len > 0) gpa.free(self.source);
        if (self.summary.len > 0) gpa.free(self.summary);
        self.* = .{};
    }
};

pub const LuaDisplayCache = struct {
    entries: std.hash_map.Auto(u64, LuaDisplayEntry) = .empty,

    pub fn clear(self: *LuaDisplayCache, gpa: std.mem.Allocator) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.deinit(gpa);
        self.entries.clearRetainingCapacity();
    }

    pub fn deinit(self: *LuaDisplayCache, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.entries.deinit(gpa);
    }

    /// Returns the cached display summary for `source`, or `null` if over the byte cap or on
    /// hash collision with a different source.
    pub fn lookup_or_put(
        self: *LuaDisplayCache,
        gpa: std.mem.Allocator,
        source: []const u8,
        summary: []const u8,
    ) std.mem.Allocator.Error!?[]const u8 {
        if (source.len == 0 or source.len > LUA_DISPLAY_MAX_BYTES) return null;
        const key = std.hash.Wyhash.hash(0x1a0, source);
        if (self.entries.getPtr(key)) |existing| {
            if (!std.mem.eql(u8, existing.source, source)) return null;
            return existing.summary;
        }
        if (self.entries.count() >= LUA_INPUT_CACHE_MAX) self.clear(gpa);
        const owned_src = try gpa.dupe(u8, source);
        errdefer gpa.free(owned_src);
        const capped_sum = summary[0..@min(summary.len, LUA_DISPLAY_MAX_BYTES)];
        const owned_sum = try gpa.dupe(u8, capped_sum);
        errdefer gpa.free(owned_sum);
        try self.entries.put(gpa, key, .{ .source = owned_src, .summary = owned_sum });
        return self.entries.getPtr(key).?.summary;
    }
};

// reference: src/gui/app_compact_live.odin:53
test "tool_row: comm tool visibility and ymir_tool_summary verbs and subjects" {
    try std.testing.expect(is_visible_comm_tool("msg"));
    try std.testing.expect(is_visible_comm_tool("ymir_msg"));
    try std.testing.expect(!is_visible_comm_tool("wait"));
    try std.testing.expect(!is_visible_comm_tool("bash"));

    var sbuf: [256]u8 = undefined;
    const ask_args =
        "{\"to\":\"sup:/Users/x/.ymir/sessions/--p--/a.jsonl\"," ++
        "\"action\":\"call\",\"text\":\"T2 scope question.\"}";
    const asked = ymir_tool_summary("msg", ask_args, .completed, &sbuf);
    try std.testing.expectEqualStrings("Asked", asked.verb);
    try std.testing.expectEqualStrings("orchestrator · T2 scope question.", asked.subject);

    const asking = ymir_tool_summary(
        "ymir_msg",
        "{\"to\":\"sup:/s/a.jsonl\",\"action\":\"call\",\"text\":\"Ready?\"}",
        .running,
        &sbuf,
    );
    try std.testing.expectEqualStrings("Asking", asking.verb);

    const waited = ymir_tool_summary(
        "wait",
        "{\"seconds\":600.0,\"arg\":\"56\",\"for\":\"reply\"}",
        .completed,
        &sbuf,
    );
    try std.testing.expectEqualStrings("Waited for", waited.verb);
    try std.testing.expectEqualStrings("reply #56 · up to 10 min", waited.subject);

    const wait_args = "{\"mail\":true,\"seconds\":30}";
    const waiting = ymir_tool_summary("ymir_wait", wait_args, .running, &sbuf);
    try std.testing.expectEqualStrings("Waiting for", waiting.verb);
    try std.testing.expectEqualStrings("mail · up to 30 s", waiting.subject);
}
