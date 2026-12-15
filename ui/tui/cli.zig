//! Unified command-line parser for the `ymir` TUI and CLI binary.
//!
//! No arguments in a TTY launches the interactive TUI. With a prompt, `-p`/`--print`,
//! `@file`/`@image` attachments, `--list-models`, a subcommand, or non-TTY stdio, it runs
//! in CLI mode and exits. All closed sets are Zig enums or tagged unions.

const std = @import("std");
const ymir_client = @import("ymir_client");
const model_match = @import("model_match.zig");

pub const Thinking = ymir_client.status.Thinking;
pub const COST_MAX: f64 = 1_000_000;
pub const ATTACHMENTS_MAX: usize = 64;
pub const PROMPT_PARTS_MAX: usize = 32;

pub const USAGE =
    "usage: ymir [FLAGS] [PROMPT | @FILE ...]\n" ++
    "       ymir -p [PROMPT] [FLAGS] [DIR]\n" ++
    "       ymir <command> [ARGS]\n" ++
    "\n" ++
    "Run with no arguments in a terminal to open the interactive TUI.\n" ++
    "With a prompt, -p, @file, or piped stdin/stdout, runs one prompt and exits.\n" ++
    "\n" ++
    "Commands:\n" ++
    "  usage     Show token and cost usage summary\n" ++
    "  vault     Manage encrypted credentials\n" ++
    "  mcp       Manage MCP servers\n" ++
    "  pool      Manage provider account pools\n" ++
    "  plugin    Manage plugins\n" ++
    "  update    Check for or install updates\n" ++
    "  script    Run a Lua script\n" ++
    "\n" ++
    "Flags:\n" ++
    "  -h, --help                Show this help and exit\n" ++
    "  -v, --version             Show version and exit\n" ++
    "  -p, --print [PROMPT]      Print response and exit (- reads stdin)\n" ++
    "  -c, --continue            Continue the newest session\n" ++
    "  -r, --resume              Open the session picker (interactive only)\n" ++
    "  --session ID              Attach to a specific session\n" ++
    "  --no-session              Run without keeping the session\n" ++
    "  --dir PATH                Project folder (default: current directory)\n" ++
    "  --model SPEC              Model name, fuzzy match, optional :thinking suffix\n" ++
    "  --thinking LEVEL          Thinking effort: adaptive|off|low|medium|high|xhigh\n" ++
    "  --list-models [QUERY]     List available models and exit\n" ++
    "  --mode MODE               Security mode: read-only|ask|auto|full\n" ++
    "  --theme NAME              TUI theme: targino|terminal\n" ++
    "  --output-format FORMAT    Output format: text|json|stream-json\n" ++
    "  --max-cost USD            Stop run when cost reaches USD (exit 3)\n" ++
    "\n" ++
    "Exit codes: 0 done, 1 error, 2 usage, 3 cost cap reached.\n";

pub const Tty = struct {
    stdin: bool = true,
    stdout: bool = true,
};

pub const Subcommand = enum {
    usage,
    vault,
    mcp,
    pool,
    plugin,
    update,
    script,
    auth,
};

pub const OutputFormat = enum { text, json, @"stream-json" };
pub const SecurityMode = enum { @"read-only", ask, auto, full };
pub const Theme = enum(u8) { targino, terminal };

pub const SessionTarget = union(enum) {
    new,
    continue_last,
    resume_picker,
    session: []const u8,
    no_session,
};

pub const SubcommandCall = struct {
    kind: Subcommand,
    args: []const []const u8,
};

pub const ListModels = struct {
    query: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    shared_host: bool = false,
};

pub const TuiLaunch = struct {
    session: SessionTarget = .new,
    folder: []const u8 = ".",
    model: ?[]const u8 = null,
    thinking: ?Thinking = null,
    mode: ?SecurityMode = null,
    theme: ?Theme = null,
    shared_host: bool = false,
};

