//! The bash tool and the check runner over the process thread: a command in a shell of the
//! sandbox profile, its time limit, its interrupt, background jobs and the result the model
//! reads (a cleaned preview of the output, the spill file of a cut output, the end).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const model_text = @import("model_text.zig");
const outcome = @import("outcome.zig");
const cap = @import("cap.zig");
const Spill = @import("spill.zig").Spill;
const Procs = @import("procs.zig");
const guard = @import("../sandbox/guard.zig");
const bash_facts = @import("bash_facts.zig");
const ChangedFiles = @import("changed_files.zig");
const bash_known = @import("bash_known.zig");
const proc_stacks = @import("../platform/proc_stacks.zig");

const Result = catalog.Result;
const Args = files.Args;

pub const TIMEOUT_S_DEFAULT: u32 = bash_facts.TIMEOUT_S_DEFAULT;
pub const TIMEOUT_S_MAX: u32 = 3600;
/// The longest wait on a job in one call.
pub const WAIT_S_MAX: u32 = 600;
comptime {
    // A command's own time limit ends it before a wait with no limit gives up.
    assert(@as(u64, TIMEOUT_S_MAX) * std.time.ns_per_s < Procs.WAIT_NS_MAX);
}
/// A kill waits this long for the job's end.
const KILL_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// The bash tool's text when the machine has no bash (Windows without Git Bash).
pub const NO_BASH = "no bash on this machine; use tools.pwsh";
const KILL_REASON = "the call asked to kill the job";
pub const Presentation = enum { direct, script };

const INHERITED_SANDBOX_NOTICE =
    "ymir: no OS sandbox here (already inside a sandbox (its rules apply)): " ++
    "bash runs with the user's rights; the hard locks and the mode still apply.\n";

/// The word of each end state in a job read (bash job=ID) and its status read: the words the
/// model reads (running, ended, timeout, cancelled). The state stays an enum inside.
pub const JOB_STATE_WORDS = std.EnumArray(outcome.State, []const u8).init(.{
    .passed = "ended",
    .failed = "ended",
    .not_started = "ended",
    .killed = "cancelled",
    .timed_out = "timeout",
    .interrupted = "cancelled",
    .machine_error = "ended",
});

/// No result counts: the bash tool reports an end, not a test run.
const NO_COUNTS: outcome.Parser = .{ .parse_fn = no_counts };

fn no_counts(_: ?*anyopaque, _: []const u8) ?outcome.Counts {
    return null;
}

fn interrupted() Result {
    return .{ .text = catalog.INTERRUPTED, .failed = true };
}

