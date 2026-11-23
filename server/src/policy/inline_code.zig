//! The inline-code policy: a bash call that runs inline code, or code on stdin, of a script
//! interpreter (Python, Ruby, Perl, Node, PHP, Lua, Deno, Bun, R) is refused, and the refusal
//! points to codemode. It is a productivity rule, not shell validation: no refusal does not mean
//! that the command is safe. A script that a here-doc of the same command writes and the command
//! then runs is inline code through a file, so it is refused too.
//!
//! The command is read by a walk over the shell text that keeps the bash parse's rules
//! (`bash.zig`: its word breaks, wrappers, shells, assignments and depth limit) and also keeps
//! what that parse drops: comments, here-doc bodies and the commands that only a lenient reading
//! finds. Those loose commands (in a comment, `sh x.sh -c '...'`, a here-doc on a line that names
//! a shell, `command -v name`, the words after `env -S`'s string) are not refused here. Inline
//! code in the project's own language (a marker of that language in the working folder or above
//! it, up to the repository root) checks the project's code and is allowed.

const std = @import("std");
const assert = std.debug.assert;
const bash = @import("bash.zig");
const languages = @import("../settings/languages.zig");

pub const Error = std.mem.Allocator.Error;

/// The audit layer of a refusal.
pub const AUDIT_LAYER = "inline_code";

pub const REFUSAL_HEAD = "Blocked by the agent productivity policy: ";
pub const REFUSAL_TAIL = ". Nothing in this command ran: send its other parts again without the " ++
    "inline code. Do not improvise Python, Ruby, Perl, Node, PHP, Lua, Deno, Bun or R inline " ++
    "or through stdin. Use plain sh for simple commands and native tools or codemode (Lua) " ++
    "with its exposed tools for anything more, e.g. local v=read_json(\"f.json\"), or for v " ++
    "in jsonl(\"f.jsonl\") do ... end, or re.gsub(s,[=[\\d+]=],\"N\") and " ++
    "fmt(\"%-8s %5.1f\",name,x). A new script file written to get around this refusal is " ++
    "the same improvisation. Existing project scripts and module toolchains remain allowed, " ++
    "and so is inline code in the project's own language (a pyproject.toml, setup.py, " ++
    "package.json, Gemfile or composer.json at its root says which). If a capability is " ++
    "missing, explain it.";
pub const EDIT_FILES_FORM =
    "edit_files{glob=..., steps={{find=..., with=..., regex=true, kinds={\"code\"}}}}";

/// The command budget includes assignment-only commands that produce no bash action.
const COMMANDS_MAX: u32 = bash.ACTIONS_MAX;
/// The most texts one walk reads: the command line, `sh -c`, `eval`, `env -S`, `$(...)`,
/// backticks and here-doc bodies.
const WALKS_MAX: u32 = 256;
/// The folders looked at above the working folder for the repository root.
const PROJECT_DEPTH_MAX: u32 = 32;

pub const Context = struct {
    io: std.Io,
    /// The working folder. Not absolute: the project's language is not looked up.
    cwd: []const u8,
    home: []const u8 = "",
    /// The language table in force; null: the built-in table.
    languages: ?*const languages.Table = null,
};

/// The interpreters this policy knows. A new language: a tag here, its name in
/// `INTERPRETER_NAMES`, its command names in `COMMAND_NAMES` and its option rules (`RULES`, or
/// its own function when its options cluster). The tag is the name in the language table's
/// `interpreters`.
pub const Interpreter = enum(u8) { python, ruby, perl, node, php, lua, deno, bun, r };

const INTERPRETER_NAMES = std.EnumArray(Interpreter, []const u8).init(.{
    .python = "Python",
    .ruby = "Ruby",
    .perl = "Perl",
    .node = "Node",
    .php = "PHP",
    .lua = "Lua",
    .deno = "Deno",
    .bun = "Bun",
    .r = "R",
});

/// The command names after their version is cut (`ruby3.3`, `perl5.36`, `lua5.4`); Python
/// has its own test.
const COMMAND_NAMES = std.StaticStringMap(Interpreter).initComptime(.{
    .{ "ruby", .ruby },
    .{ "perl", .perl },
    .{ "node", .node },
    .{ "nodejs", .node },
    .{ "php", .php },
    .{ "lua", .lua },
    .{ "deno", .deno },
    .{ "bun", .bun },
    .{ "Rscript", .r },
});

/// Why a command is refused; the text is made only for the refusal.
const Why = union(enum) {
    inline_code: Interpreter,
    stdin: Interpreter,
    python_inline,
    python_stdin_path,
    python_option_value,
    python_option_form,
    python_dynamic_operand,
    written_script: Interpreter,
};

fn why_text(arena: std.mem.Allocator, why: Why) Error![]const u8 {
    return switch (why) {
        .inline_code => |interpreter| arena.print(
            "recognized inline {s}",
            .{INTERPRETER_NAMES.get(interpreter)},
        ),
        .stdin => |interpreter| arena.print(
            "recognized {s} stdin execution",
            .{INTERPRETER_NAMES.get(interpreter)},
        ),
        .python_inline => "recognized inline Python (-c)",
        .python_stdin_path => "recognized Python stdin script path",
        .python_option_value => "unsupported Python option value",
        .python_option_form => "unsupported Python option form; use an explicit project " ++
            "script or module command",
        .python_dynamic_operand => "unsupported dynamic Python script operand",
        .written_script => |interpreter| arena.print(
            "a {s} script that a here-doc of the same command writes; for one rewrite " ++
                "across files: {s}",
            .{ INTERPRETER_NAMES.get(interpreter), EDIT_FILES_FORM },
        ),
    };
}

/// The refusal of `command`, or null when the policy has no refusal. Texts live in `arena`.
pub fn refusal(arena: std.mem.Allocator, context: Context, command: []const u8) Error!?[]const u8 {
    // A longer command is a hard lock of the bash parse.
    if (command.len > bash.COMMAND_BYTES_MAX) return null;
    if (!names(command)) return null;
    var walker: Walk = .{ .arena = arena };
    try walker.walk(command, 0, false);
    for (walker.commands.items) |found| {
        if (found.loose or found.at >= found.words.len) continue;
        const interpreter = interpreter_of(bash.basename(found.words[found.at])) orelse continue;
        const args = found.words[found.at + 1 ..];
        const arguments_why = switch (interpreter) {
            .python => try python_arguments(arena, context, args),
            .ruby, .perl, .node => script_arguments(interpreter, args),
            .php, .lua, .deno, .bun, .r => rule_arguments(interpreter, args),
        };
        const written = walker.heredoc_files.items;
        const why = arguments_why orelse written_script(interpreter, args, written) orelse continue;
        if (try project_language(arena, context, interpreter)) continue;
        const why_line = try why_text(arena, why);
        return try std.mem.concat(arena, u8, &.{ REFUSAL_HEAD, why_line, REFUSAL_TAIL });
    }
    if (walker.overflow) {
        return REFUSAL_HEAD ++ "the inline-code check exceeded its scan limit" ++ REFUSAL_TAIL;
    }
    return null;
}

