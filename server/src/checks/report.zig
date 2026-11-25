//! Parses the checker output and renders the report that check returns.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Finder = @import("../scout/finder.zig");
const Gate = @import("../runner/agent.zig").Gate;
const line_finder = @import("../scout/line_finder.zig");
const DIAGNOSTICS_MAX = 60;
const RAW_LINES_MAX = 30;
const NOT_RAN_LINES_MAX = 10;
const ENCLOSING_MAX = 10;
const SOURCE_BYTES_MAX = 1024 * 1024;
const SKIPPED_MAX = 8;
/// The most signature bytes in a diagnostic's `[in ...]` context.
const SIGNATURE_BRIEF_MAX = 80;
const SPACE = &std.ascii.whitespace;
const Severity = enum { @"error", warning, note, issue };

const Diagnostic = struct {
    file: []const u8,
    line: u32,
    col: u32,
    severity: Severity,
    message: []const u8,
};

pub const State = struct {
    bad: bool = false,
    shown: u32 = 0,
    diagnostics: usize = 0,
    clean: std.StringArrayHashMapUnmanaged(u32) = .empty,
    definitions: std.StringHashMapUnmanaged([]const Finder.Def) = .empty,
    missing: []const u8 = "",

    pub fn finish(state: *const State, arena: Allocator, writer: *std.ArrayList(u8)) Allocator.Error!void {
        for (state.clean.keys(), state.clean.values()) |id, count| try writer.print(
            arena,
            "{s}: {d} {s} without problems\n",
            .{ id, count, if (count == 1) "folder" else "folders" },
        );
        if (state.missing.len > 0) try writer.print(arena, "hint: \"{s}\" is not declared: lsp symbols query={s} or grep pattern={s} finds a renamed or moved declaration\n", .{ state.missing, state.missing, state.missing });
    }
};

pub const Unit = struct {
    label: []const u8,
    id: []const u8,
    cwd: []const u8,
    root: []const u8,
    argv: []const []const u8,
    text: []const u8,
    code: i32,
    seconds: f64,
    single: bool,
    io: std.Io,
    finder: ?Finder,
    gate: Gate,
};

pub fn unit(arena: Allocator, writer: *std.ArrayList(u8), state: *State, job: Unit) Allocator.Error!void {
    var diagnostics: std.MultiArrayList(Diagnostic) = .empty;
    var lines = std.mem.splitScalar(u8, job.text, '\n');
    var crashed = false;
    var errors: usize = 0;
    var warnings: usize = 0;
    var lint = job.code == 1;
    while (lines.next()) |line| {
        if (parse_line(line)) |diagnostic| {
            try diagnostics.append(arena, diagnostic);
            errors += @intFromBool(diagnostic.severity == .@"error");
            warnings += @intFromBool(diagnostic.severity == .warning);
            lint = lint and lint_finding(diagnostic);
        } else if (!crashed) crashed = contains_any(line, &.{
            "Traceback (most recent call last)", "panic:",   "Segmentation fault", "fatal error",
            "uncaught",                          "Uncaught", "Abort trap",         "core dumped",
        });
    }
    state.diagnostics += diagnostics.len;
    if (diagnostics.len == 0) {
        if (job.code == 0) {
            if (job.single) {
                try writer.print(arena, "{s}: no problems ({d:.1} s)\n", .{ job.label, job.seconds });
            } else {
                const count = try state.clean.getOrPut(arena, job.id);
                if (!count.found_existing) count.value_ptr.* = 0;
                count.value_ptr.* += 1;
            }
            return;
        }
        if (try exit_cause(arena, job.code, job.text)) |why| {
            state.bad = true;
            return not_ran(arena, writer, job.label, job.argv, why, job.text);
        }
    }
    state.bad = state.bad or errors > 0 or (job.code != 0 and !(lint and !crashed and diagnostics.len > 0));
    try writer.print(arena, "{s}: {d} errors, {d} warnings, {d} other (exit {d}, {d:.1} s)\n", .{
        job.label, errors, warnings, diagnostics.len - errors - warnings, job.code, job.seconds,
    });
    if (diagnostics.len == 0) return tail_lines(RAW_LINES_MAX, arena, writer, job.text, "  ");
    var shown: usize = 0;
    for ([_]bool{ true, false }) |error_pass| {
        for (0..diagnostics.len) |i| {
            const diagnostic = diagnostics.get(i);
            if ((diagnostic.severity == .@"error") != error_pass) continue;
            if (state.shown == DIAGNOSTICS_MAX)
                return writer.print(arena, "… {d} more\n", .{diagnostics.len - shown});
            state.shown += 1;
            shown += 1;
            try write_line(arena, writer, state, job, diagnostic);
        }
    }
}