fn json(
    arena: std.mem.Allocator,
    // TODO: Status and execution reports have different fields. Give each a named wire type.
    value: anytype,
) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(
        arena,
        value,
        .{ .emit_null_optional_fields = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The output as the model reads it: clean text within the tool cap.
const Preview = struct {
    text: []const u8,
    /// The text is not the whole output.
    cut: bool,
    /// When `cut`, or for binary output: the file with the whole output; "" none.
    spill: []const u8 = "",
};

/// The line that stands for a binary stream: its size and the file with its bytes.
fn binary_note(arena: std.mem.Allocator, bytes: u64, path: []const u8) error{
    OutOfMemory,
}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll("[binary output: ") catch return error.OutOfMemory;
    cap.write_thousands(writer, bytes) catch return error.OutOfMemory;
    if (path.len > 0) {
        writer.print(" bytes; whole output: {s}]\n", .{path}) catch return error.OutOfMemory;
    } else {
        writer.writeAll(" bytes; not shown]\n") catch return error.OutOfMemory;
    }
    return out.written();
}

/// A byte that can be in a path token of a command's output.
fn in_path(byte: u8) bool {
    return switch (byte) {
        '/', '.', '_', '-', '~', '+', '@', '0'...'9', 'a'...'z', 'A'...'Z', 0x80...0xFF => true,
        else => false,
    };
}

/// A direct call's text with each whole-token absolute path strictly under the session's
/// folder (`base`) shown relative: "base/x" as "x". `base` itself ("base", "base/": pwd) stays
/// absolute, so the model always reads the root. A token starts after a byte that cannot be in
/// a path; "base2", "base//x" and "a/base/x" stay. `base` "": the text as it is.
fn cwd_relative(
    arena: std.mem.Allocator,
    text: []const u8,
    base: []const u8,
) error{OutOfMemory}![]const u8 {
    const root = std.mem.trimEnd(u8, base, "/");
    if (root.len < 2 or root[0] != '/' or std.mem.find(u8, text, root) == null) return text;
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var at: usize = 0;
    // Each turn moves `at` past one match of `root`.
    while (std.mem.findPos(u8, text, at, root)) |start| {
        const end = start + root.len;
        const under = end + 1 < text.len and text[end] == '/' and text[end + 1] != '/' and
            in_path(text[end + 1]);
        if ((start > 0 and in_path(text[start - 1])) or !under) {
            writer.writeAll(text[at..end]) catch return error.OutOfMemory;
            at = end;
            continue;
        }
        writer.writeAll(text[at..start]) catch return error.OutOfMemory;
        at = end + 1;
    }
    if (at == 0) return text;
    writer.writeAll(text[at..]) catch return error.OutOfMemory;
    return out.written();
}

/// The file with the whole output of one stream: the one the process thread wrote, else one
/// written here when memory kept the whole stream; "" when there is none.
fn spill_of(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    parts: cap.Parts,
    spill_path: []const u8,
) error{OutOfMemory}![]const u8 {
    if (spill_path.len > 0) return spill_path;
    if (parts.head.len != parts.total) return "";
    return (try spill.write(arena, kind, parts.head)) orelse "";
}

/// The whole output when it fits the tool cap; else its head and its end around the cut
/// line, which names the spill file with the whole output. A spill file the process thread
/// did not write (an output under HEAD_MAX with too many lines) is written here. Binary output
/// is a note with its size and its spill file. `base`: the folder whose paths show relative
/// (`cwd_relative`); "" keeps them.
fn preview_of(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    parts: cap.Parts,
    spill_path: []const u8,
    base: []const u8,
) error{OutOfMemory}!Preview {
    if (!cap.over(parts, cap.CAP, cap.OUT_LINES)) {
        const cleaned = try model_text.clean(arena, parts.head);
        if (cleaned.binary) {
            const path = try spill_of(arena, spill, kind, parts, spill_path);
            const note = try binary_note(arena, parts.total, path);
            return .{ .text = try cwd_relative(arena, note, base), .cut = false, .spill = path };
        }
        return .{ .text = try cwd_relative(arena, cleaned.text, base), .cut = false };
    }
    const path = try spill_of(arena, spill, kind, parts, spill_path);
    const kept = (try cap.cut(arena, parts, cap.CAP, cap.CAP_HEAD, cap.OUT_LINES, path, 0)).?;
    const head = try model_text.clean(arena, kept.head);
    const tail = try model_text.clean(arena, kept.tail);
    if (head.binary or tail.binary) {
        const note = try binary_note(arena, parts.total, path);
        return .{ .text = try cwd_relative(arena, note, base), .cut = true, .spill = path };
    }
    return .{ .text = try std.mem.concat(arena, u8, &.{
        try cwd_relative(arena, head.text, base),
        kept.note,
        try cwd_relative(arena, tail.text, base),
    }), .cut = true, .spill = path };
}

fn parts_of(finished: Procs.Finished) cap.Parts {
    if (!finished.cut) return .of_text(finished.output);
    return .{
        .head = finished.head,
        .tail = finished.output,
        .total = finished.total,
        .newlines = finished.newlines,
    };
}

fn stream_parts(stream: Procs.Stream) cap.Parts {
    if (!stream.cut) return .of_text(stream.output);
    return .{
        .head = stream.head,
        .tail = stream.output,
        .total = stream.total,
        .newlines = stream.newlines,
    };
}

/// The lines of a stream as `cap` counts them.
fn line_count(parts: cap.Parts) u64 {
    if (parts.total == 0) return 0;
    return parts.newlines + @intFromBool(parts.tail[parts.tail.len - 1] != '\n');
}

/// How a cap is shared by stdout and stderr: stderr keeps up to a quarter, stdout the rest, and
/// a stream's unused share goes to the other.
const Share = struct { out: u64, err: u64 };

fn share(out: u64, err: u64, cap_max: u64) Share {
    const err_max = @min(err, cap_max / 4);
    if (out < cap_max - err_max) return .{ .out = out, .err = cap_max - out };
    return .{ .out = cap_max - err_max, .err = err_max };
}

/// The line between stdout and the `[stderr]` part: a line end when stdout has text that does
/// not end with one.
fn stderr_sep(out: cap.Parts) []const u8 {
    if (out.total == 0) return "";
    return if (out.tail[out.tail.len - 1] == '\n') "" else "\n";
}

/// One stream cut to its share: a quarter head, the rest from its end; null for binary data.
/// `line0`: the lines of the spill file before this stream. `base`: as `preview_of`.
fn stream_text(
    arena: std.mem.Allocator,
    parts: cap.Parts,
    max: u64,
    lines_max: u64,
    path: []const u8,
    line0: u64,
    base: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const bytes_max: u32 = @intCast(@min(max, cap.CAP));
    const kept = (try cap.cut(
        arena,
        parts,
        bytes_max,
        bytes_max / 4,
        @intCast(@min(lines_max, cap.OUT_LINES)),
        path,
        line0,
    )) orelse {
        const cleaned = try model_text.clean(arena, parts.head);
        if (cleaned.binary) return null;
        return try cwd_relative(arena, cleaned.text, base);
    };
    const head = try model_text.clean(arena, kept.head);
    const tail = try model_text.clean(arena, kept.tail);
    if (head.binary or tail.binary) return null;
    return try std.mem.concat(arena, u8, &.{
        try cwd_relative(arena, head.text, base),
        kept.note,
        try cwd_relative(arena, tail.text, base),
    });
}

/// The file with the whole raw output (stdout, `[stderr]`, stderr): the one the process thread
/// wrote, else one written here when memory kept both streams whole; "" when there is none.
fn whole_spill(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    finished: Procs.Finished,
) error{OutOfMemory}![]const u8 {
    if (finished.spill.len > 0) return finished.spill;
    if (finished.cut or finished.err.cut) return "";
    const out = parts_of(finished);
    const err = stream_parts(finished.err);
    const raw = if (err.total == 0)
        out.head
    else
        try std.mem.concat(arena, u8, &.{ out.head, stderr_sep(out), "[stderr]\n", err.head });
    return (try spill.write(arena, kind, raw)) orelse "";
}

/// The output of a command with stderr apart: stdout, then `[stderr]` and stderr. Only both
/// over the tool cap are cut: each stream keeps its share (`share`) of the bytes and of the
/// lines, and the cut notes name the spill file with both streams. A spill file the process
/// thread did not write (both under HEAD_MAX, too many lines) is written here. A binary stream
/// is a note with its size and the spill file. `base`: as `preview_of`.
fn preview_split(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    finished: Procs.Finished,
    base: []const u8,
) error{OutOfMemory}!Preview {
    const out = parts_of(finished);
    const err = stream_parts(finished.err);
    if (err.total == 0) return preview_of(arena, spill, kind, out, finished.spill, base);
    const sep = stderr_sep(out);
    const over = out.total + err.total > cap.CAP or line_count(
        out,
    ) + line_count(err) > cap.OUT_LINES;
    var path: []const u8 = "";
    if (over) path = try whole_spill(arena, spill, kind, finished);
    const bytes = share(out.total, err.total, cap.CAP);
    const lines = share(line_count(out), line_count(err), cap.OUT_LINES);
    const err_line0 = out.newlines + sep.len + 1;
    const out_text = try stream_text(arena, out, bytes.out, lines.out, path, 0, base);
    const err_text = try stream_text(arena, err, bytes.err, lines.err, path, err_line0, base);
    if (path.len == 0 and (out_text == null or err_text == null))
        path = try whole_spill(arena, spill, kind, finished);
    const out_shown = out_text orelse
        try cwd_relative(arena, try binary_note(arena, out.total, path), base);
    const err_shown = err_text orelse
        try cwd_relative(arena, try binary_note(arena, err.total, path), base);
    const shown_sep = if (out_text == null) "" else sep;
    return .{
        .text = try std.mem.concat(arena, u8, &.{ out_shown, shown_sep, "[stderr]\n", err_shown }),
        .cut = over,
        .spill = path,
    };
}

/// A script's output and the end marker of its cut ("" when it is whole).
const ScriptOutput = struct { preview: Preview, mark: []const u8 };

/// The output of a script's call: whole, or past the tool cap its head and the marker of
/// `cap.script_cut`. The spill file gets the whole output first, so the marker can name it.
/// A binary stream is a note with its size and the spill file. Paths stay absolute. A stream
/// that memory did not keep whole counts its bytes and lines as written.
fn script_output(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    finished: Procs.Finished,
) error{OutOfMemory}!ScriptOutput {
    const out = parts_of(finished);
    const err = stream_parts(finished.err);
    const whole_here = !finished.cut and !finished.err.cut;
    const out_clean = try model_text.clean(arena, out.head);
    const err_clean = try model_text.clean(arena, err.head);
    var path: []const u8 = "";
    if (out_clean.binary or err_clean.binary) path = try whole_spill(arena, spill, kind, finished);
    const out_text = if (out_clean.binary)
        try binary_note(arena, out.total, path)
    else
        out_clean.text;
    const err_text = if (err_clean.binary)
        try binary_note(arena, err.total, path)
    else
        err_clean.text;
    // The line between stdout and `[stderr]`, as the model reads them.
    const has_err = err_text.len > 0;
    const sep = if (has_err and out_text.len > 0 and out_text[out_text.len - 1] != '\n')
        "\n"
    else
        "";
    const err_head = if (has_err) "[stderr]\n" else "";
    const text = if (finished.cut) out_text else try std.mem.concat(arena, u8, &.{
        out_text, sep, err_head, err_text,
    });
    const raw_err = err.total > 0;
    const size: cap.Size = if (whole_here) .of_text(text) else .{
        .bytes = out.total + (if (raw_err) stderr_sep(out).len + "[stderr]\n".len else 0) +
            err.total,
        .lines = line_count(out) + line_count(err) + @intFromBool(raw_err),
    };
    if (!size.over()) return .{
        .preview = .{ .text = text, .cut = false, .spill = path },
        .mark = "",
    };
    if (path.len == 0) path = try whole_spill(arena, spill, kind, finished);
    const cut = (try cap.script_cut(arena, text, size, path)).?;
    return .{ .preview = .{ .text = cut.kept, .cut = true, .spill = path }, .mark = cut.mark };
}

/// The folder a command ended in as its exit line shows it: null when it is unknown or the
/// session's folder (`base`) itself; relative when it is under `base`.
fn ended_in(cwd: []const u8, base: []const u8) ?[]const u8 {
    if (cwd.len == 0 or std.mem.eql(u8, cwd, base)) return null;
    if (cwd.len > base.len + 1 and std.mem.startsWith(u8, cwd, base) and cwd[base.len] == '/')
        return cwd[base.len + 1 ..];
    return cwd;
}

/// What a model's bash command needs for its sandbox lines.
pub const SandboxLines = struct {
    /// The user's answer for a hidden path a refused command names; null: none.
    grant: ?guard.SecretGrant = null,
    /// The run has ask_user{} (a user card): only then the line names it.
    ask_user: bool = false,
};

/// The sandbox lines of a finished foreground command, as the stderr part gets them: the hint
/// with the refused path or hidden path line when the sandbox refused it, then the change of
/// the sandbox since the last command.
fn sandbox_notice(
    arena: std.mem.Allocator,
    shells: *const Procs,
    finished: Procs.Finished,
    command: []const u8,
    lines: SandboxLines,
) error{OutOfMemory}![]const u8 {
    var text: []const u8 = "";
    if (finished.sandbox) |index| if (shells.profiles[index]) |*profile| {
        const out = finished.output;
        const err = finished.err.output;
        if (guard.hint(true, finished.end.success(), out, err)) |hint| {
            const cwd = if (finished.cwd.len > 0) finished.cwd else shells.root;
            var line = try guard.refused_line(arena, shells.io, profile, cwd, out, err);
            if (line.len == 0) line = try guard.secret_line(
                arena,
                profile,
                lines.grant,
                lines.ask_user,
                command,
                out,
                err,
            );
            text = try std.mem.concat(arena, u8, &.{ hint, line });
        }
    };
    if (finished.change) |change| text = try std.mem.concat(arena, u8, &.{
        text,
        try guard.change_line(arena, change.on, change.net, change.old),
    });
    return text;
}

fn missing_capabilities(arena: std.mem.Allocator, finished: Procs.Finished) error{
    OutOfMemory,
}!Result {
    return files.fail(
        arena,
        "the sandbox cannot start this command: it lacks {d} capabilities the profile needs",
        .{finished.missing.count()},
    );
}

/// The preview with the sandbox lines (`notice`) and the process-wide notice about the outer
/// sandbox as the end of stderr.
fn with_notice(
    arena: std.mem.Allocator,
    preview: Preview,
    finished: Procs.Finished,
    notice: []const u8,
) error{OutOfMemory}!Preview {
    const inherited = if (finished.inherited_sandbox) INHERITED_SANDBOX_NOTICE else "";
    if (notice.len + inherited.len == 0) return preview;
    var shown = preview;
    const separator = if (finished.err.total > 0) "" else if (shown.text.len == 0 or
        std.mem.endsWith(u8, shown.text, "\n")) "[stderr]\n" else "\n[stderr]\n";
    shown.text = try std.mem.concat(arena, u8, &.{ shown.text, separator, notice, inherited });
    return shown;
}

/// The time limit of a foreground command.
const Limit = struct {
    seconds: f64,
    /// No timeout was given: the default applies.
    default: bool = false,

    fn of(args: Args, command: []const u8) Limit {
        // A limit that is not a number above 0 is no limit given: the default applies.
        const given = args.number("timeout") orelse 0;
        var limit: Limit = .{ .seconds = given, .default = !(given > 0) };
        if (limit.default) limit.seconds = TIMEOUT_S_DEFAULT;
        // `sleep 150; echo x` with no timeout: the wait it asks for and room for the rest.
        const sleeps = bash_facts.plain_sleeps(command);
        if (limit.default and sleeps >= limit.seconds) limit = .{
            .seconds = sleeps + bash_facts.SLEEP_ROOM_S,
        };
        limit.seconds = @min(limit.seconds, @as(f64, TIMEOUT_S_MAX));
        return limit;
    }

    fn ns(limit: Limit) u64 {
        assert(limit.seconds > 0);
        return @max(1, @as(u64, @intFromFloat(limit.seconds * std.time.ns_per_s)));
    }
};

/// The facts of a foreground command's end. `no_output`: stdout and stderr are both empty.
fn facts_of(
    finished: Procs.Finished,
    limit: Limit,
    base: []const u8,
    no_output: bool,
) bash_facts.Facts {
    const stop: bash_facts.Stop = switch (finished.stop) {
        .none => .none,
        .timeout => .timeout,
        .kill, .interrupt => .cancel,
    };
    var facts: bash_facts.Facts = .{
        .code = bash_facts.EXIT_UNKNOWN,
        .ms = finished.ms,
        .stop = stop,
        .limit_s = limit.seconds,
        .default_limit = limit.default,
        .ended_in = ended_in(finished.cwd, base),
        .no_output = no_output,
    };
    if (stop != .none) {
        facts.code = bash_facts.EXIT_KILLED;
        return facts;
    }
    switch (finished.end) {
        .exited => |code| facts.code = code,
        // The command's shell is the process: a signal that ended it ended the shell.
        .signaled => |signal| facts.shell_end = .{ .signal = signal },
        .crashed => facts.shell_end = .unknown,
        .failed_start => {},
    }
    return facts;
}

/// A foreground command's end as a result: its output, then the trailer. A script's call
/// (`presentation == .script`) that ended well gives its output alone.
fn command_end(
    arena: std.mem.Allocator,
    spill: *Spill,
    kind: []const u8,
    command: []const u8,
    finished: Procs.Finished,
    limit: Limit,
    structured: bool,
    base: []const u8,
    presentation: Presentation,
    changed: []const []const u8,
    known: ?bash_known.Context,
    stack: []const u8,
    notice: []const u8,
) error{OutOfMemory}!Result {
    if (finished.stop == .interrupt) return interrupted();
    if (finished.missing.count() > 0) return missing_capabilities(arena, finished);
    const script = if (presentation == .script)
        try script_output(arena, spill, kind, finished)
    else
        null;
    // A direct call shows the paths under the session's folder relative.
    const relative_base = if (presentation == .direct) base else "";
    const preview = if (script) |cut| cut.preview else try preview_split(
        arena,
        spill,
        kind,
        finished,
        relative_base,
    );
    const shown = try with_notice(arena, preview, finished, notice);
    const no_output = preview.text.len == 0 and !finished.inherited_sandbox;
    var facts = facts_of(finished, limit, base, no_output);
    // The notice about the outer sandbox is a part of stderr.
    const stderr = if (finished.inherited_sandbox)
        try std.mem.concat(arena, u8, &.{ finished.err.output, INHERITED_SANDBOX_NOTICE })
    else
        finished.err.output;
    facts.command = command;
    facts.stderr = stderr;
    facts.files = changed;
    // The stack of a stuck command: only a timeout keeps it.
    if (finished.stop == .timeout) facts.stack = stack;
    facts.benign = bash_facts.exit1_benign(
        command,
        facts.code,
        facts.stop,
        stderr,
        presentation == .script,
    );
    // The error lines and the known block read the whole output, not the cut text.
    const both = try arena.print("{s}\n{s}", .{
        try whole_text(arena, finished.output),
        try whole_text(arena, stderr),
    });
    // The text's error lines and known block show paths as the text does; the details keep
    // them absolute.
    const both_shown = try cwd_relative(arena, both, relative_base);
    if (facts.code != 0) facts.errors = try bash_known.error_lines(arena, both_shown);
    if (known) |context| facts.known = try bash_known.known_block(
        arena,
        context,
        command,
        finished.cwd,
        base,
        both_shown,
        facts.code,
    );
    var details_facts = facts;
    if (facts.code != 0 and both_shown.ptr != both.ptr)
        details_facts.errors = try bash_known.error_lines(arena, both);
    const plain = presentation == .script and !facts.failed();
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll(shown.text) catch return error.OutOfMemory;
    if (!plain) {
        if (shown.text.len > 0 and shown.text[shown.text.len - 1] != '\n')
            writer.writeByte('\n') catch return error.OutOfMemory;
        bash_facts.write_trailer(writer, facts) catch return error.OutOfMemory;
    }
    // The marker of a script's cut ends the text, after the trailer.
    if (script) |cut| writer.writeAll(cut.mark) catch return error.OutOfMemory;
    const details = if (structured)
        try details_of(arena, finished, details_facts, preview, presentation)
    else
        "";
    return .{ .text = out.written(), .details_json = details, .failed = facts.failed() };
}

/// `bytes` as the model reads them; "" for binary data, which has no error lines.
fn whole_text(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    const clean = try model_text.clean(arena, bytes);
    return if (clean.binary) "" else clean.text;
}

/// The details JSON of a foreground command: the facts of its end, the size of its whole
/// output and, for a script's call, the output's tail.
fn details_of(
    arena: std.mem.Allocator,
    finished: Procs.Finished,
    facts: bash_facts.Facts,
    preview: Preview,
    presentation: Presentation,
) error{OutOfMemory}![]const u8 {
    // The notice about the outer sandbox is the end of stderr.
    const notice = if (finished.inherited_sandbox) INHERITED_SANDBOX_NOTICE else "";
    const err_total = finished.err.total + notice.len;
    const has_err = err_total > 0;
    const sep = if (has_err) stderr_sep(parts_of(finished)) else "";
    const err_head = if (has_err) "[stderr]\n" else "";
    const newlines = finished.newlines + sep.len + @intFromBool(has_err) +
        finished.err.newlines + std.mem.count(u8, notice, "\n");
    const last: ?u8 = if (notice.len > 0) notice[notice.len - 1] else if (has_err)
        finished.err.output[finished.err.output.len - 1]
    else if (finished.total > 0)
        finished.output[finished.output.len - 1]
    else
        null;
    var tail: ?[]const u8 = null;
    if (presentation == .script and last != null) {
        const end = try model_text.clean(arena, try std.mem.concat(arena, u8, &.{
            finished.output, sep, err_head, finished.err.output, notice,
        }));
        if (!end.binary) tail = bash_facts.text_tail(
            end.text,
            bash_facts.TAIL_LINES,
            bash_facts.TAIL_BYTES,
        );
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    bash_facts.write_details(&out.writer, .{
        .facts = facts,
        .stdout_bytes = finished.total,
        .stderr_bytes = err_total,
        // Every POSIX command runs in a shell of the pool: a warm one, or one started for it.
        .warm = builtin.os.tag != .windows,
        .lines = newlines + @intFromBool(last != null and last.? != '\n'),
        .spill = preview.spill,
        .tail = tail,
        .cwd = finished.cwd,
    }, "") catch return error.OutOfMemory;
    return out.written();
}

/// An ended background job as a result: `job N ended`, its output, then the end when it is not
/// a plain success. A job's output is one file in write order, with no folder it ended in.
fn job_end(
    arena: std.mem.Allocator,
    spill: *Spill,
    finished: Procs.Finished,
    job: u32,
    structured: bool,
) error{OutOfMemory}!Result {
    if (finished.stop == .interrupt) return interrupted();
    if (finished.missing.count() > 0) return missing_capabilities(arena, finished);
    const how: outcome.Run = .{
        .end = finished.end,
        .stop = finished.stop,
        .stop_reason = KILL_REASON,
        .machine = finished.machine,
        .output = finished.output,
    };
    const result = try outcome.of(arena, how, NO_COUNTS);
    const preview = try preview_split(arena, spill, "out", finished, "");
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    const shown = try with_notice(arena, preview, finished, "");
    write_text(writer, shown, result, exit, finished.ms, job) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .exit = exit,
            .state = JOB_STATE_WORDS.get(result.state),
            .ms = finished.ms,
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (finished.spill.len > 0) finished.spill else null,
            .job = try arena.print("{d}", .{job}),
        });
    }
    return .{ .text = out.written(), .details_json = details, .failed = result.state != .passed };
}