pub const PrintOptions = struct {
    prompt: ?[]const u8 = null,
    prompt_parts: [PROMPT_PARTS_MAX][]const u8 = undefined,
    prompt_part_count: u8 = 0,
    read_stdin: bool = false,
    attachments: [ATTACHMENTS_MAX][]const u8 = undefined,
    attachment_count: u8 = 0,
    format: OutputFormat = .text,
    mode: ?SecurityMode = null,
    model: ?[]const u8 = null,
    thinking: ?Thinking = null,
    max_cost: ?f64 = null,
    dir: ?[]const u8 = null,
    session: SessionTarget = .new,
    shared_host: bool = false,
    pub fn attachment_slice(self: *const PrintOptions) []const []const u8 {
        return self.attachments[0..self.attachment_count];
    }

    pub fn prompt_part_slice(self: *const PrintOptions) []const []const u8 {
        return self.prompt_parts[0..self.prompt_part_count];
    }
};

pub const Command = union(enum) {
    help,
    version,
    inspect_events,
    subcommand: SubcommandCall,
    list_models: ListModels,
    tui: TuiLaunch,
    print: PrintOptions,
};

pub const ParseError = error{
    MissingValue,
    TwoPrompts,
    BadFormat,
    BadMode,
    BadModel,
    BadThinking,
    BadTheme,
    BadCost,
    UnknownFlag,
    TwoDirs,
    NoPrompt,
    EmptyPrompt,
    EmptyAttachment,
    TooManyAttachments,
    ConflictingSession,
    ResumeNotInteractive,
};

const Flag = enum {
    @"-h",
    @"--help",
    @"-v",
    @"--version",
    @"-p",
    @"--print",
    @"-c",
    @"--continue",
    @"-r",
    @"--resume",
    @"--session",
    @"--no-session",
    @"--dir",
    @"--model",
    @"--thinking",
    @"--list-models",
    @"--mode",
    @"--theme",
    @"--output-format",
    @"--max-cost",
    @"--shared-host",
    @"--inspect-events",
    @"--",
};

/// Returns true when `args` (without program name) explicitly requests print mode (`-p`/`--print`)
/// before `--`. Used by `ymir-server` to delegate `-p` runs.
pub fn wants_print_flag(args: []const []const u8) bool {
    for (args) |arg| {
        const flag = std.meta.stringToEnum(Flag, arg) orelse continue;
        switch (flag) {
            .@"--" => return false,
            .@"-p", .@"--print" => return true,
            else => {},
        }
    }
    return false;
}

/// Parses `args` (without the program name) into a `Command`.
/// `-h`/`--help` and `-v`/`--version` before `--` win over later parse errors, except after a
/// subcommand name (where they pass through to the subcommand).
pub fn parse(args: []const []const u8, tty: Tty) ParseError!Command {
    if (args.len > 0) {
        if (std.meta.stringToEnum(Subcommand, args[0])) |sub| {
            return .{ .subcommand = .{ .kind = sub, .args = args[1..] } };
        }
    }
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const flag = std.meta.stringToEnum(Flag, args[at]) orelse continue;
        switch (flag) {
            .@"--" => break,
            .@"-h", .@"--help" => return .help,
            .@"-v", .@"--version" => return .version,
            .@"--session",
            .@"--dir",
            .@"--model",
            .@"--thinking",
            .@"--mode",
            .@"--theme",
            .@"--output-format",
            .@"--max-cost",
            => at += 1,
            .@"-p", .@"--print" => {
                if (at + 1 < args.len and !is_flag_token(args[at + 1])) at += 1;
            },
            else => {},
        }
    }
    return parse_all(args, tty);
}