fn write_line(arena: Allocator, writer: *std.ArrayList(u8), state: *State, job: Unit, diagnostic: Diagnostic) Allocator.Error!void {
    const file = try std.fs.path.resolveAlloc(arena, &.{ job.root, diagnostic.file });
    try writer.print(arena, "{s}:{d}:", .{ rel(file, job.cwd), diagnostic.line });
    if (diagnostic.col > 0) try writer.print(arena, "{d}:", .{diagnostic.col});
    if (diagnostic.severity == .@"error") {
        if (state.shown <= ENCLOSING_MAX) {
            if (try enclosing(arena, state, job, file, diagnostic.line)) |definition| {
                const brief = signature_brief(definition);
                if (brief.len > 0) {
                    try writer.print(arena, " [in {t} {s}: {s}", .{
                        definition.kind,
                        definition.name,
                        brief,
                    });
                    if (brief.len < definition.signature.len) try writer.appendSlice(arena, "…");
                    try writer.appendSlice(arena, "]");
                } else {
                    try writer.print(arena, " [in {t} {s}]", .{ definition.kind, definition.name });
                }
            }
        }
        if (state.missing.len == 0) {
            const missing = undeclared_name(diagnostic.message);
            if (missing.len > 0) state.missing = try arena.dupe(u8, missing);
        }
    }
    try writer.print(arena, " {t}: {s}\n", .{ diagnostic.severity, diagnostic.message });
}