fn write_text(
    writer: *std.Io.Writer,
    preview: Preview,
    result: outcome.Outcome,
    exit: ?u32,
    ms: u64,
    job: u32,
) std.Io.Writer.Error!void {
    try writer.print("job {d} ended\n", .{job});
    try writer.writeAll(preview.text);
    if (preview.text.len > 0 and preview.text[preview.text.len - 1] != '\n')
        try writer.writeByte('\n');
    switch (result.state) {
        .passed => {},
        .failed => {
            // A silent failure says so: the facts line alone reads as the output.
            if (preview.text.len == 0) try writer.writeAll("(no output)\n");
            try writer.print("[exit {d} · ", .{exit.?});
            try write_time(writer, ms);
            try writer.writeAll("]\n");
        },
        else => try writer.print("{s}\n", .{result.report}),
    }
}

fn seconds_arg(args: Args, name: []const u8, fallback: u32, max: u32) ?u32 {
    const value = args.number(name) orelse return fallback;
    if (!(value > 0)) return null;
    if (value >= @as(f64, @floatFromInt(max))) return max;
    return @intFromFloat(@ceil(value));
}

/// A job id that names no job of this session: the id as given and the jobs it can read.
fn unknown_job(arena: std.mem.Allocator, shells: *Procs, args: Args) error{OutOfMemory}!Result {
    const given = if (args.string("job")) |text|
        text
    else if (args.int("job")) |n|
        try arena.print("{d}", .{n})
    else
        "";
    var numbers: [Procs.SLOTS_MAX]u32 = undefined;
    var known: std.Io.Writer.Allocating = .init(arena);
    for (shells.job_numbers(&numbers), 0..) |n, i| {
        const comma = if (i > 0) ", " else "";
        known.writer.print("{s}{d}", .{ comma, n }) catch return error.OutOfMemory;
    }
    const list = if (known.written().len > 0) known.written() else "none";
    return files.fail(
        arena,
        "no background job \"{s}\" in this session (jobs: {s}); a job ends with the session",
        .{ given, list },
    );
}