/// Parses `args` without letting `-h`/`-v` mask earlier or later parse errors.
pub fn parse_all(args: []const []const u8, tty: Tty) ParseError!Command {
    if (args.len > 0) {
        if (std.meta.stringToEnum(Subcommand, args[0])) |sub| {
            return .{ .subcommand = .{ .kind = sub, .args = args[1..] } };
        }
    }

    var session: SessionTarget = .new;
    var has_session_flag = false;
    var print_mode = false;
    var p_consumed_prompt = false;
    var list_models = false;
    var list_query: ?[]const u8 = null;
    var inspect_events = false;
    var saw_help = false;
    var saw_version = false;

    var prompt: ?[]const u8 = null;
    var prompt_parts: [PROMPT_PARTS_MAX][]const u8 = undefined;
    var prompt_part_count: u8 = 0;
    var read_stdin = false;
    var attachments: [ATTACHMENTS_MAX][]const u8 = undefined;
    var attachment_count: u8 = 0;

    var format: OutputFormat = .text;
    var mode: ?SecurityMode = null;
    var model: ?[]const u8 = null;
    var model_thinking: ?Thinking = null;
    var explicit_thinking: ?Thinking = null;
    var theme: ?Theme = null;
    var max_cost: ?f64 = null;
    var dir: ?[]const u8 = null;
    var shared_host = false;
    var parse_flags = true;
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        const flag = (if (parse_flags) std.meta.stringToEnum(Flag, arg) else null) orelse {
            if (parse_flags and arg.len > 1 and arg[0] == '-') return error.UnknownFlag;
            if (list_models) {
                if (list_query != null) return error.TwoPrompts;
                list_query = arg;
                continue;
            }
            if (parse_flags and arg.len > 0 and arg[0] == '@') {
                const path = arg[1..];
                if (path.len == 0) return error.EmptyAttachment;
                if (attachment_count >= ATTACHMENTS_MAX) return error.TooManyAttachments;
                attachments[attachment_count] = path;
                attachment_count += 1;
                continue;
            }
            if (p_consumed_prompt) {
                if (dir != null) return error.TwoDirs;
                dir = arg;
                continue;
            }
            if (prompt_part_count >= PROMPT_PARTS_MAX) return error.TwoPrompts;
            if (std.mem.trim(u8, arg, " \t\r\n").len == 0) return error.EmptyPrompt;
            prompt_parts[prompt_part_count] = arg;
            prompt_part_count += 1;
            if (prompt_part_count == 1) prompt = arg;
            continue;
        };

        switch (flag) {
            .@"--" => parse_flags = false,
            .@"-h", .@"--help" => saw_help = true,
            .@"-v", .@"--version" => saw_version = true,
            .@"--inspect-events" => {
                if (args.len != 1) return error.ConflictingSession;
                inspect_events = true;
            },
            .@"--list-models" => {
                list_models = true;
                if (idx + 1 < args.len and !is_flag_token(args[idx + 1])) {
                    idx += 1;
                    if (list_query != null) return error.TwoPrompts;
                    list_query = args[idx];
                }
            },
            .@"-c", .@"--continue" => {
                if (has_session_flag) return error.ConflictingSession;
                session = .continue_last;
                has_session_flag = true;
            },
            .@"-r", .@"--resume" => {
                if (has_session_flag) return error.ConflictingSession;
                session = .resume_picker;
                has_session_flag = true;
            },
            .@"--session" => {
                if (has_session_flag) return error.ConflictingSession;
                idx += 1;
                if (idx >= args.len or args[idx].len == 0) return error.MissingValue;
                session = .{ .session = args[idx] };
                has_session_flag = true;
            },
            .@"--no-session" => {
                if (has_session_flag) return error.ConflictingSession;
                session = .no_session;
                has_session_flag = true;
                print_mode = true;
            },
            .@"-p", .@"--print" => {
                if (p_consumed_prompt) return error.TwoPrompts;
                print_mode = true;
                if (idx + 1 < args.len and !is_flag_token(args[idx + 1])) {
                    idx += 1;
                    const value = args[idx];
                    if (value.len == 1 and value[0] == '-') {
                        read_stdin = true;
                    } else {
                        if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.EmptyPrompt;
                        if (prompt_part_count > 0) return error.TwoPrompts;
                        prompt = value;
                        prompt_parts[0] = value;
                        prompt_part_count = 1;
                    }
                    p_consumed_prompt = true;
                }
            },
            .@"--dir" => {
                idx += 1;
                if (idx >= args.len or args[idx].len == 0) return error.MissingValue;
                if (dir != null) return error.TwoDirs;
                dir = args[idx];
            },
            .@"--model" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                const spec = try model_match.parse_spec(args[idx]);
                model = spec.query;
                model_thinking = spec.thinking;
            },
            .@"--thinking" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                explicit_thinking = std.meta.stringToEnum(Thinking, args[idx]) orelse
                    return error.BadThinking;
            },
            .@"--mode" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                mode = std.meta.stringToEnum(SecurityMode, args[idx]) orelse return error.BadMode;
            },
            .@"--theme" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                theme = std.meta.stringToEnum(Theme, args[idx]) orelse return error.BadTheme;
            },
            .@"--output-format" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                format = std.meta.stringToEnum(OutputFormat, args[idx]) orelse
                    return error.BadFormat;
                print_mode = true;
            },
            .@"--max-cost" => {
                idx += 1;
                if (idx >= args.len) return error.MissingValue;
                const cost = std.fmt.parseFloat(f64, args[idx]) catch return error.BadCost;
                if (!(cost > 0) or cost > COST_MAX) return error.BadCost;
                max_cost = cost;
                print_mode = true;
            },
            .@"--shared-host" => shared_host = true,
        }
    }

    if (saw_help) return .help;
    if (saw_version) return .version;
    if (inspect_events) return .inspect_events;
    if (list_models) return .{ .list_models = .{
        .query = list_query,
        .dir = dir,
        .shared_host = shared_host,
    } };

    const thinking = explicit_thinking orelse model_thinking;
    const has_prompt = prompt_part_count > 0;
    const auto_print = !tty.stdin or !tty.stdout;
    const is_print = print_mode or has_prompt or attachment_count > 0 or auto_print;

    if (is_print) {
        if (session == .resume_picker) return error.ResumeNotInteractive;
        if (!tty.stdin) read_stdin = true;
        if (!has_prompt and attachment_count == 0 and !read_stdin) return error.NoPrompt;
        return .{ .print = .{
            .prompt = prompt,
            .prompt_parts = prompt_parts,
            .prompt_part_count = prompt_part_count,
            .read_stdin = read_stdin,
            .attachments = attachments,
            .attachment_count = attachment_count,
            .format = format,
            .mode = mode,
            .model = model,
            .thinking = thinking,
            .max_cost = max_cost,
            .dir = dir,
            .session = session,
            .shared_host = shared_host,
        } };
    }

    return .{ .tui = .{
        .session = session,
        .folder = dir orelse ".",
        .model = model,
        .thinking = thinking,
        .mode = mode,
        .theme = theme,
        .shared_host = shared_host,
    } };
}

fn is_flag_token(arg: []const u8) bool {
    return arg.len > 1 and arg[0] == '-';
}

pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingValue => "a flag without its value",
        error.TwoPrompts => "more than one prompt",
        error.BadFormat => "--output-format is text, json, or stream-json",
        error.BadMode => "--mode is read-only, ask, auto, or full",
        error.BadModel => "--model is a model name or provider/id[:thinking]",
        error.BadThinking => "--thinking is adaptive, off, low, medium, high, or xhigh",
        error.BadTheme => "--theme is targino or terminal",
        error.BadCost => "--max-cost is a number of USD above 0",
        error.UnknownFlag => "unknown flag",
        error.TwoDirs => "more than one directory",
        error.NoPrompt => "a prompt is needed in print mode",
        error.EmptyPrompt => "the prompt is empty",
        error.EmptyAttachment => "@ requires a file path",
        error.TooManyAttachments => "too many @file attachments",
        error.ConflictingSession => "only one of -c, -r, --session, or --no-session may be given",
        error.ResumeNotInteractive => "-r / --resume requires an interactive terminal",
    };
}