fn enclosing(arena: Allocator, state: *State, job: Unit, file: []const u8, line: u32) Allocator.Error!?Finder.Def {
    if (state.definitions.get(file)) |definitions| return Finder.enclosing(definitions, line);
    // Do not read files outside the workspace on the checker's say-so.
    if (std.fs.path.isAbsolute(rel(file, job.cwd))) return null;
    const real = @import("../platform/paths.zig").real_path(arena, job.io, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (std.fs.path.isAbsolute(rel(real, job.cwd))) return null;
    if (try read_refusal(arena, job.gate, real) != null) return null;
    const data = std.Io.Dir.cwd().readFileAlloc(job.io, real, arena, .limited(SOURCE_BYTES_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const parsed = if (job.finder) |finder|
        try finder.defs_with_metadata(arena, file, data)
    else
        null;
    const definitions = parsed orelse if (line_finder.syntax_of(file)) |syntax|
        try line_finder.defs(arena, syntax, data)
    else
        &.{};
    try state.definitions.put(arena, file, definitions);
    return Finder.enclosing(definitions, line);
}

/// The signature of a context line, cut to `SIGNATURE_BRIEF_MAX` bytes at a UTF-8 boundary with
/// the trailing space removed; "" when it says no more than the name. A cut text gets "…".
fn signature_brief(definition: Finder.Def) []const u8 {
    const text = definition.signature;
    if (std.mem.eql(u8, text, definition.name)) return "";
    if (text.len <= SIGNATURE_BRIEF_MAX) return text;
    var end: usize = SIGNATURE_BRIEF_MAX;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return std.mem.trimEnd(u8, text[0..end], SPACE);
}

pub fn read_refusal(arena: Allocator, gate: Gate, path: []const u8) Allocator.Error!?[]const u8 {
    if (gate.check_fn == null) return null;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    return switch (gate.check(.{ .id = "check", .name = "read", .args = args })) {
        .allow => null,
        .deny => |why| try arena.dupe(u8, why),
        .ask => "the check needs approval to read this path",
    };
}

fn parse_line(line: []const u8) ?Diagnostic {
    const text = std.mem.trimEnd(u8, line, SPACE);
    if (text.len == 0 or text[0] == ' ' or text[0] == '\t') return null;
    for (text[1..], 1..) |byte, at| {
        if (byte != '(' and byte != ':') continue;
        const line_digits = end_digits(text, at + 1);
        if (line_digits == at + 1) continue;
        var end = line_digits;
        var column: u32 = 0;
        if (end < text.len and (text[end] == ':' or (byte == '(' and text[end] == ','))) {
            const col_digits = end_digits(text, end + 1);
            if (col_digits > end + 1) {
                column = std.fmt.parseInt(u32, text[end + 1 .. col_digits], 10) catch continue;
                end = col_digits;
            }
        }
        if (byte == '(') {
            if (end == line_digits or end >= text.len or text[end] != ')') continue;
            end += 1;
        } else if (end < text.len and text[end] != ':' and text[end] != ' ') continue;
        const file = text[0..at];
        if (std.mem.find(u8, file, "://") != null or std.mem.findAny(u8, file, " \t") != null) return null;
        if (std.mem.findAny(u8, file, "./\\") == null) return null;
        return .{
            .file = file,
            .line = std.fmt.parseInt(u32, text[at + 1 .. line_digits], 10) catch continue,
            .col = column,
            .severity = severity(std.mem.trimStart(u8, text[end..], ": ")),
            .message = message(std.mem.trimStart(u8, text[end..], ": ")),
        };
    }
    return null;
}

fn end_digits(text: []const u8, start: usize) usize {
    var at = start;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {}
    return at;
}

fn severity(text: []const u8) Severity {
    for ([_][]const u8{ "error", "syntax error", "fatal" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(text, prefix)) return .@"error";
    }
    if (std.ascii.startsWithIgnoreCase(text, "warning")) return .warning;
    for ([_][]const u8{ "note", "info", "hint" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(text, prefix)) return .note;
    }
    return .issue;
}

fn message(text: []const u8) []const u8 {
    for ([_][]const u8{ "Syntax Error:", "syntax error:", "Error:", "error:", "Warning:", "warning:" }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return std.mem.trim(u8, text[prefix.len..], SPACE);
    }
    return text;
}

fn lint_finding(diagnostic: Diagnostic) bool {
    switch (diagnostic.severity) {
        .warning, .note => return true,
        .@"error" => return false,
        .issue => {},
    }
    const text = diagnostic.message;
    var letters: usize = 0;
    while (letters < text.len and std.ascii.isUpper(text[letters])) : (letters += 1) {}
    const end = end_digits(text, letters);
    return letters > 0 and letters <= 4 and end > letters and end - letters <= 4 and
        (end == text.len or text[end] == ' ' or text[end] == ':');
}

fn undeclared_name(text: []const u8) []const u8 {
    for ([_][]const u8{ "Undeclared name: ", "undefined: ", "Cannot find name ", "cannot find value ", "cannot find function ", "Undefined name ", "use of undeclared identifier " }) |prefix| {
        const at = std.mem.find(u8, text, prefix) orelse continue;
        const name = std.mem.trimStart(u8, text[at + prefix.len ..], " '\"`‘");
        var end: usize = 0;
        while (end < name.len and (std.ascii.isAlphanumeric(name[end]) or name[end] == '_' or name[end] == '.')) : (end += 1) {}
        if (end > 0) return name[0..end];
    }
    return "";
}

pub fn rel(path: []const u8, base: []const u8) []const u8 {
    if (std.mem.eql(u8, path, base)) return ".";
    if (path.len > base.len and std.mem.startsWith(u8, path, base)) {
        if (base.len > 0 and std.fs.path.isSep(base[base.len - 1])) return path[base.len..];
        if (std.fs.path.isSep(path[base.len])) return path[base.len + 1 ..];
    }
    return path;
}

pub fn skipped_files(arena: Allocator, writer: *std.ArrayList(u8), files: []const []const u8, cwd: []const u8, user_file: []const u8) Allocator.Error!void {
    if (files.len == 0) return;
    try writer.appendSlice(arena, "no check for: ");
    for (files[0..@min(files.len, SKIPPED_MAX)], 0..) |file, i| {
        if (i > 0) try writer.appendSlice(arena, ", ");
        try writer.appendSlice(arena, rel(file, cwd));
    }
    if (files.len > SKIPPED_MAX) try writer.print(arena, " and {d} more", .{files.len - SKIPPED_MAX});
    try writer.print(arena, " (Settings → Code checks, {s})\n", .{user_file});
}

pub fn not_ran(arena: Allocator, writer: *std.ArrayList(u8), label: []const u8, argv: []const []const u8, why: []const u8, text: []const u8) Allocator.Error!void {
    try writer.print(arena, "{s}: did not run: {s}\n  command: {s}\n", .{ label, why, try std.mem.join(arena, " ", argv) });
    if (std.mem.trim(u8, text, SPACE).len == 0) return;
    try writer.appendSlice(arena, "  last output:\n");
    try tail_lines(NOT_RAN_LINES_MAX, arena, writer, text, "    ");
}

fn tail_lines(comptime cap: usize, arena: Allocator, writer: *std.ArrayList(u8), text: []const u8, prefix: []const u8) Allocator.Error!void {
    var tail: [cap][]const u8 = undefined;
    var count: usize = 0;
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, text, SPACE), '\n');
    while (count < cap) : (count += 1) tail[count] = lines.next() orelse break;
    while (count > 0) {
        count -= 1;
        try writer.print(arena, "{s}{s}\n", .{ prefix, std.mem.trimEnd(u8, tail[count], "\r") });
    }
}

fn exit_cause(arena: Allocator, code: i32, text: []const u8) Allocator.Error!?[]const u8 {
    const lower = try std.ascii.allocLowerString(arena, text);
    if (contains_any(lower, &.{ "no space left on device", "disk full", "disk quota exceeded" }))
        return "machine problem: disk full (no space left on device)";
    if (contains_any(lower, &.{ "cannot allocate memory", "out of memory", "memoryerror" }))
        return "machine problem: out of memory";
    if (code == 127) return "not started: command not found (exit 127)";
    if (code == 126) return if (std.mem.find(u8, lower, "no such file") != null)
        "not started: command not found (exit 126)"
    else
        "not started: permission denied or not executable (exit 126)";
    if (code > 128 and code <= 192) {
        const signal = code - 128;
        const name = switch (signal) {
            1 => "SIGHUP",
            2 => "SIGINT",
            3 => "SIGQUIT",
            4 => "SIGILL",
            5 => "SIGTRAP",
            6 => "SIGABRT",
            8 => "SIGFPE",
            9 => "SIGKILL",
            11 => "SIGSEGV",
            13 => "SIGPIPE",
            14 => "SIGALRM",
            15 => "SIGTERM",
            else => try arena.print("signal {d}", .{signal}),
        };
        return try arena.print("killed by signal {s} (exit {d})", .{ name, code });
    }
    return null;
}

test "an error line names its definition with a signature brief" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = "int long_one(int a, int b, int c, int d, int e, int f, int g, int h, " ++
        "int i, int j, int k, int l, int z)";
    var state: State = .{};
    try state.definitions.put(arena, "/w/a.c", &.{
        .{
            .name = "main",
            .kind = .function,
            .first = 1,
            .last = 1,
            .signature = "int main(void)",
        },
        .{ .name = "bare", .kind = .function, .first = 2, .last = 2, .signature = "bare" },
        .{ .name = "long_one", .kind = .function, .first = 3, .last = 3, .signature = long },
    });
    var writer: std.ArrayList(u8) = .empty;
    try unit(arena, &writer, &state, .{
        .label = "c .",
        .id = "c",
        .cwd = "/w",
        .root = "/w",
        .argv = &.{"cc"},
        .text = "a.c:1:26: error: one\na.c:2:1: error: two\na.c:3:1: error: three\n",
        .code = 1,
        .seconds = 0.5,
        .single = false,
        .io = std.testing.io,
        .finder = null,
        .gate = .{},
    });
    try std.testing.expectEqualStrings(
        "c .: 3 errors, 0 warnings, 0 other (exit 1, 0.5 s)\n" ++
            "a.c:1:26: [in function main: int main(void)] error: one\n" ++
            "a.c:2:1: [in function bare] error: two\n" ++
            "a.c:3:1: [in function long_one: " ++ long[0..79] ++ "…] error: three\n",
        writer.items,
    );
}

fn contains_any(text: []const u8, words: []const []const u8) bool {
    for (words) |word| {
        if (std.mem.find(u8, text, word) != null) return true;
    }
    return false;
}