/// The prefilter: can an interpreter name be a word of `command`? Quotes, backslashes and a
/// line continuation's newline are skipped, so `py"thon"3`, `pyth\on` and `'perl'` still match.
/// A name built when the command runs (`$PYTHON`) is out of scope either way.
fn names(command: []const u8) bool {
    for (command, 0..) |byte, at| {
        const found = switch (byte) {
            'p' => name_at(command, at, "python") or name_at(command, at, "perl") or
                name_at(command, at, "php"),
            'r' => name_at(command, at, "ruby"),
            'n' => name_at(command, at, "node"),
            'l' => name_at(command, at, "lua"),
            'd' => name_at(command, at, "deno"),
            'b' => name_at(command, at, "bun"),
            'R' => name_at(command, at, "Rscript"),
            else => false,
        };
        if (found) return true;
    }
    return false;
}

fn name_at(text: []const u8, start: usize, name: []const u8) bool {
    assert(text[start] == name[0]);
    var at = start;
    var matched: usize = 0;
    while (matched < name.len and at < text.len) {
        const byte = text[at];
        const joined_line = byte == '\n' and text[at - 1] == '\\';
        if (byte == '\'' or byte == '"' or byte == '\\' or joined_line) {
            at += 1;
        } else if (byte != name[matched]) {
            return false;
        } else {
            at += 1;
            matched += 1;
        }
    }
    return matched == name.len;
}

fn interpreter_of(name: []const u8) ?Interpreter {
    const base = std.mem.trimEnd(u8, name, "0123456789.");
    if (std.mem.eql(u8, base, "python")) {
        // A version starts with a digit: python3.12, not python.x.
        if (name.len == base.len or std.ascii.isDigit(name[base.len])) return .python;
        return null;
    }
    return COMMAND_NAMES.get(base);
}

/// The option rules of the interpreters whose options do not cluster. Not here: `osascript -e`
/// (OS automation, not data work).
const Rule = struct {
    /// Options whose value is code: `-e x`, `-ex`, `--eval=x`.
    inline_options: []const []const u8 = &.{},
    /// Options that take the next word.
    values: []const []const u8 = &.{},
    /// Help, version or server: no stdin script (a later inline option still counts).
    terminal: []const []const u8 = &.{},
    /// A first operand that runs code: `deno eval x`.
    subs: []const []const u8 = &.{},
    /// With no script operand the program runs stdin.
    stdin: bool = false,
};

const RULES = std.EnumArray(Interpreter, Rule).init(.{
    .python = .{},
    .ruby = .{},
    .perl = .{},
    .node = .{},
    .php = .{
        .inline_options = &.{ "-r", "-R", "-B", "-E" },
        .values = &.{ "-c", "-d", "-z", "-t" },
        .terminal = &.{
            "-v",     "--version", "-h",        "--help", "-i",
            "--info", "-m",        "--modules", "-S",
        },
        .stdin = true,
    },
    .lua = .{ .inline_options = &.{"-e"}, .values = &.{"-l"}, .terminal = &.{"-v"}, .stdin = true },
    .deno = .{ .terminal = &.{ "-V", "--version", "-h", "--help" }, .subs = &.{"eval"} },
    .bun = .{
        .inline_options = &.{ "-e", "--eval", "-p", "--print" },
        .terminal = &.{ "-v", "--version", "-h", "--help" },
        .subs = &.{"eval"},
    },
    .r = .{ .inline_options = &.{"-e"}, .terminal = &.{ "--version", "--help" } },
});

fn has_word(list: []const []const u8, word: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, word)) return true;
    }
    return false;
}

/// The same contract as `script_arguments`, from `RULES`.
fn rule_arguments(interpreter: Interpreter, args: []const []const u8) ?Why {
    const rule = RULES.get(interpreter);
    var version = false;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        var arg = args[at];
        const dashes = std.mem.eql(u8, arg, "--");
        if (dashes or std.mem.eql(u8, arg, "-") or !std.mem.startsWith(u8, arg, "-")) {
            // The script operand.
            if (dashes) {
                if (at + 1 == args.len) break;
                arg = args[at + 1];
            }
            if (std.mem.eql(u8, arg, "-")) return .{ .stdin = interpreter };
            return if (has_word(rule.subs, arg)) .{ .inline_code = interpreter } else null;
        }
        for (rule.inline_options) |option| {
            const exact = std.mem.eql(u8, arg, option);
            const joined = option.len == 2 and std.mem.startsWith(u8, arg, option);
            const assigned = arg.len > option.len and std.mem.startsWith(u8, arg, option) and
                arg[option.len] == '=';
            if (exact or joined or assigned) return .{ .inline_code = interpreter };
        }
        if (has_word(rule.terminal, arg)) {
            version = true;
        } else if (has_word(rule.values, arg)) {
            at += 1;
        }
    }
    return if (rule.stdin and !version) .{ .stdin = interpreter } else null;
}

/// The script operand (the first word that is no option) is a file that a here-doc of the same
/// command writes (`cat > "$D/ren.pl" <<'EOF' ... EOF; perl "$D/ren.pl" f`): inline code
/// through a file. A written file that is only a script's data (`python3 tools/x.py in.txt`)
/// is not refused.
fn written_script(
    interpreter: Interpreter,
    args: []const []const u8,
    written: []const []const u8,
) ?Why {
    if (written.len == 0) return null;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "-")) continue;
        if (!has_word(written, arg)) return null;
        return .{ .written_script = interpreter };
    }
    return null;
}

const NodeOption = enum { inline_code, terminal, value };

const NODE_OPTIONS = std.StaticStringMap(NodeOption).initComptime(.{
    .{ "-e", .inline_code },
    .{ "-p", .inline_code },
    .{ "--eval", .inline_code },
    .{ "--print", .inline_code },
    .{ "-v", .terminal },
    .{ "-h", .terminal },
    .{ "-r", .value },
    .{ "--require", .value },
    .{ "--import", .value },
});

/// Ruby, Perl and Node: inline code (`-e` and the like) or code on stdin is refused; a script
/// operand or a help or version option is not.
fn script_arguments(interpreter: Interpreter, args: []const []const u8) ?Why {
    const inline_why: Why = .{ .inline_code = interpreter };
    const stdin_why: Why = .{ .stdin = interpreter };
    var version = false;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.mem.eql(u8, arg, "-")) return stdin_why;
        if (std.mem.eql(u8, arg, "--")) {
            const from_stdin = at + 1 == args.len or std.mem.eql(u8, args[at + 1], "-");
            return if (from_stdin) stdin_why else null;
        }
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "--help")) return null;
        // The script: its arguments are its own.
        if (!std.mem.startsWith(u8, arg, "-")) return null;
        if (interpreter == .node) {
            if (NODE_OPTIONS.get(arg)) |option| switch (option) {
                .inline_code => return inline_why,
                .terminal => return null,
                .value => at += 1,
            };
            const long_form = std.mem.startsWith(u8, arg, "--eval=") or
                std.mem.startsWith(u8, arg, "--print=");
            if (long_form) return inline_why;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) continue;
        // Clustered flags (perl -lne, ruby -ne). A value letter ends the cluster: perl -pie is
        // -i with the backup suffix "e", not inline code.
        const values: []const u8 = if (interpreter == .ruby) "CEFIKrx" else "CDFIMdimx";
        for (arg[1..], 1..) |letter, position| {
            if (letter == 'h' or (letter == 'v' and interpreter == .perl)) return null;
            // ruby -v alone prints the version; with code it runs it.
            if (letter == 'v') version = true;
            if (letter == 'e' or (letter == 'E' and interpreter == .perl)) return inline_why;
            if (std.mem.findScalar(u8, values, letter) != null) {
                const takes_value = std.mem.findScalar(u8, "CEIr", letter) != null;
                if (position + 1 == arg.len and takes_value) at += 1;
                break;
            }
        }
    }
    return if (version) null else stdin_why;
}