fn job_arg(args: Args) ?u32 {
    if (args.int("job")) |n| {
        if (n > 0 and n <= std.math.maxInt(u32)) return @intCast(n);
        return null;
    }
    const text = args.string("job") orelse return null;
    const digits = if (std.mem.startsWith(u8, text, "job ")) text["job ".len..] else text;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// The bash tool. `procs` is null when the machine has no bash.
pub fn run(
    arena: std.mem.Allocator,
    procs: ?*Procs,
    spill: *Spill,
    args: Args,
    structured: bool,
    stop: *const std.atomic.Value(bool),
    presentation: Presentation,
    lines: ?SandboxLines,
    changed: *ChangedFiles,
    known: bash_known.Context,
) error{OutOfMemory}!Result {
    const shells = procs orelse return files.fail(arena, NO_BASH, .{});
    if (args.get("job") != null) return run_job(arena, shells, spill, args, structured, stop);
    if (args.boolean("status_only")) return files.fail(
        arena,
        "status_only requires an owned background job; no command ran",
        .{},
    );
    // A command that is not a string is no command.
    const command = args.string("command") orelse "";
    if (std.mem.trim(u8, command, " \t\r\n\x0b\x0c").len == 0)
        return files.fail(arena, "command is empty", .{});
    const limit: Limit = .of(args, command);
    const background = args.boolean("background");
    const repository = if (background or ChangedFiles.looks_only(command))
        null
    else
        try ChangedFiles.git_root(arena, changed.io, shells.root);
    const started = std.Io.Timestamp.now(changed.io, .real);
    const id = shells.submit(.{
        .command = command,
        // A foreground command's limit is `wait_foreground`'s: it reads the stack first.
        .timeout_ns = 0,
        .job = background,
        .streams = if (background) .merged else .split,
        .track_sandbox = lines != null and !background,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => files.fail(arena, "bash is busy: too many shells and jobs run", .{}),
        error.TooManyJobs => files.fail(
            arena,
            "too many background jobs: at most {d}; end one with job=ID, kill=true",
            .{Procs.JOBS_MAX},
        ),
        error.CommandTooLong => files.fail(
            arena,
            "the command is longer than {d} bytes",
            .{Procs.COMMAND_MAX},
        ),
        error.BadCommand => files.fail(arena, "the command has a NUL byte", .{}),
    };
    if (background) {
        const number = shells.job_number(id);
        const details = if (structured) try json(
            arena,
            .{ .job = try arena.print("{d}", .{number}), .state = "running" },
        ) else "";
        return .{ .text = try arena.print(
            "job {d} started; job={d} with wait=seconds or kill=true",
            .{ number, number },
        ), .details_json = details };
    }
    const stack = try wait_foreground(arena, shells, id, stop, limit, changed.io) orelse
        return files.fail(arena, outcome.NOT_WATCHED, .{});
    const finished = try shells.take(id, arena);
    const notice = if (lines) |model|
        try sandbox_notice(arena, shells, finished, command, model)
    else
        "";
    const changed_files = if (repository) |root|
        try changed.since(arena, root, started)
    else
        &.{};
    return command_end(
        arena,
        spill,
        "out",
        command,
        finished,
        limit,
        structured,
        shells.root,
        presentation,
        changed_files,
        known,
        stack,
        notice,
    );
}

/// Waits for a foreground command until its limit. At the limit it reads the stack of the
/// command's deepest process before the kill, then ends the command as a timeout. Gives the
/// stack ("" when the command ended in time or no tool read it); null: the wait gave up.
fn wait_foreground(
    arena: std.mem.Allocator,
    shells: *Procs,
    id: Procs.SlotId,
    stop: *const std.atomic.Value(bool),
    limit: Limit,
    io: std.Io,
) error{OutOfMemory}!?[]const u8 {
    if (shells.wait(id, stop, limit.ns(), true)) return "";
    var stack: []const u8 = "";
    // A stop asked an interrupt already: the command ends by it, with no stack.
    if (!stop.load(.acquire)) {
        stack = try proc_stacks.hang_stack(arena, io, shells.shell_pid(id));
        shells.cancel(id, .timeout);
    }
    if (!shells.wait(id, stop, null, true)) return null;
    return stack;
}

/// A user's shell line (`command/exec`) that ended, as its item keeps it.
pub const UserEnd = struct {
    /// The text the bash tool gives: the output within the tool cap, then the end.
    text: []const u8,
    /// Null: the command did not exit by itself.
    exit: ?u32,
    failed: bool,
};

/// The end of a user's shell line that ran `timeout_s` at most. A cut text that the process
/// thread did not spill goes to a `user` spill file. `base`: the session's folder, for the
/// folder the line ended in.
pub fn user_end(
    arena: std.mem.Allocator,
    spill: *Spill,
    finished: Procs.Finished,
    timeout_s: u32,
    base: []const u8,
) error{OutOfMemory}!UserEnd {
    assert(timeout_s > 0);
    const limit: Limit = .{ .seconds = @floatFromInt(timeout_s) };
    const result =
        try command_end(
            arena,
            spill,
            "user",
            "",
            finished,
            limit,
            false,
            base,
            .direct,
            &.{},
            null,
            "",
            "",
        );
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    return .{ .text = result.text, .exit = exit, .failed = result.failed };
}

fn run_job(
    arena: std.mem.Allocator,
    shells: *Procs,
    spill: *Spill,
    args: Args,
    structured: bool,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}!Result {
    const number = job_arg(args) orelse return unknown_job(arena, shells, args);
    const id = shells.find_job(number) orelse return unknown_job(arena, shells, args);
    const kill = args.boolean("kill");
    const status_only = args.boolean("status_only");
    if (kill) shells.cancel(id, .kill);
    const wait_s = seconds_arg(args, "wait", 0, WAIT_S_MAX) orelse 0;
    const wait_ns: u64 = if (kill) KILL_WAIT_NS else @as(u64, wait_s) * std.time.ns_per_s;
    const done = shells.wait(id, stop, wait_ns, false);
    if (!done and stop.load(.acquire)) return interrupted();
    if (status_only) return status(arena, shells, id, number, structured);
    if (done) {
        const finished = try shells.take(id, arena);
        return job_end(arena, spill, finished, number, structured);
    }
    const peek = try shells.peek(id, arena);
    const parts: cap.Parts = if (peek.head.len == peek.total) .of_text(
        peek.head,
    ) else .{
        .head = peek.head,
        .tail = peek.tail,
        .total = peek.total,
        .newlines = peek.newlines,
    };
    const preview = try preview_of(arena, spill, "out", parts, peek.spill, "");
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print(
        "job {d} running for {d} s\n{s}",
        .{ number, peek.ms / std.time.ms_per_s, preview.text },
    ) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .state = "running",
            .ms = peek.ms,
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (peek.spill.len > 0) peek.spill else null,
            .job = try arena.print("{d}", .{number}),
        });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// A job's state without taking it: an ended job stays readable by job=ID. The text is one facts
/// line, `[job N · STATE · TIME · whole output: PATH]`: a job writes its whole output to the
/// file
/// PATH from its start (no path only when that file did not open). The details have job, state,
/// exit (-1 while it runs or when it ended with no exit code), ms, spill (the file) and killed
/// (timeout or cancelled, when the job was ended), and no output: a reader reads the file. ms is
/// the time since its start (to its end once it ended).
fn status(
    arena: std.mem.Allocator,
    shells: *Procs,
    id: Procs.SlotId,
    number: u32,
    structured: bool,
) error{OutOfMemory}!Result {
    const peek = try shells.peek(id, arena);
    var state: ?outcome.State = null;
    var exit: ?u32 = null;
    var killed: ?[]const u8 = null;
    if (peek.end) |end| {
        const result = try outcome.of(arena, .{
            .end = end,
            .stop = peek.stop,
            .stop_reason = KILL_REASON,
            .machine = peek.machine,
            .output = peek.tail,
        }, NO_COUNTS);
        state = result.state;
        if (end == .exited) exit = end.exited;
        killed = killed_of(result.state);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    write_status(
        &out.writer,
        number,
        state,
        exit,
        peek.ms,
        peek.spill,
    ) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .job = try arena.print("{d}", .{number}),
            .state = if (state) |s| JOB_STATE_WORDS.get(s) else "running",
            .exit = if (exit) |code| @as(i64, code) else -1,
            .ms = peek.ms,
            .spill = if (peek.spill.len > 0) peek.spill else null,
            .killed = killed,
        });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// The `killed` member of a status read: `timeout` or `cancelled` when the job was ended by its
/// time limit or by a kill; null for any other end, so the member is absent (never null).
fn killed_of(state: outcome.State) ?[]const u8 {
    return switch (state) {
        .killed, .timed_out, .interrupted => JOB_STATE_WORDS.get(state),
        .passed, .failed, .not_started, .machine_error => null,
    };
}

/// The facts line of a status read: the running, timeout and cancelled states by their word, an
/// ended job by its exit. A null state is a job that still runs.
fn write_status(
    writer: *std.Io.Writer,
    number: u32,
    state: ?outcome.State,
    exit: ?u32,
    ms: u64,
    spill: []const u8,
) std.Io.Writer.Error!void {
    try writer.print("[job {d} · ", .{number});
    if (state == .timed_out) {
        try writer.print(
            "timed out after {d} s",
            .{@as(f64, @floatFromInt(ms)) / std.time.ms_per_s},
        );
    } else if (exit) |code| {
        try writer.print("exit {d}", .{code});
    } else if (state) |ended_state| {
        try writer.writeAll(JOB_STATE_WORDS.get(ended_state));
    } else {
        try writer.writeAll("running");
    }
    try writer.writeAll(" · ");
    try write_time(writer, ms);
    if (spill.len > 0) try writer.print(" · whole output: {s}", .{spill});
    try writer.writeAll("]\n");
}

const write_time = bash_facts.write_time;

/// Runs one check, test or gate command and gives its outcome. `stop` interrupts it.
pub fn check(
    arena: std.mem.Allocator,
    shells: *Procs,
    command: []const u8,
    timeout_s: u32,
    parser: outcome.Parser,
    stop: *const std.atomic.Value(bool),
) (Procs.RequestError || error{OutOfMemory})!outcome.Outcome {
    assert(timeout_s > 0);
    const limit_s = @min(timeout_s, TIMEOUT_S_MAX);
    const id = try shells.submit(
        .{ .command = command, .timeout_ns = @as(u64, limit_s) * std.time.ns_per_s },
    );
    if (!shells.wait(id, stop, null, true))
        return .{ .state = .machine_error, .report = outcome.NOT_WATCHED };
    const finished = try shells.take(id, arena);
    if (finished.missing.count() > 0) {
        return .{
            .state = .not_started,
            .report = "not started: the sandbox lacks a capability the profile needs",
        };
    }
    return outcome.of(arena, .{
        .end = finished.end,
        .stop = finished.stop,
        .timeout_s = limit_s,
        .machine = finished.machine,
        .output = finished.output,
    }, parser);
}

/// Runs checks in order into `outcomes`; after one that timed out or was interrupted, the
/// rest are not launched.
pub fn check_all(
    arena: std.mem.Allocator,
    shells: *Procs,
    commands: []const []const u8,
    timeout_s: u32,
    parser: outcome.Parser,
    stop: *const std.atomic.Value(bool),
    outcomes: []outcome.Outcome,
) (Procs.RequestError || error{OutOfMemory})!void {
    assert(outcomes.len == commands.len);
    var stopped: ?outcome.State = null;
    for (commands, outcomes) |command, *result| {
        if (stopped) |state| {
            result.* = outcome.not_launched(state);
            continue;
        }
        result.* = try check(arena, shells, command, timeout_s, parser, stop);
        switch (result.state) {
            .timed_out, .interrupted => stopped = result.state,
            else => {},
        }
    }
}

test "harness bash: killed is timeout or cancelled for a job that was ended, else absent" {
    const testing = std.testing;
    try testing.expectEqualStrings("timeout", killed_of(.timed_out).?);
    try testing.expectEqualStrings("cancelled", killed_of(.killed).?);
    try testing.expectEqualStrings("cancelled", killed_of(.interrupted).?);
    for ([_]outcome.State{ .passed, .failed, .not_started, .machine_error }) |state| {
        try testing.expectEqual(@as(?[]const u8, null), killed_of(state));
    }
    // A null member is left out of the details.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const details = try json(
        arena_state.allocator(),
        .{ .state = "ended", .killed = killed_of(.passed) },
    );
    try testing.expectEqualStrings("{\"state\":\"ended\"}", details);
}