const PythonLong = enum { terminal, value };

const PYTHON_LONG = std.StaticStringMap(PythonLong).initComptime(.{
    .{ "--help", .terminal },
    .{ "--version", .terminal },
    .{ "--help-env", .terminal },
    .{ "--help-xoptions", .terminal },
    .{ "--help-all", .terminal },
    .{ "--check-hash-based-pycs", .value },
});

const STDIN_PATHS = std.StaticStringMap(void).initComptime(.{
    .{"/dev/stdin"},
    .{"/dev/fd/0"},
    .{"/proc/self/fd/0"},
});

/// Null means an explicit script or module, or a help or version option: not a promise about
/// what the script does.
fn python_arguments(
    arena: std.mem.Allocator,
    context: Context,
    args: []const []const u8,
) Error!?Why {
    const stdin_why: Why = .{ .stdin = .python };
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        var arg = args[at];
        if (std.mem.eql(u8, arg, "--")) {
            at += 1;
            if (at == args.len) return stdin_why;
            arg = args[at];
        } else if (PYTHON_LONG.get(arg)) |long| switch (long) {
            .terminal => return null,
            .value => {
                if (at + 1 == args.len) return .python_option_value;
                at += 1;
                continue;
            },
        } else if (std.mem.startsWith(u8, arg, "-") and !std.mem.eql(u8, arg, "-")) {
            var position: usize = 1;
            while (position < arg.len) : (position += 1) {
                switch (arg[position]) {
                    // Terminal, even when later words say -c.
                    'h', 'V' => return null,
                    'c' => return .python_inline,
                    // An explicit module toolchain: the arguments belong to it.
                    'm' => return null,
                    'W', 'X' => {
                        if (position + 1 == arg.len) at += 1;
                        if (at >= args.len) return .python_option_value;
                        position = arg.len;
                    },
                    'b', 'B', 'd', 'E', 'i', 'I', 'O', 'P', 'q', 'R', 's', 'S', 'u', 'v', 'x' => {},
                    else => return .python_option_form,
                }
            }
            continue;
        }
        if (std.mem.findAny(u8, arg, "$`*?") != null) return .python_dynamic_operand;
        if (std.mem.eql(u8, arg, "-")) return stdin_why;
        if (try is_stdin_path(arena, context, arg)) return .python_stdin_path;
        // The script: its arguments are not read.
        return null;
    }
    return stdin_why;
}

const STDIN_LINKS_MAX = 40;

/// Check the name before reading any link: the OS can map stdin to a pipe or an unrelated file.
fn is_stdin_path(arena: std.mem.Allocator, context: Context, word: []const u8) Error!bool {
    const operand = std.mem.trim(u8, word, " \t\r\n");
    const base_context: bash.Context = .{ .cwd = context.cwd, .home = context.home };
    const lexical = try bash.resolve_path(arena, base_context, operand);
    if (STDIN_PATHS.has(operand) or STDIN_PATHS.has(lexical)) return true;
    if (@import("builtin").os.tag == .windows) return false;

    // Keep .. in the filesystem walk: a directory link before it can change its parent.
    const path = if (std.fs.path.isAbsolutePosix(operand))
        operand
    else if (std.mem.startsWith(u8, operand, "~/"))
        try std.fs.path.join(arena, &.{ context.home, operand[2..] })
    else if (std.mem.eql(u8, operand, "~"))
        context.home
    else
        try std.fs.path.join(arena, &.{ context.cwd, operand });
    if (!std.fs.path.isAbsolutePosix(path)) return false;
    var pending = path;
    var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (0..STDIN_LINKS_MAX + 1) |links| {
        if (pending.len > std.Io.Dir.max_path_bytes) return false;
        var it = std.mem.tokenizeScalar(u8, pending, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) continue;
            const prefix = pending[0..it.index];
            // A device cannot supply a directory component. Never inspect its link target.
            if (std.mem.eql(u8, part, "stdin") or std.mem.eql(u8, part, "0")) {
                const name = try std.fs.path.resolveAllocPosix(arena, &.{prefix});
                if (STDIN_PATHS.has(name)) return it.rest().len == 0;
            }
            const link = std.Io.Dir.readLinkAbsolute(context.io, prefix, &target);
            const len = link catch |err| switch (err) {
                error.NotLink => continue,
                else => return false,
            };
            if (links == STDIN_LINKS_MAX) return false;
            const base = if (std.fs.path.isAbsolutePosix(target[0..len]))
                "/"
            else
                std.fs.path.dirnamePosix(prefix).?;
            pending = try std.fs.path.join(arena, &.{ base, target[0..len], it.rest() });
            const normalized = try std.fs.path.resolveAllocPosix(arena, &.{pending});
            if (STDIN_PATHS.has(normalized)) return true;
            break;
        } else return false;
    }
    unreachable;
}