test "harness bash: the exit line names the folder the command ended in when it is not the base" {
    const testing = std.testing;
    try testing.expectEqual(@as(?[]const u8, null), ended_in("", "/r"));
    try testing.expectEqual(@as(?[]const u8, null), ended_in("/r", "/r"));
    try testing.expectEqualStrings("sub/x", ended_in("/r/sub/x", "/r").?);
    try testing.expectEqualStrings("/r2", ended_in("/r2", "/r").?);
    try testing.expectEqualStrings("/", ended_in("/", "/r").?);
    // The base as given, not cleaned: the shell's `$PWD` of a base with a doubled '/' differs.
    try testing.expectEqualStrings("/t/r", ended_in("/t/r", "/t//r").?);
    var finished = split_finished("out\n", "", "");
    finished.cwd = "/r/sub";
    const limit: Limit = .{ .seconds = 1 };
    try testing.expectEqualStrings("sub", facts_of(finished, limit, "/r", false).ended_in.?);
    finished.cwd = "/r";
    const at_base = facts_of(finished, limit, "/r", false);
    try testing.expectEqual(@as(?[]const u8, null), at_base.ended_in);
}

test "harness bash: stderr keeps up to a quarter of the cap; a stream's unused share goes to the other" {
    const testing = std.testing;
    try testing.expectEqual(Share{ .out = 100, .err = 900 }, share(100, 2000, 1000));
    try testing.expectEqual(Share{ .out = 750, .err = 250 }, share(2000, 2000, 1000));
    try testing.expectEqual(Share{ .out = 900, .err = 100 }, share(2000, 100, 1000));
    try testing.expectEqual(Share{ .out = 0, .err = 1000 }, share(0, 2000, 1000));
}

test "harness bash: a direct call's paths under the folder show relative; the folder stays" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = "/w/proj";
    const Case = struct { text: []const u8, base: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .text = "/w/proj/src/a.zig:3:1: error\n",
            .base = cwd,
            .want = "src/a.zig:3:1: error\n",
        },
        .{
            .text = "worktree /w/proj (main)\n'/w/proj/' x=/w/proj/b",
            .base = cwd,
            .want = "worktree /w/proj (main)\n'/w/proj/' x=b",
        },
        // pwd
        .{ .text = "/w/proj\n", .base = cwd, .want = "/w/proj\n" },
        .{ .text = "/w/proj", .base = cwd ++ "/", .want = "/w/proj" },
        .{ .text = "/w/proj/a", .base = cwd ++ "/", .want = "a" },
        .{
            .text = "/w/projx/a /x/w/proj/a /w/proj//a a/w/proj/b",
            .base = cwd,
            .want = "/w/projx/a /x/w/proj/a /w/proj//a a/w/proj/b",
        },
        .{ .text = "/etc/hosts", .base = cwd, .want = "/etc/hosts" },
        .{ .text = "/w/proj/a", .base = "/", .want = "/w/proj/a" },
        .{ .text = "/w/proj/a", .base = "", .want = "/w/proj/a" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.want, try cwd_relative(arena, case.text, case.base));
    }
}