/// Is the project at the working folder written in the interpreter's language? One of its
/// markers in the working folder or a folder above it, up to the repository root (the nearest
/// folder with `.git`); outside a repository, in the working folder only. The markers come
/// from the language table in force.
fn project_language(
    arena: std.mem.Allocator,
    context: Context,
    interpreter: Interpreter,
) Error!bool {
    const markers = try interpreter_markers(arena, context.languages, interpreter);
    if (markers.len == 0 or !std.fs.path.isAbsolute(context.cwd)) return false;
    var top = context.cwd;
    var folder = context.cwd;
    for (0..PROJECT_DEPTH_MAX) |_| {
        if (exists(context.io, try arena.print("{s}/.git", .{folder}))) {
            top = folder;
            break;
        }
        folder = std.fs.path.dirname(folder) orelse break;
    }
    folder = context.cwd;
    for (0..PROJECT_DEPTH_MAX + 1) |_| {
        for (markers) |marker| {
            if (exists(context.io, try arena.print("{s}/{s}", .{ folder, marker }))) return true;
        }
        if (std.mem.eql(u8, folder, top)) return false;
        folder = std.fs.path.dirname(folder) orelse return false;
    }
    return false;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

/// The markers of the languages whose `interpreters` hold the interpreter, each once.
fn interpreter_markers(
    arena: std.mem.Allocator,
    in_force: ?*const languages.Table,
    interpreter: Interpreter,
) Error![]const []const u8 {
    const table = if (in_force) |found| found.* else try languages.merge(arena, &.{});
    const name = @tagName(interpreter);
    var out: std.ArrayList([]const u8) = .empty;
    for (table.entries) |entry| {
        const interpreters = try string_list(arena, entry.get("interpreters") orelse continue);
        if (!has_word(interpreters, name)) continue;
        for (try string_list(arena, entry.get("markers") orelse continue)) |marker| {
            if (!has_word(out.items, marker)) try out.append(arena, marker);
        }
    }
    return out.items;
}

/// A JSON array of strings; another value is no list.
fn string_list(arena: std.mem.Allocator, json: []const u8) Error![]const []const u8 {
    const parsed = std.json.parseFromSliceLeaky([]const []const u8, arena, json, .{});
    return parsed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
}

// ---- the walk ----------------------------------------------------------------------------

const Op = enum {
    word,
    comment,
    newline,
    semicolon,
    case_end,
    and_and,
    or_or,
    pipe,
    pipe_all,
    background,
    open,
    close,
    process_out,
    process_in,
    read,
    write,
    append,
    clobber,
    write_all,
    append_all,
    write_dup,
    read_dup,
    read_write,
    heredoc,
    heredoc_tabs,
    herestring,
    /// A here-doc body up to its terminator line.
    body,
    /// A here-doc body whose delimiter is odd (`<<$(x)`, `<<1`): read as loose commands.
    odd_body,
    /// A here-doc body with no terminator line: the rest of the text, read as loose commands.
    open_body,
};

const Token = struct {
    op: Op,
    /// A word with its quotes removed; `$(...)` and backticks stay as written.
    word: []const u8 = "",
    /// A word with no quote or escape (a file descriptor number), or a here-doc body that the
    /// shell expands.
    bare: bool = false,
    start: u32,
    end: u32,
};

/// The operators of two or three bytes, longest first; another operator is its one byte.
const OPERATORS = [_]struct { text: []const u8, op: Op }{
    .{ .text = "&>>", .op = .append_all },
    .{ .text = "<<<", .op = .herestring },
    .{ .text = "<<-", .op = .heredoc_tabs },
    .{ .text = ";;", .op = .case_end },
    .{ .text = "&&", .op = .and_and },
    .{ .text = "||", .op = .or_or },
    .{ .text = "|&", .op = .pipe_all },
    .{ .text = "&>", .op = .write_all },
    .{ .text = ">>", .op = .append },
    .{ .text = ">&", .op = .write_dup },
    .{ .text = ">|", .op = .clobber },
    .{ .text = ">(", .op = .process_out },
    .{ .text = "<<", .op = .heredoc },
    .{ .text = "<&", .op = .read_dup },
    .{ .text = "<>", .op = .read_write },
    .{ .text = "<(", .op = .process_in },
};

fn operator_at(rest: []const u8) struct { Op, usize } {
    for (OPERATORS) |operator| {
        if (std.mem.startsWith(u8, rest, operator.text)) return .{ operator.op, operator.text.len };
    }
    const op: Op = switch (rest[0]) {
        '\n' => .newline,
        ';' => .semicolon,
        '&' => .background,
        '|' => .pipe,
        '(' => .open,
        ')' => .close,
        '<' => .read,
        '>' => .write,
        else => unreachable,
    };
    return .{ op, 1 };
}

const Heredoc = struct {
    /// The terminator, its quotes removed, and its word as written.
    delimiter: []const u8,
    raw: []const u8,
    /// `<<-` strips leading tabs.
    tabs: bool,
    /// A quoted delimiter turns off expansion in the body.
    quoted: bool,
};

fn offset(at: usize) u32 {
    return @intCast(at);
}

/// The tokens of `text`, lenient (any text lexes): here-doc bodies and comments are tokens.
fn lex(arena: std.mem.Allocator, text: []const u8) Error![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var pending: std.ArrayList(Heredoc) = .empty;
    var at: usize = 0;
    var steps: usize = 0;
    while (at < text.len) : (steps += 1) {
        // Each step takes at least one byte.
        assert(steps < text.len);
        switch (text[at]) {
            ' ', '\t', '\r' => {
                at += 1;
                continue;
            },
            '\n', ';', '&', '|', '(', ')', '<', '>' => {
                const op, const size = operator_at(text[at..]);
                const end = offset(at + size);
                try tokens.append(arena, .{ .op = op, .start = offset(at), .end = end });
                at += size;
                if (op == .newline and pending.items.len > 0) {
                    at = try heredoc_bodies(arena, text, at, &pending, &tokens);
                }
                continue;
            },
            // A line continuation between words.
            '\\' => if (at + 1 < text.len and text[at + 1] == '\n') {
                at += 2;
                continue;
            },
            '#' => {
                const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
                const span_end = offset(end);
                try tokens.append(arena, .{ .op = .comment, .start = offset(at), .end = span_end });
                at = end;
                continue;
            },
            else => {},
        }
        const start = at;
        var out: std.ArrayList(u8) = .empty;
        var bare = true;
        while (at < text.len and !ends_word(text[at])) {
            switch (text[at]) {
                '\'' => {
                    bare = false;
                    const close = std.mem.findScalarPos(u8, text, at + 1, '\'') orelse text.len;
                    try out.appendSlice(arena, text[at + 1 .. close]);
                    at = @min(close + 1, text.len);
                },
                '"' => {
                    bare = false;
                    at += 1;
                    while (at < text.len) {
                        const byte = text[at];
                        if (byte == '"') {
                            at += 1;
                            break;
                        }
                        if (byte == '\\' and at + 1 < text.len) {
                            const next = text[at + 1];
                            if (next == '\n') {
                                at += 2;
                            } else if (std.mem.findScalar(u8, "$`\"\\", next) != null) {
                                try out.append(arena, next);
                                at += 2;
                            } else {
                                try out.append(arena, '\\');
                                at += 1;
                            }
                            continue;
                        }
                        if (byte == '$' or byte == '`') {
                            const end = substitution_end(text, at);
                            try out.appendSlice(arena, text[at..end]);
                            at = end;
                            continue;
                        }
                        try out.append(arena, byte);
                        at += 1;
                    }
                },
                '\\' => {
                    bare = false;
                    if (at + 1 >= text.len) {
                        try out.append(arena, '\\');
                        at += 1;
                    } else if (text[at + 1] == '\n') {
                        at += 2;
                    } else {
                        try out.append(arena, text[at + 1]);
                        at += 2;
                    }
                },
                '$', '`' => {
                    const end = substitution_end(text, at);
                    try out.appendSlice(arena, text[at..end]);
                    at = end;
                },
                else => |byte| {
                    try out.append(arena, byte);
                    at += 1;
                },
            }
        }
        try tokens.append(arena, .{
            .op = .word,
            .word = out.items,
            .bare = bare,
            .start = offset(start),
            .end = offset(at),
        });
        const count = tokens.items.len;
        if (count >= 2) switch (tokens.items[count - 2].op) {
            .heredoc, .heredoc_tabs => |op| try pending.append(arena, .{
                .delimiter = out.items,
                .raw = text[start..at],
                .tabs = op == .heredoc_tabs,
                .quoted = !bare,
            }),
            else => {},
        };
    }
    return tokens.items;
}

/// The bodies of the pending here-docs from `text[from..]` (the line after their header), one
/// token each. Returns where lexing goes on: the newline that ends the last terminator line.
fn heredoc_bodies(
    arena: std.mem.Allocator,
    text: []const u8,
    from: usize,
    pending: *std.ArrayList(Heredoc),
    tokens: *std.ArrayList(Token),
) Error!usize {
    defer pending.clearRetainingCapacity();
    var line_start = from;
    var resume_at = from;
    for (pending.items) |heredoc| {
        const start = @min(line_start, text.len);
        while (true) {
            if (line_start >= text.len) {
                try tokens.append(arena, .{
                    .op = .open_body,
                    .start = offset(start),
                    .end = offset(text.len),
                    .bare = !heredoc.quoted,
                });
                return text.len;
            }
            const line_end = std.mem.findScalarPos(u8, text, line_start, '\n') orelse text.len;
            const line = text[line_start..line_end];
            const trimmed = if (heredoc.tabs) std.mem.trimStart(u8, line, "\t") else line;
            if (std.mem.eql(u8, trimmed, heredoc.delimiter)) {
                const tag = delimiter_tag(heredoc.raw);
                const closed = tag.len > 0 and std.mem.eql(u8, tag, heredoc.delimiter);
                const op: Op = if (closed) .body else .odd_body;
                try tokens.append(arena, .{
                    .op = op,
                    .start = offset(start),
                    .end = offset(line_start),
                    .bare = !heredoc.quoted,
                });
                resume_at = line_end;
                line_start = line_end + 1;
                break;
            }
            line_start = line_end + 1;
        }
    }
    return resume_at;
}

/// Where a word ends: a blank or an operator byte. A carriage return inside a word stays in it.
fn ends_word(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn is_word_byte(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphanumeric(byte);
}

/// The terminator a plain delimiter word gives: a quoted word, or a name; empty: none.
fn delimiter_tag(raw: []const u8) []const u8 {
    if (raw.len == 0) return "";
    if (raw[0] == '\'' or raw[0] == '"') {
        const close = std.mem.findScalar(u8, raw[1..], raw[0]) orelse return "";
        return raw[1 .. 1 + close];
    }
    const rest = if (raw[0] == '\\') raw[1..] else raw;
    if (rest.len == 0 or !is_word_byte(rest[0]) or std.ascii.isDigit(rest[0])) return "";
    var end: usize = 0;
    while (end < rest.len and is_word_byte(rest[end])) end += 1;
    return rest[0..end];
}

/// The end of the expansion at `text[at]` (`$(...)`, backticks, `${...}` or `$name`): the
/// index just after it.
fn substitution_end(text: []const u8, at: usize) usize {
    assert(text[at] == '$' or text[at] == '`');
    if (text[at] == '`') {
        const close = std.mem.findScalarPos(u8, text, at + 1, '`') orelse return text.len;
        return close + 1;
    }
    if (at + 1 < text.len and (text[at + 1] == '(' or text[at + 1] == '{')) {
        const open = text[at + 1];
        const close: u8 = if (open == '(') ')' else '}';
        var depth: u32 = 1;
        for (text[at + 2 ..], at + 2..) |byte, position| {
            if (byte == open) {
                depth += 1;
            } else if (byte == close) {
                depth -= 1;
                if (depth == 0) return position + 1;
            }
        }
        return text.len;
    }
    // `$` alone or `$name`: the name's bytes are plain.
    return at + 1;
}

/// One simple command the walk found.
const Command = struct {
    /// The words its program gets: quotes removed, redirections dropped.
    words: []const []const u8,
    /// The command word is `words[at]` (`words.len`: none); before it come assignments,
    /// keywords and wrappers.
    at: u32,
    /// Found only by a lenient reading: the policy does not refuse it.
    loose: bool,
};

const Keyword = enum {
    @"{",
    @"}",
    @"!",
    then,
    do,
    @"else",
    elif,
    @"if",
    @"while",
    until,
    done,
    fi,
    esac,
    function,
};

/// The wrapper options that take the next word.
const VALUE_FLAGS = std.StaticStringMap(void).initComptime(.{
    .{"-I"}, .{"-n"}, .{"-P"}, .{"-L"}, .{"-s"},      .{"-d"},      .{"-E"},             .{"-u"},
    .{"-k"}, .{"-C"}, .{"-S"}, .{"-a"}, .{"--unset"}, .{"--chdir"}, .{"--split-string"},
});

/// The words of a header line that make its here-doc bodies loose commands.
const ShellWord = enum { sh, bash, zsh, dash, ksh, eval, source };

const Head = struct {
    at: usize,
    /// `env -S`'s string and the words after it: env runs them as one command line.
    split: ?[]const u8 = null,
    /// `command -v name` looks the name up; it does not run it.
    lookup: bool = false,
};

/// The command word of a simple command: after assignments, keywords and wrappers with their
/// options (matched by base name: `/usr/bin/env`).
fn command_head(arena: std.mem.Allocator, words: []const []const u8) Error!Head {
    var head: Head = .{ .at = 0 };
    var at: usize = 0;
    while (at < words.len) {
        const word = words[at];
        if (std.meta.stringToEnum(Keyword, word)) |keyword| {
            at += if (keyword == .function) 2 else 1;
            continue;
        }
        if (bash.is_assignment(word)) {
            at += 1;
            continue;
        }
        const wrapper = bash.Program.of(bash.basename(word)) orelse break;
        if (!wrapper.is_wrapper()) break;
        at += 1;
        while (at < words.len) {
            const flag = words[at];
            const digit = flag.len > 0 and std.ascii.isDigit(flag[0]);
            const is_option = std.mem.startsWith(u8, flag, "-") or digit;
            if (!is_option) break;
            if (wrapper == .env and head.split == null) {
                head.split = try env_split(arena, flag, words[at + 1 ..]);
            }
            const lookup_flag = std.meta.stringToEnum(enum { @"-v", @"-V" }, flag) != null;
            if (wrapper == .command and lookup_flag) head.lookup = true;
            at += if (VALUE_FLAGS.has(flag)) 2 else 1;
        }
    }
    head.at = @min(at, words.len);
    return head;
}

fn env_split(
    arena: std.mem.Allocator,
    flag: []const u8,
    after: []const []const u8,
) Error!?[]const u8 {
    const rest = try std.mem.join(arena, " ", after);
    if (std.meta.stringToEnum(enum { @"-S", @"--split-string" }, flag) != null) {
        return if (after.len > 0) rest else null;
    }
    const prefix = "--split-string=";
    if (std.mem.startsWith(u8, flag, prefix)) {
        return try std.mem.concat(arena, u8, &.{ flag[prefix.len..], " ", rest });
    }
    if (std.mem.startsWith(u8, flag, "-S") and flag.len > 2) {
        return try std.mem.concat(arena, u8, &.{ flag[2..], " ", rest });
    }
    return null;
}

/// Every simple command of a text, with the commands inside `sh -c '...'`, `eval ...`,
/// `env -S '...'`, `$(...)`, backticks and here-doc bodies fed to a shell. Here-doc bodies:
/// commands when their command is a shell that reads its script from stdin; loose commands
/// when their header line holds a shell word (`cat <<EOF | sh`), their delimiter is odd
/// (`<<$(x)`, `<<1`) or no terminator line follows; else data, with its `$(...)` and
/// backticks walked when the delimiter is not quoted (the shell expands them). Loose too:
/// `$(...)` in comments and in here-doc delimiters, a `-c` script after a shell's operand
/// (`sh x.sh -c '...'`), the words after `env -S`'s string, `command -v name`.
const Walk = struct {
    arena: std.mem.Allocator,
    commands: std.ArrayList(Command) = .empty,
    /// The redirect targets of a command with a here-doc (`cat > f.pl <<'EOF'`): files that
    /// hold text the command gives.
    heredoc_files: std.ArrayList([]const u8) = .empty,
    walks: u32 = 0,
    overflow: bool = false,

    fn walk(walker: *Walk, text: []const u8, depth: u32, loose: bool) Error!void {
        // Past the bash parse's depth, that parse locks the command: nothing to add here.
        if (depth >= bash.DEPTH_MAX) return;
        if (walker.walks >= WALKS_MAX) {
            walker.overflow = true;
            return;
        }
        walker.walks += 1;
        const arena = walker.arena;
        const tokens = try lex(arena, text);
        var words: std.ArrayList([]const u8) = .empty;
        // Per here-doc, in order: its command is a shell that reads the body as its script.
        var owners: std.ArrayList(bool) = .empty;
        // This command's `>`, `>>`, `>|`, `&>` and `&>>` targets.
        var targets: std.ArrayList([]const u8) = .empty;
        var next_owner: usize = 0;
        var heredocs: u32 = 0;
        var line: usize = 0;
        var header: []const u8 = "";
        var index: usize = 0;
        while (index < tokens.len) : (index += 1) {
            if (walker.overflow) return;
            const token = tokens[index];
            switch (token.op) {
                .word => {
                    try walker.scan(text[token.start..token.end], depth, loose);
                    if (words.items.len == bash.WORDS_MAX) {
                        walker.overflow = true;
                        return;
                    }
                    try words.append(arena, token.word);
                },
                .comment => try walker.scan(text[token.start..token.end], depth, true),
                .body, .odd_body, .open_body => {
                    const body = text[token.start..token.end];
                    const owner = next_owner < owners.items.len and owners.items[next_owner];
                    next_owner += 1;
                    line = token.end;
                    if (owner) {
                        try walker.walk(body, depth + 1, loose);
                    } else if (token.op != .body or shell_line(header)) {
                        try walker.walk(body, depth + 1, true);
                    } else if (token.bare) {
                        try walker.scan(body, depth, loose);
                    }
                },
                .read,
                .write,
                .append,
                .clobber,
                .write_all,
                .append_all,
                .write_dup,
                .read_dup,
                .read_write,
                .heredoc,
                .heredoc_tabs,
                .herestring,
                => {
                    // The target is no argument; an adjacent descriptor (2>x) goes too.
                    if (index > 0) {
                        const before = tokens[index - 1];
                        const adjacent = before.op == .word and before.end == token.start;
                        const descriptor = adjacent and before.bare and
                            std.mem.trimStart(u8, before.word, "0123456789").len == 0;
                        if (descriptor and words.items.len > 0) _ = words.pop();
                    }
                    const heredoc = token.op == .heredoc or token.op == .heredoc_tabs;
                    if (heredoc) heredocs += 1;
                    if (index + 1 < tokens.len and tokens[index + 1].op == .word) {
                        index += 1;
                        const target = tokens[index];
                        switch (token.op) {
                            .write,
                            .append,
                            .clobber,
                            .write_all,
                            .append_all,
                            => try targets.append(arena, target.word),
                            else => {},
                        }
                        // A here-doc delimiter is not expanded.
                        try walker.scan(text[target.start..target.end], depth, loose or heredoc);
                    }
                },
                .newline,
                .semicolon,
                .case_end,
                .and_and,
                .or_or,
                .pipe,
                .pipe_all,
                .background,
                .open,
                .close,
                .process_out,
                .process_in,
                => {
                    const stdin = try walker.command(words.items, depth, loose);
                    for (0..heredocs) |_| try owners.append(arena, stdin);
                    if (heredocs > 0) try walker.heredoc_files.appendSlice(arena, targets.items);
                    words = .empty;
                    targets.clearRetainingCapacity();
                    heredocs = 0;
                    if (token.op == .newline) {
                        header = text[@min(line, token.start)..token.start];
                        line = token.end;
                    }
                },
            }
        }
        _ = try walker.command(words.items, depth, loose);
        if (heredocs > 0) try walker.heredoc_files.appendSlice(arena, targets.items);
    }

    /// Records one simple command and walks what it runs: `env -S`'s string, `eval`'s words,
    /// a shell's `-c` script. True for a shell that reads its script from stdin (no `-c`, no
    /// operand).
    fn command(walker: *Walk, words: []const []const u8, depth: u32, loose: bool) Error!bool {
        if (words.len == 0) return false;
        if (walker.commands.items.len >= COMMANDS_MAX) {
            walker.overflow = true;
            return false;
        }
        const head = try command_head(walker.arena, words);
        if (head.split) |split| {
            try walker.walk(split, depth + 1, loose);
            // The nested walk can consume the last command slot.
            if (walker.commands.items.len >= COMMANDS_MAX) {
                walker.overflow = true;
                return false;
            }
        }
        try walker.commands.append(walker.arena, .{
            .words = words,
            .at = @intCast(head.at),
            .loose = loose or head.lookup or head.split != null,
        });
        if (head.at >= words.len) return false;
        const args = words[head.at + 1 ..];
        const program = bash.Program.of(bash.basename(words[head.at])) orelse return false;
        switch (program) {
            .eval => {
                try walker.walk(try std.mem.join(walker.arena, " ", args), depth + 1, loose);
                return false;
            },
            .sh, .bash, .zsh, .dash, .ksh => {},
            else => return false,
        }
        var operand = false;
        var at: usize = 0;
        while (at < args.len) : (at += 1) {
            const arg = args[at];
            const set_option = arg.len == 2 and (arg[0] == '-' or arg[0] == '+') and
                (arg[1] == 'o' or arg[1] == 'O');
            if (set_option and at + 1 < args.len and !std.mem.startsWith(u8, args[at + 1], "-")) {
                // -o pipefail
                at += 1;
            } else if (arg.len > 1 and arg[0] == '-' and arg[1] != '-' and
                std.mem.findScalar(u8, arg, 'c') != null)
            {
                // After an operand, -c is the script's own option.
                if (at + 1 < args.len) try walker.walk(args[at + 1], depth + 1, loose or operand);
                return false;
            } else if (std.mem.eql(u8, arg, "--") or arg.len == 0 or
                (arg[0] != '-' and arg[0] != '+'))
            {
                operand = true;
            }
        }
        return !operand;
    }

    /// Walks the `$(...)` and backticks of a word, a comment or a here-doc body: outside single
    /// quotes, `\$` stays plain.
    fn scan(walker: *Walk, raw: []const u8, depth: u32, loose: bool) Error!void {
        if (std.mem.findAny(u8, raw, "$`") == null) return;
        var quote: u8 = 0;
        var at: usize = 0;
        while (at < raw.len) : (at += 1) {
            const byte = raw[at];
            if (quote == '\'') {
                if (byte == quote) quote = 0;
            } else if (byte == '\\') {
                at += 1;
            } else if (byte == '\'' and quote == 0) {
                quote = byte;
            } else if (byte == '"') {
                quote = if (quote == '"') 0 else '"';
            } else if (byte == '$' and at + 1 < raw.len and raw[at + 1] == '(') {
                const end = substitution_end(raw, at);
                const inner = if (raw[end - 1] == ')')
                    raw[at + 2 .. @max(end - 1, at + 2)]
                else
                    raw[at + 2 .. end];
                try walker.walk(inner, depth + 1, loose);
                at = end - 1;
            } else if (byte == '`') {
                var end = at + 1;
                while (end < raw.len and raw[end] != '`') {
                    if (raw[end] == '\\') end += 1;
                    end += 1;
                }
                try walker.walk(raw[at + 1 .. @min(end, raw.len)], depth + 1, loose);
                at = end;
            }
        }
    }
};

/// A header line that holds a shell word: its here-doc bodies are loose commands.
fn shell_line(line: []const u8) bool {
    var at: usize = 0;
    while (at < line.len) {
        var end = at;
        while (end < line.len and is_word_byte(line[end])) end += 1;
        if (end == at) {
            at += 1;
            continue;
        }
        if (std.meta.stringToEnum(ShellWord, line[at..end]) != null) return true;
        at = end;
    }
    return false;
}

const testing = std.testing;

/// A working folder with no marker and no repository above it.
const NO_PROJECT = "/nonexistent/ymir-inline-code";

fn expect_cases(cases: []const []const u8, cwd: []const u8, prefix: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |command| {
        const got = try refusal(arena, .{ .io = testing.io, .cwd = cwd }, command);
        if (prefix) |want| {
            const text = got orelse {
                std.debug.print("not refused: {s}\n", .{command});
                return error.TestExpectedRefusal;
            };
            if (!std.mem.startsWith(u8, text, want)) {
                std.debug.print("{s}: {s}\n", .{ command, text });
                return error.TestUnexpectedRefusal;
            }
        } else if (got) |text| {
            std.debug.print("refused: {s}: {s}\n", .{ command, text });
            return error.TestUnexpectedRefusal;
        }
    }
}

// An inert interpreter name selects the policy walk. At the limit the whole input fits;
// one more unit must not turn an incomplete walk into an allow decision.
fn expect_walk_limit(prefix: []const u8, unit: []const u8, count: u32) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: Context = .{ .io = testing.io, .cwd = NO_PROJECT };
    var input: std.ArrayList(u8) = .empty;
    try input.appendSlice(arena, prefix);
    for (0..count) |_| try input.appendSlice(arena, unit);
    try testing.expectEqual(null, try refusal(arena, context, input.items));
    try input.appendSlice(arena, unit);
    try testing.expect((try refusal(arena, context, input.items)) != null);
}

test "inline code: walk limit for commands" {
    try expect_walk_limit("# python\n", "X=1;", COMMANDS_MAX);
}

test "inline code: walk limit for nested texts" {
    // Empty bodies count as walks without consuming the command budget.
    try expect_walk_limit("# python\n", "b\\ash <<E\nE\n", WALKS_MAX - 1);
}

test "inline code: walk limit for words" {
    try expect_walk_limit("echo python", " x", bash.WORDS_MAX - 2);
}

test "inline code: Ruby, Perl and Node scripts" {
    try expect_cases(&.{
        "ruby -e 'puts 1'",
        "ruby -rjson -e x",
        "ruby -r json -e x",
        "ruby3.3 -ne x f",
        "ruby",
        "ruby -",
        "cat f | ruby",
        "ruby -v -e x",
        "ruby <<'RB'\nputs 1\nRB",
        "bash -lc 'ruby -e x'",
        "echo \"$(ruby -e x)\"",
        "perl -e x",
        "perl -lne x f",
        "perl -E x",
        "perl -pi -e x f",
        "perl -I lib -e x",
        "perl5.36 -ane x",
        "perl < x.pl",
        "node -e x",
        "node -p x",
        "node --eval=x",
        "node --print x",
        "nodejs -r m -e x",
        "node",
        "node -",
        "env -i node -e x",
    }, NO_PROJECT, REFUSAL_HEAD);
    try expect_cases(&.{
        "ruby tools/x.rb -e y",
        "ruby -v",
        "ruby --version",
        "ruby -c tools/x.rb",
        "perl -v",
        "perl -pie f",
        "perl tools/x.pl -e y",
        "node tools/x.mjs -e y",
        "node -v",
        "node --check x.js",
        "node -- x.js",
        "rubocop -e",
        "nodemon -e js",
        "grep -e ruby f",
        "echo node -e x",
    }, NO_PROJECT, null);
}

test "inline code: a script that a here-doc of the same command writes and runs" {
    // A worker wrote a Perl rename this way (2026-11-22). A written file that is only data, a
    // project script and a here-doc file that nothing runs are not refused.
    const scripts = [_][]const u8{
        "cat > \"$D/ren.pl\" <<'EOF'\nprint 1;\nEOF\n" ++
            "for f in a b; do perl \"$D/ren.pl\" \"$f\" > \"$D/t\"; done",
        "cat <<'EOF' > /tmp/x.py\nprint(1)\nEOF\npython3 /tmp/x.py",
        "mkdir -p d && cat >d/x.rb <<EOF\nputs 1\nEOF\nruby -w d/x.rb",
    };
    try expect_cases(&scripts, NO_PROJECT, REFUSAL_HEAD ++ "a ");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const context: Context = .{ .io = testing.io, .cwd = NO_PROJECT };
    // Each refusal names the one rewrite across files.
    const form = "edit_files{glob=..., steps={{find=..., with=..., regex=true, kinds={\"code\"}}}}";
    for (scripts) |script| {
        const named = (try refusal(arena_state.allocator(), context, script)).?;
        try testing.expect(std.mem.find(u8, named, form) != null);
    }
    const written = scripts[1];
    const text = (try refusal(arena_state.allocator(), context, written)).?;
    try testing.expectEqualStrings(REFUSAL_HEAD ++ "a Python script that a here-doc of the same " ++
        "command writes; for one rewrite across files: " ++ EDIT_FILES_FORM ++ REFUSAL_TAIL, text);
    try expect_cases(&.{
        "cat > in.txt <<'EOF'\ndata\nEOF\npython3 tools/x.py in.txt",
        "cat > x.pl <<'EOF'\nprint 1;\nEOF",
        "echo 1 > x.pl\nperl x.pl",
        "perl tools/ren.pl f",
    }, NO_PROJECT, null);
}

test "inline code: Python" {
    try expect_cases(&.{
        "python -c 'print(1)'",
        "python3 -cprint(1)",
        "python3.12 -Ic 'print(1)'",
        "'/usr/bin/python3' -uc 'print(1)'",
        "python -",
        "python -- -",
        "python",
        "python3 -I",
        "python3 <<'EOF'\nprint(1)\nEOF",
        "python3 - <<-EOF\n\tprint(1)\n\tEOF",
        "printf 'print(1)' | python3",
        "python3 /dev/stdin",
        "python3 /dev/fd/0",
        "python3 /proc/self/fd/0",
        "X=1 /usr/bin/env -i --unset NAME python3 -c x",
        "env -u NAME python3 -c x",
        "env --unset=NAME -- python3 -c x",
        "env -S 'python3 -c x'",
        "env --split-string 'python3 -c x'",
        "command -- python3 -c x",
        "exec python3 -c x",
        "nohup python3 -c x",
        "echo ok && python3 -c x",
        "(python3 -c x)",
        "echo ok\npython3 -c x",
        "echo ok; python3 -c x",
        "bash -lc 'python3 -c x'",
        "eval 'python3 -c x'",
        "echo \"$(python3 -c x)\"",
        "echo `python3 -c x`",
        "python3 -W ignore -X dev -c x",
        "python3 -Wignore -Xdev -c x",
        "echo ok > \"$(python3 -c x)\"",
        "python3 --unknown script.py",
        "python3 \"$SCRIPT\"",
        "printf '%s\\n' '<<EOF'\npython3 -c x\nEOF",
    }, NO_PROJECT, REFUSAL_HEAD);
    try expect_cases(&.{
        "python3 tools/project.py -c x",
        "python3 'tools/project utility.py'",
        "python3 -I -W ignore -X dev tools/x.py",
        "python3 \"2\">out",
        "python3 \\2>out",
        "echo ok &> python3",
        "echo ok &>> python3",
        "python3 -- -c",
        "python3 -m pytest -c config",
        "python3 -Im build",
        "pytest -c config",
        "python3 -h -c x",
        "python3 --version -c x",
        "python3 -V",
        "python3 --check-hash-based-pycs always tools/x.py",
        "printf '%s' 'python3 -c x'",
        "grep python3 notes.txt",
        "echo python3",
        "echo ok # $(python3 -c x)",
        "echo \"\\$(python3 -c x)\"",
        "echo '$(python3 -c x)'",
        "sh script.sh -c 'python3 -c x'",
        "cat <<$(python3 -c x)\nliteral body\n$(python3 -c x)",
        "cat <<'EOF'\npython3 -c x\nEOF",
        "printf '%s' bash <<'EOF'\npython3 -c x\nEOF",
        "env -u NAME python3 script.py -c x",
        "command python3 -m pytest",
        "git status --short",
        "odin check src",
    }, NO_PROJECT, null);
    // Scope limits, not verdicts that these are safe.
    try expect_cases(&.{ "$PYTHON -c x", "wrapper python3 -c x" }, NO_PROJECT, null);
}

test "inline code: stdin path metadata" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const context: Context = .{ .io = testing.io, .cwd = root };
    try tmp.dir.symLink(testing.io, "/proc/self/fd", "devices", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, "./devices", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(testing.io, "cycle", "cycle", .{});
    try testing.expect(try is_stdin_path(arena, context, "alias/0"));
    try testing.expect(try is_stdin_path(arena, context, "/dev/./fd/../stdin"));
    try testing.expect(!try is_stdin_path(arena, context, "alias/1"));
    try testing.expect(!try is_stdin_path(arena, context, "cycle"));
}

test "inline code: the project's own language is allowed, up to the repository root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "repo/.git");
    try tmp.dir.createDirPath(testing.io, "repo/tests");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/setup.py", .data = "" });
    try tmp.dir.createDirPath(testing.io, "outer/inner/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outer/package.json", .data = "{}" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const repo = try arena.print("{s}/repo", .{root});
    const sub = try arena.print("{s}/repo/tests", .{root});
    const outer = try arena.print("{s}/outer", .{root});
    const inner = try arena.print("{s}/outer/inner", .{root});
    const cases = [_]struct { command: []const u8, cwd: []const u8, allowed: bool }{
        .{ .command = "python3 -c 'import django; print(1)'", .cwd = repo, .allowed = true },
        // A marker above the working folder, inside the repository.
        .{
            .command = "cd tests && python runtests.py x; python -c \"import django\"",
            .cwd = sub,
            .allowed = true,
        },
        // Not the project's language.
        .{ .command = "perl -pi -e 's/a/b/' f", .cwd = repo, .allowed = false },
        .{ .command = "node -e x", .cwd = repo, .allowed = false },
        .{ .command = "node -e x", .cwd = outer, .allowed = true },
        // The repository inner has no package.json; a marker above it does not count.
        .{ .command = "node -e x", .cwd = inner, .allowed = false },
        .{ .command = "lua -e x", .cwd = repo, .allowed = false },
    };
    for (cases) |case| {
        const got = try refusal(arena, .{ .io = testing.io, .cwd = case.cwd }, case.command);
        try testing.expectEqual(case.allowed, got == null);
        if (got) |text| {
            try testing.expect(std.mem.find(u8, text, "Nothing in this command ran") != null);
        }
    }
    // A symlink to stdin is a stdin script.
    try tmp.dir.symLink(testing.io, "/dev/stdin", "stdin.py", .{});
    const at_root: Context = .{ .io = testing.io, .cwd = root };
    try testing.expect(try refusal(arena, at_root, "python3 ./stdin.py") != null);
}

test "inline code: the walk, the prefilter and the rule-table interpreters" {
    try expect_cases(&.{
        // Quoting tricks: the prefilter skips quotes and backslashes before it looks for a name.
        "py\"thon\"3 -c x",
        "pyth\\on3 -c x",
        "'perl' -e x",
        "pyth\\\non3 -c x",
        "\"no\"de -e x",
        "eval \"py\"\"thon3 -c x\"",
        // Shells that read a here-doc, here-doc bodies that the shell expands, wrappers.
        "bash <<EOF\npython3 -c x\nEOF",
        "bash -s <<'EOF'\nruby -e x\nEOF",
        "cat <<EOF\n$(python3 -c x)\nEOF",
        "timeout 5 python3 -c x",
        "if python3 -c x; then :; fi",
        "{ node -e x; }",
        "xargs -I{} python3 -c x",
        "time perl -e x",
        "bash -o pipefail -c 'python3 -c x'",
        "env --split-string='python3 -c x'",
        "env -Spython3 -c x",
        "env -S 'python3' -c x",
        "/opt/x/env FOO=1 python3 -c x",
        // The rule-table interpreters.
        "php -r 'echo 1;'",
        "php -r'echo 1;'",
        "php -B x -R y",
        "php",
        "echo x | php",
        "php -- -",
        "lua -e 'print(1)'",
        "lua5.4 -eprint(1)",
        "lua -",
        "lua",
        "lua -v -e x",
        "lua -l m -e x",
        "deno eval 'console.log(1)'",
        "bun -e x",
        "bun --eval=x",
        "bun -p x",
        "bun eval x",
        "Rscript -e 1",
        "Rscript --vanilla -e 1",
        "Rscript -",
    }, NO_PROJECT, REFUSAL_HEAD);
    try expect_cases(&.{
        "php tools/x.php -r y",
        "php --version",
        "php -v",
        "php -l x.php",
        "php -S localhost:8000",
        "php -d memory_limit=1G vendor/bin/phpunit",
        "php artisan migrate",
        "lua tools/x.lua -e y",
        "lua -v",
        "luacheck src",
        "deno run x.ts",
        "deno --version",
        "deno",
        "bun run build",
        "bun x.ts",
        "bun --version",
        "bun",
        "Rscript x.R -e y",
        "Rscript --version",
        "Rscript",
        "osascript -e 'display notification \"x\"'",
        "command -v python3",
        "command -V node",
        "cat <<'EOF'\n$(python3 -c x)\nEOF",
        "echo ok # `python3 -c x`",
        "sh -- script.sh -c 'python3 -c x'",
        "env -S 'echo' python3 -c x",
        "ls src | grep lua",
        "git log --grep=python",
    }, NO_PROJECT, null);
}

test "inline code: past the bash parse's depth the walk stops, and that parse locks the command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The command line is depth 0; depth 4 is read, depth 5 locks.
    try testing.expectEqual(@as(u32, 5), bash.DEPTH_MAX);
    var command: std.ArrayList(u8) = .empty;
    for (0..4) |_| try command.appendSlice(arena, "eval ");
    try command.appendSlice(arena, "python3 -c x");
    // One level less than the limit: the walk reaches the code.
    const context: Context = .{ .io = testing.io, .cwd = NO_PROJECT };
    try testing.expect(try refusal(arena, context, command.items) != null);
    const parsed = try bash.parse(arena, command.items, .{ .cwd = NO_PROJECT });
    try testing.expect(parsed.hard_lock == null);
    const deep = try std.mem.concat(arena, u8, &.{ "eval ", command.items });
    try testing.expect(try refusal(arena, .{ .io = testing.io, .cwd = NO_PROJECT }, deep) == null);
    try testing.expect((try bash.parse(arena, deep, .{ .cwd = NO_PROJECT })).hard_lock != null);
}