test "harness bash: a binary stream's note has its size and the file with its bytes" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "[binary output: 13 bytes; whole output: /s/x.txt]\n",
        try binary_note(arena, 13, "/s/x.txt"),
    );
    try testing.expectEqualStrings(
        "[binary output: 41,234 bytes; not shown]\n",
        try binary_note(arena, 41234, ""),
    );
}

fn split_finished(out: []const u8, err: []const u8, spill_path: []const u8) Procs.Finished {
    return .{
        .end = .{ .exited = 1 },
        .stop = .none,
        .machine = .none,
        .missing = .empty,
        .output = out,
        .head = "",
        .total = out.len,
        .newlines = std.mem.count(u8, out, "\n"),
        .cut = false,
        .err = .{ .output = err, .total = err.len, .newlines = std.mem.count(u8, err, "\n") },
        .spill = spill_path,
        .cwd = "",
        .ms = 1,
    };
}

test "harness bash: stdout, then [stderr] and stderr; both streams over the cap are cut apart" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var spill: Spill = .{ .io = testing.io, .dir = "", .run = 1 };

    const small = try preview_split(arena, &spill, "out", split_finished("out", "err\n", ""), "");
    try testing.expectEqualStrings("out\n[stderr]\nerr\n", small.text);
    try testing.expect(!small.cut);
    const no_err = try preview_split(arena, &spill, "out", split_finished("out\n", "", ""), "");
    try testing.expectEqualStrings("out\n", no_err.text);

    var out_text: std.ArrayList(u8) = .empty;
    var err_text: std.ArrayList(u8) = .empty;
    const lines = 8000;
    for (0..lines) |i| {
        try out_text.print(arena, "out {d:0>5}\n", .{i});
        try err_text.print(arena, "err {d:0>5}\n", .{i});
    }
    const big = try preview_split(
        arena,
        &spill,
        "out",
        split_finished(out_text.items, err_text.items, "/s/bash.log"),
        "",
    );
    try testing.expect(big.cut);
    const at = std.mem.find(u8, big.text, "[stderr]\n").?;
    const out_part = big.text[0..at];
    const err_part = big.text[at + "[stderr]\n".len ..];
    try testing.expect(std.mem.startsWith(u8, out_part, "out 00000\n"));
    try testing.expect(std.mem.endsWith(u8, out_part, "out 07999\n"));
    try testing.expect(std.mem.startsWith(u8, err_part, "err 00000\n"));
    try testing.expect(std.mem.endsWith(u8, err_part, "err 07999\n"));
    try testing.expect(std.mem.find(u8, out_part, "bytes cut") != null);
    try testing.expect(std.mem.find(u8, err_part, "whole output: /s/bash.log") != null);
    // Each stream keeps its share of the cap, notes aside.
    try testing.expect(out_part.len < cap.CAP * 3 / 4 + 200);
    try testing.expect(err_part.len < cap.CAP / 4 + 200);
    // stderr's cut lines count from its place in the spill file: after stdout and [stderr].
    const note = err_part[std.mem.find(u8, err_part, "(lines ").? + "(lines ".len ..];
    const first = try std.fmt.parseInt(u64, note[0..std.mem.findScalar(u8, note, 0xE2).?], 10);
    try testing.expect(first > lines + 1);
}

test "harness bash: a status read is one facts line: state or exit, time, whole output" {
    const Case =
        struct { state: ?outcome.State, exit: ?u32, ms: u64, spill: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{
            .state = null,
            .exit = null,
            .ms = 850,
            .spill = "",
            .text = "[job 1 · running · 850 ms]\n",
        },
        .{
            .state = .passed,
            .exit = 0,
            .ms = 2500,
            .spill = "/x/bash-1-1.log",
            .text = "[job 1 · exit 0 · 2.5 s · whole output: /x/bash-1-1.log]\n",
        },
        .{
            .state = .failed,
            .exit = 2,
            .ms = 187_000,
            .spill = "",
            .text = "[job 1 · exit 2 · 3m 7s]\n",
        },
        .{
            .state = .killed,
            .exit = null,
            .ms = 9000,
            .spill = "",
            .text = "[job 1 · cancelled · 9.0 s]\n",
        },
        .{
            .state = .timed_out,
            .exit = null,
            .ms = 9000,
            .spill = "",
            .text = "[job 1 · timed out after 9 s · 9.0 s]\n",
        },
    };
    for (cases) |c| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try write_status(&writer, 1, c.state, c.exit, c.ms, c.spill);
        try std.testing.expectEqualStrings(c.text, writer.buffered());
    }
}
