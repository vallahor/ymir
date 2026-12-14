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
const vault_redact = @import("../vault/redact.zig");
const Procs = @import("procs.zig");
const guard = @import("../sandbox/guard.zig");
const shell_hygiene = @import("../policy/shell_hygiene.zig");
const bash_facts = @import("bash_facts.zig");
const ChangedFiles = @import("changed_files.zig");
const bash_known = @import("bash_known.zig");
const Harness = @import("harness.zig");
const TestReuse = Harness.TestReuse;
const proc_stacks = @import("../platform/proc_stacks.zig");
const failure_lines = @import("failure_lines.zig");
const PromptVariant = @import("../settings/table.zig").PromptVariant;
const Result = catalog.Result;
const Args = files.Args;

pub const TIMEOUT_S_DEFAULT: u32 = bash_facts.TIMEOUT_S_DEFAULT;
pub const PROMOTE_S_DEFAULT: u32 = bash_facts.PROMOTE_S_DEFAULT;
pub const TIMEOUT_S_MAX: u32 = 3600;
/// The longest wait on a job in one call: stays under the 5-minute prompt cache lifetime.
pub const WAIT_S_MAX: u32 = 270;
comptime {
    // A command's own time limit ends it before a wait with no limit gives up.
    assert(@as(u64, TIMEOUT_S_MAX) * std.time.ns_per_s < Procs.WAIT_NS_MAX);
}
/// A kill waits this long for the job's end.
const KILL_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// The bash tool's text when the machine has no bash (Windows without Git Bash).
pub const NO_BASH = "cannot start bash: ENOENT";
const KILL_REASON = "the call asked to kill the job";
/// `user`: a user's shell line (`command/exec`). The item keeps the output as the command
/// wrote it: absolute paths, the direct cut and then USER_CUT when it is cut; no trailer, as the
/// exit code is a field of the item.
pub const Presentation = enum { direct, script, user };

/// The last line of a user's shell line whose output is cut.
pub const USER_CUT = "[truncated]";
/// Most bytes read from the start of a spill file when extracting a failure block.
const FAILURE_READ_MAX: u32 = 4 * 1024 * 1024;
/// Notice appended under `shell_result` when a heavy build is piped to grep, head or tail.
const FILTERED_BUILD_LINE =
    "[filtered output: run the build without the pipe; " ++
    "a failure shows its first errors and keeps the log]\n";

/// What a call's details hold.
const status = @import("status.zig");
const build_gate = @import("build_gate.zig");

pub const DetailsWant = struct {
    status: ?status.Observer = null,
    /// The details JSON; false: none.
    structured: bool,
    /// The details also keep `output`, the command's output with no trailer: a codemode
    /// helper's own call reads it, not the text the model reads.
    output: bool = false,
    /// One stream: stderr and stdout in the order the command wrote them, as a test
    /// runner's log holds them (`WORDS > LOG 2>&1`); false: stdout, then stderr.
    merged: bool = false,
};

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

const in_path = Procs.in_path;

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

/// Applies Vault Layer 2 redaction to a text slice when an active redactor is attached.
fn redact_text(
    arena: std.mem.Allocator,
    redactor: ?*const vault_redact.Redactor,
    input: []const u8,
) error{OutOfMemory}![]const u8 {
    const active = redactor orelse return input;
    if (active.is_empty() or input.len == 0) return input;
    return vault_redact.redact_slice(arena, active, input) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
}

/// The file with the whole output of one stream: the one the process thread wrote, else one
/// written here when memory kept the whole stream; "" when there is none.
fn spill_of(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    parts: cap.Parts,
    spill_path: []const u8,
) error{OutOfMemory}![]const u8 {
    if (spill_path.len > 0) return spill_path;
    if (parts.head.len != parts.total) return "";
    return (try spill.write(arena, call_id, parts.head)) orelse "";
}

/// The whole output when it fits the tool cap; else its head and its end around the cut
/// line, which names the spill file with the whole output. A spill file the process thread
/// did not write (an output under HEAD_MAX with too many lines) is written here. Binary output
/// is a note with its size and its spill file. `base`: the folder whose paths show relative
/// (`cwd_relative`); "" keeps them.
fn preview_of(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    parts: cap.Parts,
    spill_path: []const u8,
    base: []const u8,
) error{OutOfMemory}!Preview {
    var cut_parts = parts;
    if (spill.redactor != null and parts.head.len == parts.total) {
        const scrubbed = try redact_text(arena, spill.redactor, parts.head);
        cut_parts = .of_text(scrubbed);
    }
    if (!cap.over(cut_parts, cap.CAP, cap.OUT_LINES)) {
        const cleaned = try model_text.clean(arena, cut_parts.head);
        if (cleaned.binary) {
            const path = try spill_of(arena, spill, call_id, parts, spill_path);
            const note = try binary_note(arena, parts.total, path);
            return .{ .text = try cwd_relative(arena, note, base), .cut = false, .spill = path };
        }
        const scrubbed_text = try redact_text(arena, spill.redactor, cleaned.text);
        return .{ .text = try cwd_relative(arena, scrubbed_text, base), .cut = false };
    }
    const path = try spill_of(arena, spill, call_id, parts, spill_path);
    const kept = (try cap.cut(arena, cut_parts, cap.CAP, cap.CAP_HEAD, cap.OUT_LINES, path, 0)).?;
    const head = try model_text.clean(arena, kept.head);
    const tail = try model_text.clean(arena, kept.tail);
    if (head.binary or tail.binary) {
        const note = try binary_note(arena, parts.total, path);
        return .{ .text = try cwd_relative(arena, note, base), .cut = true, .spill = path };
    }
    const head_text = try redact_text(arena, spill.redactor, head.text);
    const tail_text = try redact_text(arena, spill.redactor, tail.text);
    return .{ .text = try std.mem.concat(arena, u8, &.{
        try cwd_relative(arena, head_text, base),
        kept.note,
        try cwd_relative(arena, tail_text, base),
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

fn render_part(
    arena: std.mem.Allocator,
    parts: cap.Parts,
    max: u64,
    lines: u64,
    path: []const u8,
    line0: u64,
) error{OutOfMemory}![]const u8 {
    const kept = (try cap.cut(
        arena,
        parts,
        @intCast(max),
        @intCast(max / 4),
        @intCast(lines),
        path,
        line0,
    )) orelse return parts.head;
    return std.mem.concat(arena, u8, &.{ kept.head, kept.note, kept.tail });
}

/// The file with the whole raw output (stdout, `[stderr]`, stderr): the one the process thread
/// wrote, else one written here when memory kept both streams whole; "" when there is none.
fn whole_spill(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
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
    return (try spill.write(arena, call_id, raw)) orelse "";
}

const Streams = struct {
    out: Procs.CleanText,
    err: Procs.CleanText,
    path: []const u8,

    fn read(
        arena: std.mem.Allocator,
        spill: *Spill,
        call_id: []const u8,
        finished: Procs.Finished,
    ) error{OutOfMemory}!Streams {
        var out = try clean_stream(
            arena,
            spill.redactor,
            finished.output,
            finished.cut,
            finished.clean,
        );
        const raw = finished.err;
        var err = try clean_stream(arena, spill.redactor, raw.output, raw.cut, raw.clean);
        const path = if (out.binary or err.binary)
            try whole_spill(arena, spill, call_id, finished)
        else
            "";
        if (out.binary) out = measured(try binary_note(arena, finished.total, path), false);
        if (err.binary) err = measured(try binary_note(arena, finished.err.total, path), false);
        return .{ .out = out, .err = err, .path = path };
    }

    fn label(streams: Streams) []const u8 {
        return if (streams.err.bytes == 0) "" else if (streams.out.bytes == 0 or
            streams.out.ends_line) "[stderr]\n" else "\n[stderr]\n";
    }

    fn size(streams: Streams) cap.Size {
        const out = streams.out;
        const err = streams.err;
        return .{
            .bytes = out.bytes + streams.label().len + err.bytes,
            .lines = out.newlines + err.newlines + @intFromBool(out.bytes > 0 and !out.ends_line) +
                @intFromBool(err.bytes > 0) + @intFromBool(err.bytes > 0 and !err.ends_line),
        };
    }
};

fn display_parts(
    arena: std.mem.Allocator,
    clean: Procs.CleanText,
    base: []const u8,
) error{OutOfMemory}!cap.Parts {
    if (base.len > 0) if (clean.display) |parts| return parts;
    const head = try cwd_relative(arena, clean.head, base);
    if (clean.head.len == clean.bytes) return .of_text(head);
    return .{
        .head = head,
        .tail = try cwd_relative(arena, clean.tail, base),
        .total = clean.bytes,
        .newlines = clean.newlines,
    };
}

fn direct_output(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    finished: Procs.Finished,
    streams: Streams,
    base: []const u8,
) error{OutOfMemory}!Preview {
    const out = try display_parts(arena, streams.out, base);
    const err = try display_parts(arena, streams.err, base);
    const total = out.total + err.total;
    const over = total > cap.CAP or line_count(out) + line_count(err) > cap.OUT_LINES;
    var path = streams.path;
    if (over and path.len == 0) path = try whole_spill(arena, spill, call_id, finished);
    const bytes = share(out.total, err.total, cap.CAP);
    const lines = share(line_count(out), line_count(err), cap.OUT_LINES);
    const label = streams.label();
    const line0 = out.newlines + std.mem.count(u8, label, "\n");
    return .{ .text = try std.mem.concat(arena, u8, &.{
        try render_part(arena, out, bytes.out, lines.out, path, 0),
        label,
        try render_part(arena, err, bytes.err, lines.err, path, line0),
    }), .cut = over, .spill = path };
}

/// A script's output and the end marker of its cut ("" when it is whole).
const ScriptOutput = struct { preview: Preview, mark: []const u8 };

fn clean_stream(
    arena: std.mem.Allocator,
    redactor: ?*const vault_redact.Redactor,
    bytes: []const u8,
    cut: bool,
    captured: ?Procs.CleanText,
) error{OutOfMemory}!Procs.CleanText {
    if (cut) {
        var clean = captured.?;
        if (redactor) |active| {
            if (!active.is_empty()) {
                clean.head = try redact_text(arena, active, clean.head);
                clean.tail = try redact_text(arena, active, clean.tail);
                clean.diagnostics = try redact_text(arena, active, clean.diagnostics);
                if (clean.display) |parts| {
                    clean.display = .{
                        .head = try redact_text(arena, active, parts.head),
                        .tail = try redact_text(arena, active, parts.tail),
                        .total = parts.total,
                        .newlines = parts.newlines,
                    };
                }
            }
        }
        return clean;
    }
    const clean = try model_text.clean(arena, bytes);
    if (clean.binary) return measured(clean.text, true);
    const scrubbed = try redact_text(arena, redactor, clean.text);
    return measured(scrubbed, false);
}

fn measured(text: []const u8, binary: bool) Procs.CleanText {
    return .{
        .head = text,
        .tail = text,
        .diagnostics = text,
        .bytes = text.len,
        .newlines = std.mem.count(u8, text, "\n"),
        .ends_line = std.mem.endsWith(u8, text, "\n"),
        .binary = binary,
    };
}

/// Render the captured streams. Counts describe the model text, not the saved file, which
/// can be masked, short or absent. Binary streams contribute their rendered notes instead.
fn script_output(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    finished: Procs.Finished,
    streams: Streams,
) error{OutOfMemory}!ScriptOutput {
    const out = streams.out;
    const err = streams.err;
    var path = streams.path;
    const label = streams.label();
    const size = streams.size();
    const text = if (err.bytes == 0 or out.head.len < out.bytes)
        out.head
    else
        try std.mem.concat(arena, u8, &.{ out.head, label, err.head });
    if (!size.over()) return .{
        .preview = .{ .text = text, .cut = false, .spill = path },
        .mark = "",
    };
    if (path.len == 0) path = try whole_spill(arena, spill, call_id, finished);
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
    shells: *Procs,
    finished: Procs.NoticeInput,
    command: []const u8,
    lines: SandboxLines,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}![]const u8 {
    var text: []const u8 = "";
    if (finished.sandbox) |index| if (shells.profiles[index]) |base| {
        // The paths the user allowed since the start are not hidden now.
        var shown = base;
        shown.hide = base.hide;
        const profile = &shown;
        const out = finished.output;
        const err = finished.err;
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
                stop,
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

/// The time limit of a foreground command.
const Limit = struct {
    seconds: f64,
    /// No timeout was given: the default applies.
    default: bool = false,

    fn of(args: Args, command: []const u8, promote_on_limit: bool) Limit {
        // A limit that is not a number above 0 is no limit given: the default applies.
        const given = args.number("timeout") orelse 0;
        var limit: Limit = .{ .seconds = given, .default = !(given > 0) };
        if (limit.default) {
            limit.seconds = if (promote_on_limit) PROMOTE_S_DEFAULT else TIMEOUT_S_DEFAULT;
        }
        // `sleep 150; echo x` with no timeout: the wait it asks for and room for the rest.
        if (!promote_on_limit) {
            const sleeps = bash_facts.plain_sleeps(command);
            if (limit.default and sleeps >= limit.seconds) limit = .{
                .seconds = sleeps + bash_facts.SLEEP_ROOM_S,
            };
        }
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
    if (finished.fresh) {
        facts.code = exit_code(finished.end);
        return facts;
    }
    if (stop != .none) {
        // A warm shell outside the pool runs only this command: the kill ended it.
        if (!finished.pooled) {
            facts.code = bash_facts.EXIT_KILLED;
            return facts;
        }
        // A pooled shell that wrote no markers within the grace after the kill was replaced
        // (or it died): the command's exit is unknown.
        facts.code = switch (finished.end) {
            .signaled, .crashed => bash_facts.EXIT_UNKNOWN,
            .exited, .failed_start => bash_facts.EXIT_KILLED,
        };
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
fn filtered_heavy_build(command: []const u8) bool {
    if (!build_gate.is_heavy(command)) return false;
    var quote: u8 = 0;
    var seg_start: usize = 0;
    var pipeline_heavy = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const c = command[i];
        const next: u8 = if (i + 1 < command.len) command[i + 1] else 0;
        if (quote != 0) {
            if (c == '\\' and quote == '"') {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        if (c == '\\') {
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c == ';' or c == '\n' or (c == '&' and next == '&') or (c == '|' and next == '|')) {
            const seg = command[seg_start..i];
            if (pipeline_heavy and segment_is_pipe_filter(seg)) return true;
            pipeline_heavy = false;
            if ((c == '&' and next == '&') or (c == '|' and next == '|')) i += 1;
            seg_start = i + 1;
            continue;
        }
        if (c == '|') {
            const seg = command[seg_start..i];
            if (pipeline_heavy and segment_is_pipe_filter(seg)) return true;
            if (!pipeline_heavy and build_gate.is_heavy(seg)) pipeline_heavy = true;
            if (next == '&') i += 1;
            seg_start = i + 1;
        }
    }
    const tail_seg = command[@min(seg_start, command.len)..];
    return pipeline_heavy and segment_is_pipe_filter(tail_seg);
}

fn segment_is_pipe_filter(segment: []const u8) bool {
    const Wrapper = enum { command, env };
    const Filter = enum { grep, head, tail };
    var words = std.mem.tokenizeAny(u8, segment, " \t\r\n");
    const word = while (words.next()) |token| {
        const assignment = std.mem.findScalar(u8, token, '=') != null and token[0] != '-';
        if (!assignment and std.meta.stringToEnum(Wrapper, token) == null) break token;
    } else return false;
    const base_name = word[if (std.mem.findScalarLast(u8, word, '/')) |at| at + 1 else 0..];
    return std.meta.stringToEnum(Filter, base_name) != null;
}

fn read_start(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    if (path.len == 0) return "";
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer file.close(io);
    const size = (file.stat(io) catch return "").size;
    const length: usize = @intCast(@min(size, FAILURE_READ_MAX));
    const buffer = try arena.alloc(u8, length);
    const got = file.readPositionalAll(io, buffer, 0) catch 0;
    return buffer[0..got];
}

fn failure_source_text(
    arena: std.mem.Allocator,
    io: std.Io,
    finished: Procs.Finished,
    streams: Streams,
) error{OutOfMemory}![]const u8 {
    if (!finished.cut and !finished.err.cut) {
        if (streams.out.head.len == 0) return streams.err.head;
        if (streams.err.head.len == 0) return streams.out.head;
        return arena.print("{s}\n{s}", .{ streams.out.head, streams.err.head });
    }
    if (finished.spill.len > 0) {
        const raw_spill = try read_start(arena, io, finished.spill);
        if (raw_spill.len > 0) return (try model_text.clean(arena, raw_spill)).text;
    }
    return arena.print("{s}\n{s}\n{s}\n{s}", .{
        streams.out.head, streams.out.tail, streams.err.head, streams.err.tail,
    });
}

fn write_failure_block(
    writer: *std.Io.Writer,
    code: i64,
    ms: u64,
    block: failure_lines.Block,
    spill_path: []const u8,
    total_lines: u64,
) std.Io.Writer.Error!void {
    try writer.print("exit {d}, ", .{code});
    try bash_facts.write_time(writer, ms);
    try writer.writeAll("; ");
    if (block.errors > 0) {
        try writer.print("{d} {s}", .{
            block.errors,
            if (block.errors == 1) "error" else "errors",
        });
        if (block.failed_tests > 0) try writer.writeAll(", ");
    }
    if (block.failed_tests > 0) {
        try writer.print("{d} {s} failed", .{
            block.failed_tests,
            if (block.failed_tests == 1) "test" else "tests",
        });
    }
    if (spill_path.len > 0) {
        try writer.print("; log {s} ({d} {s})", .{
            spill_path,
            total_lines,
            if (total_lines == 1) "line" else "lines",
        });
    }
    try writer.writeByte('\n');
    for (block.lines) |line| {
        try writer.writeAll(line);
        try writer.writeByte('\n');
    }
}

fn command_end(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    command: []const u8,
    raw: Procs.Finished,
    limit: Limit,
    want: DetailsWant,
    base: []const u8,
    presentation: Presentation,
    changed: []const []const u8,
    known: ?bash_known.Context,
    stack: []const u8,
    prompt_variant: PromptVariant,
) error{OutOfMemory}!Result {
    var finished = raw;
    if (raw.end == .failed_start and raw.missing.count() == 0) {
        const errno = errno_name(raw.end.failed_start);
        finished.output = try arena.print("cannot start bash: E{s}", .{errno});
        finished.total = finished.output.len;
    }
    if (finished.stop == .interrupt) return interrupted();
    if (finished.group_full) return files.fail(arena, "bash ended the new background processes: " ++
        "this run already keeps 64 live process groups", .{});
    if (finished.missing.count() > 0) return missing_capabilities(arena, finished);
    const streams = try Streams.read(arena, spill, call_id, finished);
    const script = if (presentation == .script)
        try script_output(arena, spill, call_id, finished, streams)
    else
        null;
    // A direct call shows the paths under the session's folder relative.
    const relative_base = if (presentation == .direct) base else "";
    const preview = if (script) |cut| cut.preview else try direct_output(
        arena,
        spill,
        call_id,
        finished,
        streams,
        relative_base,
    );
    const shown = preview;
    // The sandbox lines and the outer sandbox's notice are a part of stderr: output.
    const no_output = shown.text.len == 0;
    var facts = facts_of(finished, limit, base, no_output);
    const stderr = streams.err.tail;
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
        streams.out.diagnostics, streams.err.diagnostics,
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
    const trailer = switch (presentation) {
        .direct => true,
        .script => facts.failed(),
        .user => false,
    };
    const shell_result = prompt_variant == .shell_result and presentation != .user;
    const filtered_build = shell_result and filtered_heavy_build(command);
    var effective_preview = preview;
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var used_failure_block = false;
    if (shell_result and !filtered_build and facts.stop == .none and
        facts.code != 0 and facts.benign == .none)
    {
        const source = try failure_source_text(arena, spill.io, finished, streams);
        const source_shown = try cwd_relative(arena, source, relative_base);
        const block = try failure_lines.parse_block(arena, source_shown);
        if (block.lines.len > 0) {
            used_failure_block = true;
            const log_path = if (preview.spill.len > 0)
                preview.spill
            else
                try whole_spill(arena, spill, call_id, finished);
            effective_preview.spill = log_path;
            write_failure_block(
                writer,
                facts.code,
                facts.ms,
                block,
                log_path,
                streams.size().lines,
            ) catch return error.OutOfMemory;
            if (facts.files.len > 0) {
                const changed_shown_max: usize = 30;
                writer.writeAll("[changed: ") catch return error.OutOfMemory;
                const shown_files = facts.files[0..@min(facts.files.len, changed_shown_max)];
                for (shown_files, 0..) |file_path, index| {
                    if (index > 0) writer.writeAll(", ") catch return error.OutOfMemory;
                    writer.writeAll(file_path) catch return error.OutOfMemory;
                }
                writer.writeAll("]\n") catch return error.OutOfMemory;
            }
        }
    }
    if (!used_failure_block) {
        const line_end = shown.text.len > 0 and shown.text[shown.text.len - 1] != '\n';
        writer.writeAll(shown.text) catch return error.OutOfMemory;
        if (trailer) {
            if (line_end) writer.writeByte('\n') catch return error.OutOfMemory;
            bash_facts.write_trailer(writer, facts) catch return error.OutOfMemory;
        }
        // The marker of a script's cut ends the text, after the trailer.
        if (script) |cut| writer.writeAll(cut.mark) catch return error.OutOfMemory;
        if (presentation == .user and preview.cut) {
            if (line_end) writer.writeByte('\n') catch return error.OutOfMemory;
            writer.writeAll(USER_CUT) catch return error.OutOfMemory;
        }
        if (filtered_build) {
            const written = out.written();
            if (written.len > 0 and written[written.len - 1] != '\n') {
                writer.writeByte('\n') catch return error.OutOfMemory;
            }
            writer.writeAll(FILTERED_BUILD_LINE) catch return error.OutOfMemory;
        }
    }
    const details = if (want.structured)
        try details_of(
            arena,
            finished,
            streams,
            details_facts,
            effective_preview,
            presentation,
            want.output,
        )
    else
        "";
    return .{
        .text = out.written(),
        .details_json = details,
        .failed = facts.failed(),
        .test_passed = finished.stop == .none and finished.end == .exited and
            finished.end.exited == 0 and !finished.cut and !finished.err.cut and
            changed.len == 0 and effective_preview.spill.len == 0 and !filtered_build,
    };
}

/// The details JSON of a foreground command: the facts of its end, the size of its whole
/// output and, for a script's call, the output's tail.
fn details_of(
    arena: std.mem.Allocator,
    finished: Procs.Finished,
    streams: Streams,
    facts: bash_facts.Facts,
    preview: Preview,
    presentation: Presentation,
    with_output: bool,
) error{OutOfMemory}![]const u8 {
    const size = streams.size();
    const tail = if (presentation == .script and size.bytes > 0) bash_facts.text_tail(
        try std.mem.concat(arena, u8, &.{ streams.out.tail, streams.label(), streams.err.tail }),
        bash_facts.TAIL_LINES,
        bash_facts.TAIL_BYTES,
    ) else null;
    var extra: std.Io.Writer.Allocating = .init(arena);
    if (with_output) {
        extra.writer.writeAll(",\"output\":") catch return error.OutOfMemory;
        std.json.Stringify.encodeJsonString(preview.text, .{}, &extra.writer) catch
            return error.OutOfMemory;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    bash_facts.write_details(&out.writer, .{
        .facts = facts,
        .stdout_bytes = finished.total,
        .stderr_bytes = finished.err.total,
        .warm = builtin.os.tag != .windows and !finished.fresh and finished.end != .failed_start,
        .lines = size.lines,
        .spill = preview.spill,
        .tail = tail,
        .cwd = finished.cwd,
    }, extra.written()) catch return error.OutOfMemory;
    return out.written();
}

/// The longest job time limit a call gives: its nanoseconds fit in u64.
const JOB_TIMEOUT_S_MAX: f64 = 1 << 32;
/// The most bytes of a job's output file a read takes: its last ones.
const JOB_READ_MAX: u32 = 1 << 20;

/// The number of a job id `bN`; null for any other text.
pub fn job_number_of(id: []const u8) ?u32 {
    if (id.len < 2 or id.len > 11 or id[0] != 'b' or id[1] == '0') return null;
    for (id[1..]) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(u32, id[1..], 10) catch null;
}

/// A job id that names no job of this session: the id as given and the jobs it can read.
fn unknown_job(
    arena: std.mem.Allocator,
    shells: *Procs,
    given: []const u8,
) error{OutOfMemory}!Result {
    var numbers: [Procs.JOB_NUMBERS_MAX]u32 = undefined;
    var known: std.Io.Writer.Allocating = .init(arena);
    for (shells.job_numbers(&numbers), 0..) |n, i| {
        const comma = if (i > 0) ", " else "";
        known.writer.print("{s}b{d}", .{ comma, n }) catch return error.OutOfMemory;
    }
    const list = if (known.written().len > 0) known.written() else "none";
    var quoted: std.Io.Writer.Allocating = .init(arena);
    bash_facts.write_string(&quoted.writer, given) catch return error.OutOfMemory;
    return files.fail(
        arena,
        "no background job {s} in this session (jobs: {s}); a job ends with the session",
        .{ quoted.written(), list },
    );
}

/// A job's time limit in seconds from the call's `timeout`; 0: none.
fn job_limit(args: Args) f64 {
    const wanted = args.number("timeout") orelse 0;
    if (!(wanted > 0)) return 0;
    return @min(wanted, JOB_TIMEOUT_S_MAX);
}

/// A started background job: its id, its shell's pid, its output file and how to read it.
fn job_started(
    arena: std.mem.Allocator,
    shells: *Procs,
    id: Procs.SlotId,
    limit_s: f64,
    structured: bool,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}!Result {
    const start = try shells.job_start(id, arena);
    if (start.failed != null or start.spill.len == 0) {
        // The output file opens after the shell starts: a job with no file ends at once.
        shells.cancel(id, .kill);
        if (shells.wait(id, stop, KILL_WAIT_NS, false)) _ = try shells.take(id, arena);
        if (start.failed) |failure|
            return files.fail(arena, "cannot start bash: E{s}", .{errno_name(failure)});
        return files.fail(arena, "cannot write the job's output file {s}", .{start.lost_spill});
    }
    const job = try arena.print("b{d}", .{shells.job_number(id)});
    const note = if (limit_s > 0)
        try arena.print("Its timeout is {d} s; wait does not extend it.", .{limit_s})
    else
        "It has no timeout.";
    const text = try arena.print(
        "started background job {s} (pid {d}); its output goes to {s}\n" ++
            "run{{job=\"{s}\"}} gives its state and output tail, " ++
            "run{{job=\"{s}\", wait=60}} waits up to 60 s for its end, " ++
            "run{{job=\"{s}\", kill=true}} ends it. {s} It ends with the session.\n",
        .{ job, start.pid, start.spill, job, job, job, note },
    );
    var details: std.Io.Writer.Allocating = .init(arena);
    if (structured) write_started(&details.writer, job, start.spill) catch
        return error.OutOfMemory;
    return .{ .text = text, .details_json = details.written() };
}

const StartFailure = @FieldType(@FieldType(Procs.Finished, "end"), "failed_start");

/// The POSIX error of a shell that did not start, with no leading E (`NOENT` of `ENOENT`): its
/// errno, else, when the start was refused before a system call, the errno of the same cause.
fn errno_name(failure: StartFailure) []const u8 {
    if (builtin.os.tag != .windows and failure.code > 0 and failure.code <= std.math.maxInt(u16)) {
        const errno: std.c.E = @fromBackingInt(@as(u16, @intCast(failure.code)));
        if (std.enums.tagName(std.c.E, errno)) |name| return name;
    }
    return switch (failure.reason) {
        .not_found => "NOENT",
        .access_denied => "ACCES",
        .not_executable => "NOEXEC",
        .bad_argument => "INVAL",
        .system_resources => "AGAIN",
    };
}

/// The details of a started job: the keys of a job read, with nothing read yet.
fn write_started(
    writer: *std.Io.Writer,
    job: []const u8,
    spill: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"job\":");
    try bash_facts.write_string(writer, job);
    try writer.writeAll(",\"state\":\"running\",\"exit\":-1,\"ms\":0," ++
        "\"lines\":0,\"bytes\":0,\"tail\":\"\",\"spill\":");
    try bash_facts.write_string(writer, spill);
    try writer.writeByte('}');
}

/// Strips inherited shell-function exports (`BASH_FUNC_*`), startup/hook variables
/// (`BASH_ENV`, `ENV`, `CDPATH`, `GLOBIGNORE`, `PROMPT_COMMAND`, `BASHOPTS:expand_aliases`),
/// and unsafe relative/empty POSIX `PATH` segments from `shells` before command dispatch.
/// Returns the closed set of shadow reasons stripped or sanitized.
pub fn enforce_shell_hygiene(
    arena: std.mem.Allocator,
    shells: *Procs,
) error{OutOfMemory}!std.EnumSet(shell_hygiene.ShadowReason) {
    if (shells.shell_kind != .bash) return .empty;
    const plan = blk: {
        shells.mutex.lockUncancelable(shells.io);
        defer shells.mutex.unlock(shells.io);
        break :blk try shell_hygiene.plan_env_sanitization(
            arena,
            shells.env_next orelse shells.env,
            builtin.os.tag != .windows,
        );
    };
    if (plan.changes.len == 0) return plan.reasons;
    const changes = try arena.alloc(Procs.EnvChange, plan.changes.len);
    for (plan.changes, 0..) |patch, idx| {
        changes[idx] = .{ .name = patch.name, .value = patch.value };
    }
    try shells.set_env(changes);
    return plan.reasons;
}

fn hygiene_prologue(shell: Procs.ShellKind) []const u8 {
    return switch (shell) {
        .bash => shell_hygiene.BASH_PROLOGUE,
        .powershell => "",
    };
}

/// The export of the session's scratch folder before a bash call's command; "" when there
/// is none or it cannot be made. The folder is made at each call: a command may remove it.
fn scratch_export(
    arena: std.mem.Allocator,
    io: std.Io,
    scratch: []const u8,
    shell: Procs.ShellKind,
) error{OutOfMemory}![]const u8 {
    if (scratch.len == 0) return "";
    // A folder that cannot be made (a file is there, no access) is not exported.
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return "";
    return shell_export(arena, shell, "YMIR_SCRATCH", scratch);
}
fn shell_export(
    arena: std.mem.Allocator,
    shell: Procs.ShellKind,
    name: []const u8,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    return switch (shell) {
        .bash => arena.print("export {s}='{s}'; ", .{
            name, try std.mem.replaceOwned(u8, arena, path, "'", "'\\''"),
        }),
        .powershell => blk: {
            // PowerShell about_Quoting_Rules: smart quotes are also string delimiters.
            var escaped = path;
            for ([_][]const u8{ "'", "‘", "’", "‚", "‛" }) |quote| {
                const doubled = try std.mem.concat(arena, u8, &.{ quote, quote });
                escaped = try std.mem.replaceOwned(u8, arena, escaped, quote, doubled);
            }
            break :blk arena.print("$env:{s}='{s}'; ", .{ name, escaped });
        },
    };
}

// no reference test: git grep -in powershell a0301b53d -- src
test "Windows review: scratch export keeps PowerShell quote forms inside the path" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const project = try std.fs.path.join(arena, &.{ root, "a'‘’‚‛; marker; #", "scratch" });
    const escaped = try std.fs.path.join(arena, &.{
        root,
        "a''‘‘’’‚‚‛‛; marker; #",
        "scratch",
    });
    const expected = try arena.print("$env:YMIR_SCRATCH='{s}'; ", .{escaped});
    try testing.expectEqualStrings(expected, try scratch_export(
        arena,
        testing.io,
        project,
        .powershell,
    ));
}

const test_report = @import("../codemode/test_report.zig");

fn clean_test_pass(
    arena: std.mem.Allocator,
    format: test_report.Format,
    finished: Procs.Finished,
) error{OutOfMemory}!bool {
    const output = try arena.print("{s}\n{s}", .{ finished.output, finished.err.output });
    const report = try test_report.parse(arena, format, output);
    return report.failed == 0 and report.failures.len == 0 and !report.timed_out;
}

pub const ReuseCall = struct {
    harness: *Harness,
    options: catalog.StartOptions,
};

/// The bash tool. `procs` is null when the machine has no bash.
pub fn run(
    arena: std.mem.Allocator,
    procs: ?*Procs,
    spill: *Spill,
    args: Args,
    call_id: []const u8,
    want: DetailsWant,
    stop: *const std.atomic.Value(bool),
    presentation: Presentation,
    lines: ?SandboxLines,
    changed: *ChangedFiles,
    known: bash_known.Context,
    reuse: ReuseCall,
) error{OutOfMemory}!Result {
    const shells = procs orelse {
        const job: []const u8 = args.string("job") orelse "";
        if (args.boolean("background") or job.len > 0)
            return files.fail(arena, NO_BASH, .{});
        const command = args.string("command") orelse "";
        const unavailable: Procs.Finished = .{
            .end = .{ .failed_start = .{ .reason = .not_found, .code = 0 } },
            .stop = .none,
            .machine = .none,
            .missing = .empty,
            .output = "",
            .head = "",
            .total = 0,
            .newlines = 0,
            .cut = false,
            .err = .{},
            .spill = "",
            .cwd = "",
            .ms = 0,
        };
        return command_end(
            arena,
            spill,
            call_id,
            command,
            unavailable,
            .of(args, command, false),
            want,
            "",
            presentation,
            &.{},
            null,
            "",
            reuse.harness.prompt_variant,
        );
    };
    const structured = want.structured;
    // A job is named by its id, a string: any other value names none.
    const job = args.string("job") orelse "";
    if (args.boolean("status_only") and job.len == 0) return files.fail(
        arena,
        "status_only requires an owned background job; no command ran",
        .{},
    );
    if (job.len > 0) return run_job(
        arena,
        shells,
        args,
        job,
        structured,
        stop,
        reuse.harness.prompt_variant,
    );
    // A command that is not a string is no command.
    const command = args.string("command") orelse "";
    if (std.mem.trim(u8, command, " \t\r\n\x0b\x0c").len == 0)
        return files.fail(arena, "command is empty", .{});
    const background = args.boolean("background");
    const promote_on_limit = presentation != .user and !background and
        reuse.options.bash_purpose == .tool;
    const limit: Limit = .of(args, command, promote_on_limit);
    if (command.len > Procs.COMMAND_MAX)
        return files.fail(arena, "the command is longer than {d} bytes", .{Procs.COMMAND_MAX});
    if (std.mem.findScalar(u8, command, 0) != null)
        return files.fail(arena, "the command has a NUL byte", .{});
    if (stop.load(.acquire)) return interrupted();

    const harness = reuse.harness;
    const options = reuse.options;
    const io = shells.io;
    // A wait loop on a file that cannot be there never ends: the model's command does not run.
    if (presentation != .user and shells.shell_kind == .bash) {
        if (bash_facts.wait_path(command)) |waited| switch (waited) {
            .unexpanded => |word| return files.fail(
                arena,
                bash_facts.WAIT_UNEXPANDED,
                .{ word, word },
            ),
            .literal => |path| {
                const there = std.Io.Dir.cwd().access(io, path, .{});
                if (there == error.FileNotFound) return files.fail(
                    arena,
                    bash_facts.WAIT_MISSING,
                    .{ path, path },
                );
            },
            .relative => |from| {
                const cwd = std.Io.Dir.cwd();
                const path = try std.fs.path.resolveAllocPosix(arena, &.{ from.folder, from.path });
                const folder = try std.fs.path.resolveAllocPosix(
                    arena,
                    &.{ shells.root, from.folder },
                );
                const full = try std.fs.path.resolveAllocPosix(arena, &.{ shells.root, path });
                // With no such folder the cd fails and the loop does not start: bash says so.
                const entered = cwd.access(io, folder, .{}) != error.FileNotFound;
                // The refusal names the path from the working folder, which wait_for takes.
                if (entered and cwd.access(io, full, .{}) == error.FileNotFound) {
                    return files.fail(arena, bash_facts.WAIT_MISSING, .{ path, path });
                }
            },
        };
    }
    const cache = &harness.test_reuse;
    const source_call = if (options.parent_call_id.len > 0)
        options.parent_call_id
    else
        options.call_id;
    const is_bash = shells.shell_kind == .bash;
    const helper = is_bash and options.bash_purpose == .test_runner and !background and
        cache.matches_shell(io, command, .hit);
    if (helper) if (shells.quiet_epoch()) |epoch| {
        if (!stop.load(.acquire) and cache.skip_shell(io, command, epoch)) return .{
            .text = "",
            .details_json = "{\"exit\":0,\"ms\":0}",
            .reuse_skipped = true,
        };
    };
    const eligible = is_bash and !background and options.bash_purpose == .tool and
        source_call.len > 0 and
        presentation != .user and cache.generation_if_idle(io) != null;
    const format = if (eligible) try bash_known.single_test(arena, known, command) else null;
    const stamp = if (format != null) try harness.test_stamp(arena) else null;
    const query: TestReuse.Query = .{ .key = if (stamp != null) TestReuse.key(try arena.print(
        "{t}:{d}:{d}:{t}:{s}",
        .{
            presentation,
            @intFromBool(want.structured),
            @intFromBool(want.output),
            format.?,
            command,
        },
    )) else @splat(0) };
    if (stamp) |before| if (try cache.lookup(arena, io, .bash, before, query)) |hit| {
        if (stop.load(.acquire)) return interrupted();
        var result = hit.result;
        result.text = try TestReuse.append_note(arena, result.text, hit.note);
        result.reuse_skipped = true;
        return result;
    };
    // A heavy build: the disk floor first, then a build slot. A foreground run frees it when
    // this call returns, whether the build passed or failed; a job holds it until it ends.
    var build_slot: ?build_gate.Slot = null;
    defer if (build_slot) |*slot| slot.release(io);
    if (build_gate.is_heavy(command)) {
        const gate = shells.build_gate;
        if (build_gate.free_bytes(shells.root)) |free| {
            if (try build_gate.floor_refusal(arena, free, gate.floor_bytes)) |text|
                return files.fail(arena, "{s}", .{text});
        }
        const wait_ms = limit.ns() / std.time.ns_per_ms;
        switch (build_gate.take(io, gate, stop, wait_ms, want.status)) {
            .slot => |slot| build_slot = slot,
            .unlimited => {},
            .stopped => return interrupted(),
            .timed_out => return files.fail(arena, "{s}", .{
                try build_gate.wait_refusal(arena, gate.slots, wait_ms),
            }),
        }
    }

    const known_test = switch (options.bash_purpose) {
        .spec_test => background,
        .test_runner => !background and cache.matches_shell(io, command, .ticket),
        .tool, .git_query, .refs_scan => stamp != null,
    };
    cache.begin_run(io, known_test);
    var running = true;
    defer if (running) cache.end_effect(io);
    // A job has no time limit unless the call gives one: it ends with the session.
    const job_limit_s: f64 = if (background) job_limit(args) else 0;
    const repository = if (background or (is_bash and ChangedFiles.looks_only(command)))
        null
    else
        try ChangedFiles.git_root(arena, changed.io, shells.root);
    var call: status.Call = if (background) .{} else try .open(
        arena,
        shells.io,
        shells.status_owner,
    );
    defer call.close(shells.io);
    if (is_bash) _ = try enforce_shell_hygiene(arena, shells);
    const status_line = if (call.path.len != 0)
        try shell_export(arena, shells.shell_kind, "YMIR_TOOL_STATUS", call.path)
    else
        "";
    const export_line = try std.mem.concat(arena, u8, &.{
        hygiene_prologue(shells.shell_kind),
        status_line,
        try scratch_export(arena, shells.io, shells.scratch, shells.shell_kind),
    });
    const started = std.Io.Timestamp.now(changed.io, .real);
    const id = shells.submit(.{
        .status_export = export_line,
        .tracked_test = known_test,
        .add_stderr = !background,
        .direct = presentation == .direct,
        .keep_group = !background,
        .command = command,
        // The foreground waiter posts cancellation at its own deadline.
        .timeout_ns = @intFromFloat(job_limit_s * std.time.ns_per_s),
        .job = background,
        .streams = if (background or want.merged) .merged else .split,
        .track_sandbox = (lines != null or !is_bash) and !background,
        .call_id = call_id,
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
        if (build_slot) |slot| shells.hold_build_slot(id, slot);
        build_slot = null;
        return job_started(arena, shells, id, job_limit_s, structured, stop);
    }
    const stack = switch (try wait_foreground(
        arena,
        shells,
        id,
        stop,
        limit,
        changed.io,
        &call,
        want.status,
        promote_on_limit,
    )) {
        .ended => |s| s,
        .promoted => |number| {
            if (build_slot) |slot| shells.hold_build_slot(id, slot);
            build_slot = null;
            const peek = try shells.peek(id, arena);
            return promoted_job_result(
                arena,
                shells.io,
                spill.redactor orelse shells.redactor,
                number,
                limit,
                peek,
                structured,
            );
        },
        .not_watched => return files.fail(arena, outcome.NOT_WATCHED, .{}),
    };
    const finished = result: {
        defer shells.release_ended(id);
        const input = shells.notice_input(id);
        const notice = if (lines) |model|
            try sandbox_notice(arena, shells, input, command, model, stop)
        else
            "";
        const suffix = if (input.inherited)
            try std.mem.concat(arena, u8, &.{ notice, INHERITED_SANDBOX_NOTICE })
        else
            notice;
        break :result try shells.result_with_notice(id, arena, suffix);
    };
    const changed_files = if (repository) |root|
        try changed.since(arena, root, started)
    else
        &.{};
    const result = try command_end(
        arena,
        spill,
        call_id,
        command,
        finished,
        limit,
        want,
        shells.root,
        presentation,
        changed_files,
        known,
        stack,
        harness.prompt_variant,
    );
    cache.end_effect(io);
    running = false;
    if (stamp) |before| if (result.test_passed and !stop.load(.acquire) and
        try clean_test_pass(arena, format.?, finished))
    {
        if (try harness.test_stamp(arena)) |after| if (std.meta.eql(before, after)) {
            try cache.save(harness.gpa, io, .{
                .kind = .bash,
                .stamp = before,
                .query = query,
                .origin = .{ .call = source_call, .line = options.line },
                .result = result,
            });
        };
    };
    return result;
}

const ForegroundWait = union(enum) {
    ended: []const u8,
    promoted: u32,
    not_watched,
};

/// Waits for a foreground command until its limit. When `promote_on_limit` and `limit.default`
/// hold, promotes the running command to a background job instead of killing it. Otherwise
/// posts the timeout before attempting a diagnostic, so diagnostic failure cannot leave a
/// command or its slot behind.
fn wait_foreground(
    arena: std.mem.Allocator,
    shells: *Procs,
    id: Procs.SlotId,
    stop: *const std.atomic.Value(bool),
    limit: Limit,
    io: std.Io,
    call: *status.Call,
    observer: ?status.Observer,
    promote_on_limit: bool,
) error{OutOfMemory}!ForegroundWait {
    if (shells.wait_status(id, stop, limit.ns(), true, call, observer)) return .{ .ended = "" };
    var stack: []const u8 = "";
    // A stop asked an interrupt already: the command ends by it, with no stack.
    if (!stop.load(.acquire)) {
        if (promote_on_limit and limit.default) {
            switch (shells.promote_to_job(id)) {
                .promoted => |number| return .{ .promoted = number },
                .already_ended => return .{ .ended = "" },
                .too_many_jobs => {},
            }
        }
        const pid = shells.timeout_stack_pid(id);
        defer shells.cancel(id, .timeout);
        stack = proc_stacks.hang_stack(arena, io, pid) catch "";
    }
    if (!shells.wait(id, stop, null, true)) return .not_watched;
    return .{ .ended = stack };
}

test "harness bash: timeout ends the slot if stack allocation fails" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var clock: @import("../clock.zig").SystemClock = .init(io);
    var shells: Procs = undefined;
    try shells.start(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = &.{"PATH=/bin:/usr/bin"},
        .spill_dir = root,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer shells.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var call: status.Call = .{};
    const fifo_path = try arena.printSentinel("{s}/ready.fifo", .{root}, 0);
    const mkfifo_fn = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    }.mkfifo;
    try testing.expectEqual(@as(c_int, 0), mkfifo_fn(fifo_path, 0o600));
    const ready_fd = std.c.open(fifo_path, .{
        .ACCMODE = .RDWR,
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    try testing.expect(ready_fd >= 0);
    defer _ = std.c.close(ready_fd);
    const id = try shells.submit(.{
        .command = "echo ok > ready.fifo; exec sleep 300",
        .keep_group = true,
    });
    var pfd = [1]std.c.pollfd{.{ .fd = ready_fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expect(std.c.poll(&pfd, 1, 5_000) > 0);
    try testing.expect(shells.shell_pid(id) > 1);
    const waited = try wait_foreground(
        testing.failing_allocator,
        &shells,
        id,
        &stop,
        .{ .seconds = 0.01 },
        io,
        &call,
        null,
        false,
    );
    try testing.expectEqualStrings("", waited.ended);
    try testing.expectEqual(Procs.Stop.timeout, (try shells.take(id, arena)).stop);
    const next = try shells.submit(.{ .command = "echo ready" });
    try testing.expect(shells.wait(next, &stop, std.time.ns_per_s, true));
    try testing.expectEqualStrings("ready\n", (try shells.take(next, arena)).output);
}

/// A user's shell line (`command/exec`) that ended, as its item keeps it.
pub const UserEnd = struct {
    /// The output within the tool cap, then USER_CUT when it is cut.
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
            .{ .structured = false },
            base,
            .user,
            &.{},
            null,
            "",
            .reference,
        );
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    return .{ .text = result.text, .exit = exit, .failed = result.failed };
}

/// run{job=ID, wait?, kill?, status_only?}: the job's state, its output's tail (none for a
/// status read) and its facts line. An ended job that a call read keeps its record: a later
/// read gives the same end.
fn run_job(
    arena: std.mem.Allocator,
    shells: *Procs,
    args: Args,
    given: []const u8,
    structured: bool,
    stop: *const std.atomic.Value(bool),
    prompt_variant: PromptVariant,
) error{OutOfMemory}!Result {
    const number = job_number_of(given) orelse return unknown_job(arena, shells, given);
    const job = shells.find_job(number) orelse return unknown_job(arena, shells, given);
    const wait_s = args.number("wait") orelse 0;
    var done = false;
    switch (job) {
        .slot => |id| {
            const kill = args.boolean("kill");
            if (kill) shells.cancel(id, .kill);
            const wait_max: f64 = @floatFromInt(WAIT_S_MAX);
            const wait_ns: u64 = if (kill)
                KILL_WAIT_NS
            else if (wait_s > 0)
                @intFromFloat(@min(wait_s, wait_max) * std.time.ns_per_s)
            else
                0;
            done = shells.wait(id, stop, wait_ns, false);
        },
        .record => {},
    }
    const peek = try shells.peek_job(job, arena);
    var result = try job_result(
        arena,
        shells.io,
        shells.redactor,
        number,
        peek,
        args.boolean("status_only"),
        prompt_variant,
    );
    if (!structured) result.details_json = "";
    if (done) shells.retire(job.slot);
    if (prompt_variant != .shell_result and peek.end == null and
        wait_s > @as(f64, @floatFromInt(WAIT_S_MAX)))
    {
        result.text = try arena.print(
            "{s}[a call waits at most {d} s: call run{{job=\"b{d}\", wait=N}} again]\n",
            .{ result.text, WAIT_S_MAX, number },
        );
    }
    return result;
}

/// Maximum UTF-8 bytes kept from a running job's last output line in the one-line summary.
const LAST_LINE_MAX: usize = 200;

/// What a job read took from the job's output file.
const JobRead = struct {
    /// The file's size.
    bytes: u64,
    /// Its last lines, clean.
    tail: []const u8,
    /// Its lines; null when the read took only its end.
    lines: ?u64,
};

fn last_non_empty_line(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0) {
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |nl|
            nl + 1
        else
            0;
        const trimmed = std.mem.trim(u8, text[line_start..end], " \t\r");
        if (trimmed.len > 0) return trimmed;
        if (line_start == 0) break;
        end = line_start - 1;
    }
    return "";
}

fn write_last_line(writer: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    if (line.len == 0) return;
    try writer.writeAll(", last: ");
    if (line.len <= LAST_LINE_MAX) return writer.writeAll(line);
    var cut = LAST_LINE_MAX;
    while (cut > 0 and (line[cut] & 0xc0) == 0x80) cut -= 1;
    try writer.writeAll(line[0..cut]);
    try writer.writeAll("...");
}

fn job_line_count(read: ?JobRead, peek: Procs.Peek) u64 {
    if (peek.spill.len > 0) {
        if (read) |r| {
            if (r.lines) |n| return n;
        }
    }
    if (peek.total == 0) return 0;
    const last_nl = peek.tail.len > 0 and peek.tail[peek.tail.len - 1] == '\n';
    return peek.newlines + @intFromBool(!last_nl);
}

/// Result of a foreground command without `timeout` that reached the default foreground
/// slice and continues as a background job of the same session.
fn promoted_job_result(
    arena: std.mem.Allocator,
    io: std.Io,
    redactor: ?*const vault_redact.Redactor,
    number: u32,
    limit: Limit,
    peek: Procs.Peek,
    structured: bool,
) error{OutOfMemory}!Result {
    const end = try read_end(arena, io, peek.spill);
    const cleaned = try redact_text(arena, redactor, (try model_text.clean(arena, end.bytes)).text);
    const read: JobRead = .{
        .bytes = end.size,
        .tail = bash_facts.text_tail(cleaned, bash_facts.TAIL_LINES, bash_facts.TAIL_BYTES),
        .lines = if (end.bytes.len == end.size) cap.Size.of_text(cleaned).lines else null,
    };
    const total_lines = job_line_count(read, peek);
    const last = last_non_empty_line(cleaned);
    const after_s: u64 = @intFromFloat(limit.seconds);
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.print(
        "running after {d} s: job b{d}, {d} {s}",
        .{ after_s, number, total_lines, if (total_lines == 1) "line" else "lines" },
    ) catch return error.OutOfMemory;
    write_last_line(writer, last) catch return error.OutOfMemory;
    writer.writeByte('\n') catch return error.OutOfMemory;
    var details: std.Io.Writer.Allocating = .init(arena);
    if (structured) {
        write_job_details(&details.writer, .{
            .number = number,
            .state = null,
            .code = bash_facts.EXIT_UNKNOWN,
            .ms = peek.ms,
            .spill = peek.spill,
            .read = read,
            .killed = "",
        }) catch return error.OutOfMemory;
    }
    return .{
        .text = out.written(),
        .details_json = details.written(),
        .failed = false,
    };
}

/// A job read as a result: the tail of its output (none for a status read), then its facts
/// line; the details have job, state, exit (-1 while it runs), ms, spill, then bytes, tail and
/// lines of a read, then killed (timeout or cancelled) for a job that ymir ended.
fn job_result(
    arena: std.mem.Allocator,
    io: std.Io,
    redactor: ?*const vault_redact.Redactor,
    number: u32,
    peek: Procs.Peek,
    status_only: bool,
    prompt_variant: PromptVariant,
) error{OutOfMemory}!Result {
    var state: ?outcome.State = null;
    var code: i64 = bash_facts.EXIT_UNKNOWN;
    if (peek.end) |end| {
        state = (try outcome.of(arena, .{
            .end = end,
            .stop = peek.stop,
            .stop_reason = KILL_REASON,
            .machine = peek.machine,
            .output = "",
        }, NO_COUNTS)).state;
        code = exit_code(end);
        // Only ymir's own stop makes a job cancelled: a signal from elsewhere ends it as an exit.
        if (peek.stop == .none and state.? == .killed) state = .failed;
    }
    const killed: []const u8 = if (state) |s| killed_of(s) orelse "" else "";
    var read: ?JobRead = null;
    var last_line: []const u8 = "";
    if (!status_only) {
        const end = try read_end(arena, io, peek.spill);
        const cleaned = (try model_text.clean(arena, end.bytes)).text;
        const text = try redact_text(arena, redactor, cleaned);
        last_line = last_non_empty_line(text);
        read = .{
            .bytes = end.size,
            .tail = bash_facts.text_tail(text, bash_facts.TAIL_LINES, bash_facts.TAIL_BYTES),
            .lines = if (end.bytes.len == end.size) cap.Size.of_text(text).lines else null,
        };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    var used_failure_block = false;
    if (prompt_variant == .shell_result and !status_only and
        state != null and state.? == .failed and code != 0 and peek.spill.len > 0)
    {
        const raw_spill = try read_start(arena, io, peek.spill);
        if (raw_spill.len > 0) {
            const clean_raw = (try model_text.clean(arena, raw_spill)).text;
            const cleaned = try redact_text(arena, redactor, clean_raw);
            const block = try failure_lines.parse_block(arena, cleaned);
            if (block.lines.len > 0) {
                used_failure_block = true;
                const total_lines = if (read) |r|
                    r.lines orelse cap.Size.of_text(cleaned).lines
                else
                    cap.Size.of_text(cleaned).lines;
                write_failure_block(
                    writer,
                    code,
                    peek.ms,
                    block,
                    peek.spill,
                    total_lines,
                ) catch return error.OutOfMemory;
            }
        }
    }
    if (!used_failure_block) {
        if (prompt_variant == .shell_result) {
            const secs = peek.ms / std.time.ms_per_s;
            if (state) |ended| {
                switch (ended) {
                    .timed_out => writer.print(
                        "b{d} timed out, {d} s\n",
                        .{ number, secs },
                    ) catch return error.OutOfMemory,
                    .killed, .interrupted => writer.print(
                        "b{d} cancelled, {d} s\n",
                        .{ number, secs },
                    ) catch return error.OutOfMemory,
                    .passed, .failed, .not_started, .machine_error => writer.print(
                        "b{d} exit {d}, {d} s\n",
                        .{ number, code, secs },
                    ) catch return error.OutOfMemory,
                }
                if (read) |r| {
                    if (r.tail.len > 0) writer.print("{s}\n", .{r.tail}) catch
                        return error.OutOfMemory;
                }
            } else {
                const total_lines = job_line_count(read, peek);
                writer.print(
                    "b{d} running {d} s, {d} {s}",
                    .{ number, secs, total_lines, if (total_lines == 1) "line" else "lines" },
                ) catch return error.OutOfMemory;
                write_last_line(writer, last_line) catch return error.OutOfMemory;
                writer.writeByte('\n') catch return error.OutOfMemory;
            }
        } else {
            if (read) |r| {
                if (r.tail.len > 0) writer.print("{s}\n", .{r.tail}) catch
                    return error.OutOfMemory;
            }
            write_status(writer, number, state, code, peek.ms, peek.limit_ns, peek.spill) catch
                return error.OutOfMemory;
        }
    }
    var details: std.Io.Writer.Allocating = .init(arena);
    write_job_details(&details.writer, .{
        .number = number,
        .state = state,
        .code = code,
        .ms = peek.ms,
        .spill = peek.spill,
        .read = read,
        .killed = killed,
    }) catch return error.OutOfMemory;
    return .{
        .text = out.written(),
        .details_json = details.written(),
        .failed = state != null and (code != 0 or killed.len > 0),
    };
}

/// The exit code a job read gives: a signal's is the signal number, as the wait status of
/// the job's shell gives it (`si_status`), not the 128 + N of a shell's `$?`.
fn exit_code(end: @FieldType(Procs.Finished, "end")) i64 {
    return switch (end) {
        .exited => |code| code,
        .signaled => |signal| signal,
        .crashed => |code| code,
        .failed_start => 127,
    };
}

const FileEnd = struct { size: u64, bytes: []const u8 };

/// The size of a job's output file and its last JOB_READ_MAX bytes at most. A file that cannot
/// be opened is empty; a read that fails keeps what it read.
fn read_end(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{OutOfMemory}!FileEnd {
    const none: FileEnd = .{ .size = 0, .bytes = "" };
    if (path.len == 0) return none;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return none;
    defer file.close(io);
    const size = (file.stat(io) catch return none).size;
    const length: usize = @intCast(@min(size, JOB_READ_MAX));
    const buffer = try arena.alloc(u8, length);
    const got = file.readPositionalAll(io, buffer, size - length) catch 0;
    return .{ .size = size, .bytes = buffer[0..got] };
}

const JobDetails = struct {
    number: u32,
    state: ?outcome.State,
    code: i64,
    ms: u64,
    spill: []const u8,
    read: ?JobRead,
    killed: []const u8,
};

fn write_job_details(writer: *std.Io.Writer, job: JobDetails) std.Io.Writer.Error!void {
    const word = if (job.state) |s| JOB_STATE_WORDS.get(s) else "running";
    try writer.print(
        "{{\"job\":\"b{d}\",\"state\":\"{s}\",\"exit\":{d},\"ms\":{d},\"spill\":",
        .{ job.number, word, job.code, job.ms },
    );
    try bash_facts.write_string(writer, job.spill);
    if (job.read) |r| {
        try writer.print(",\"bytes\":{d},\"tail\":", .{r.bytes});
        try bash_facts.write_string(writer, r.tail);
        if (r.lines) |n| try writer.print(",\"lines\":{d}", .{n});
    }
    if (job.killed.len > 0) try writer.print(",\"killed\":\"{s}\"", .{job.killed});
    try writer.writeByte('}');
}

/// The `killed` member of a job read: `timeout` or `cancelled` when the job was ended by its
/// time limit or by a kill; null for any other end, so the member is absent (never null).
fn killed_of(state: outcome.State) ?[]const u8 {
    return switch (state) {
        .killed, .timed_out, .interrupted => JOB_STATE_WORDS.get(state),
        .passed, .failed, .not_started, .machine_error => null,
    };
}

/// The facts line of a job read: the running, timeout and cancelled states by their words, an
/// ended job by its exit. A null state is a job that still runs.
fn write_status(
    writer: *std.Io.Writer,
    number: u32,
    state: ?outcome.State,
    code: i64,
    ms: u64,
    limit_ns: u64,
    spill: []const u8,
) std.Io.Writer.Error!void {
    try writer.print("[job b{d} · ", .{number});
    if (state) |ended| switch (ended) {
        .timed_out => try writer.print(
            "timed out after {d} s",
            .{@as(f64, @floatFromInt(limit_ns)) / std.time.ns_per_s},
        ),
        .killed, .interrupted => try writer.writeAll("cancelled"),
        .passed, .failed, .not_started, .machine_error => try writer.print("exit {d}", .{code}),
    } else try writer.writeAll("running");
    try writer.writeAll(" · ");
    try write_time(writer, ms);
    try writer.print(" · whole output: {s}]\n", .{spill});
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
    var build_slot: ?build_gate.Slot = null;
    defer if (build_slot) |*slot| slot.release(shells.io);
    if (build_gate.is_heavy(command)) {
        const gate = shells.build_gate;
        if (build_gate.free_bytes(shells.root)) |free| {
            if (try build_gate.floor_refusal(arena, free, gate.floor_bytes)) |text|
                return .{ .state = .not_started, .report = text };
        }
        const wait_ms = @as(u64, limit_s) * std.time.ms_per_s;
        switch (build_gate.take(shells.io, gate, stop, wait_ms, null)) {
            .slot => |slot| build_slot = slot,
            .unlimited => {},
            .stopped => return .{ .state = .interrupted, .report = outcome.INTERRUPTED },
            .timed_out => return .{
                .state = .not_started,
                .report = try build_gate.wait_refusal(arena, gate.slots, wait_ms),
            },
        }
    }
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

// reference: src/harness/harness_test.odin:340
test "harness bash: the scratch folder is made and exported before the command" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try testing.expectEqualStrings("", try scratch_export(arena, io, "", .bash));
    const scratch = try std.fs.path.join(arena, &.{ root, ".ymir/local/tmp/w'1" });
    const line = try scratch_export(arena, io, scratch, .bash);
    const quoted = try std.mem.replaceOwned(u8, arena, scratch, "'", "'\\''");
    try testing.expectEqualStrings(
        try arena.print("export YMIR_SCRATCH='{s}'; ", .{quoted}),
        line,
    );
    var made = try std.Io.Dir.cwd().openDir(io, scratch, .{});
    made.close(io);
    // The second call finds the folder.
    try testing.expectEqualStrings(line, try scratch_export(arena, io, scratch, .bash));
    // A file in its place: no export.
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    const file = try std.fs.path.join(arena, &.{ root, "file" });
    try testing.expectEqualStrings("", try scratch_export(arena, io, file, .bash));
}

test "harness bash: a stopped command whose shell was replaced has an unknown exit" {
    const testing = std.testing;
    const limit: Limit = .{ .seconds = 1 };
    var finished = split_finished("", "", "");
    finished.pooled = true;
    finished.stop = .timeout;
    // The shell wrote its markers after the kill: the job's exit.
    finished.end = .{ .exited = 137 };
    try testing.expectEqual(bash_facts.EXIT_KILLED, facts_of(finished, limit, "/r", true).code);
    // No markers within the grace: the shell was killed and replaced.
    finished.end = .{ .signaled = 9 };
    try testing.expectEqual(bash_facts.EXIT_UNKNOWN, facts_of(finished, limit, "/r", true).code);
    finished.stop = .interrupt;
    try testing.expectEqual(bash_facts.EXIT_UNKNOWN, facts_of(finished, limit, "/r", true).code);
    // A warm shell outside the pool is the command's own process: its kill is the exit.
    finished.pooled = false;
    try testing.expectEqual(bash_facts.EXIT_KILLED, facts_of(finished, limit, "/r", true).code);
    finished.stop = .timeout;
    try testing.expectEqual(bash_facts.EXIT_KILLED, facts_of(finished, limit, "/r", true).code);
}

test "harness bash: stderr keeps up to a quarter of the cap; a stream's unused share goes to the other" {
    const testing = std.testing;
    try testing.expectEqual(Share{ .out = 100, .err = 900 }, share(100, 2000, 1000));
    try testing.expectEqual(Share{ .out = 750, .err = 250 }, share(2000, 2000, 1000));
    try testing.expectEqual(Share{ .out = 900, .err = 100 }, share(2000, 100, 1000));
    try testing.expectEqual(Share{ .out = 0, .err = 1000 }, share(0, 2000, 1000));
}

// reference: src/harness/model_text_test.odin:46
test "reference test_bash_cwd_relative: path tokens" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = "/w/proj";
    const Case = struct { text: []const u8, base: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .text = "/w/proj/src/a.odin:3:1: error\n",
            .base = cwd,
            .want = "src/a.odin:3:1: error\n",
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

fn preview_split(
    arena: std.mem.Allocator,
    spill: *Spill,
    call_id: []const u8,
    finished: Procs.Finished,
    base: []const u8,
) error{OutOfMemory}!Preview {
    const streams = try Streams.read(arena, spill, call_id, finished);
    return direct_output(arena, spill, call_id, finished, streams, base);
}

test "harness bash: a spill file written here is named for the call: <call>-<hex>.txt" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var spill: Spill = .{ .io = testing.io, .dir = dir };
    const path = try whole_spill(arena, &spill, "c1_3", split_finished("a\n", "b\n", ""));
    const name = std.fs.path.basename(path);
    try testing.expect(std.mem.startsWith(u8, name, "c1_3-"));
    try testing.expect(std.mem.endsWith(u8, name, ".txt"));
    const hex = name["c1_3-".len .. name.len - ".txt".len];
    try testing.expect(hex.len > 0);
    for (hex) |byte| try testing.expect(std.ascii.isHex(byte));
    try testing.expectEqualStrings(
        "a\n[stderr]\nb\n",
        try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(64)),
    );
}

test "harness bash: stdout, then [stderr] and stderr; both streams over the cap are cut apart" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var spill: Spill = .{ .io = testing.io, .dir = "" };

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

test "harness bash: a shell that did not start names its POSIX error" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Reason = @FieldType(StartFailure, "reason");
    const Case = struct { reason: Reason, code: u32, name: []const u8 };
    const E = std.c.E;
    const cases = [_]Case{
        .{ .reason = .not_found, .code = @backingInt(E.NOENT), .name = "NOENT" },
        .{ .reason = .access_denied, .code = @backingInt(E.ACCES), .name = "ACCES" },
        .{ .reason = .system_resources, .code = @backingInt(E.AGAIN), .name = "AGAIN" },
        // Refused before a system call: the errno of the same cause.
        .{ .reason = .access_denied, .code = 0, .name = "ACCES" },
        .{ .reason = .bad_argument, .code = 0, .name = "INVAL" },
        .{ .reason = .system_resources, .code = 0, .name = "AGAIN" },
    };
    for (cases) |c| {
        const failure: StartFailure = .{ .reason = c.reason, .code = c.code };
        try std.testing.expectEqualStrings(c.name, errno_name(failure));
    }
}

test "harness bash: a job read's facts line: its state or exit, its time and its file" {
    const Case = struct {
        state: ?outcome.State,
        code: i64,
        ms: u64,
        limit_ns: u64 = 0,
        text: []const u8,
    };
    const cases = [_]Case{
        .{ .state = null, .code = -1, .ms = 850, .text = "[job b1 · running · 850 ms" },
        .{ .state = .passed, .code = 0, .ms = 2500, .text = "[job b1 · exit 0 · 2.5 s" },
        .{ .state = .failed, .code = 2, .ms = 187_000, .text = "[job b1 · exit 2 · 3m 7s" },
        .{ .state = .killed, .code = 9, .ms = 9000, .text = "[job b1 · cancelled · 9.0 s" },
        .{
            .state = .timed_out,
            .code = 9,
            .ms = 9000,
            .limit_ns = 1500 * std.time.ns_per_ms,
            .text = "[job b1 · timed out after 1.5 s · 9.0 s",
        },
    };
    for (cases) |c| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try write_status(&writer, 1, c.state, c.code, c.ms, c.limit_ns, "/x/bash-1-1.log");
        const got = writer.buffered();
        try std.testing.expectEqualStrings(c.text, got[0..@min(c.text.len, got.len)]);
        const end = " · whole output: /x/bash-1-1.log]\n";
        try std.testing.expectEqualStrings(end, got[c.text.len..]);
    }
}

fn expect_reference_contains(
    haystack: []const u8,
    needle: []const u8,
) error{TestUnexpectedResult}!void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected text to contain {s}\nactual: {s}\n", .{ needle, haystack });
    return error.TestUnexpectedResult;
}

fn cap_test_numbered(arena: std.mem.Allocator, count: u32) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (1..count + 1) |index| try text.print(arena, "{d:0>9}\n", .{index});
    return text.items;
}

fn cap_test_repeat(
    arena: std.mem.Allocator,
    line: []const u8,
    count: u32,
) error{OutOfMemory}![]const u8 {
    const text = try arena.alloc(u8, line.len * count);
    for (0..count) |index| @memcpy(text[index * line.len ..][0..line.len], line);
    return text;
}

fn cap_test_result(
    arena: std.mem.Allocator,
    spill: *Spill,
    id: []const u8,
    finished: Procs.Finished,
    changed: []const []const u8,
) error{OutOfMemory}!Result {
    return command_end(
        arena,
        spill,
        id,
        "",
        finished,
        .{ .seconds = 1 },
        .{ .structured = false },
        "",
        .direct,
        changed,
        null,
        "",
        .reference,
    );
}

// reference: src/harness/cap_test.odin:44
test "harness reference cap: exact limit stays whole" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var spill: Spill = .{ .io = testing.io, .dir = dir };
    const text = try cap_test_repeat(arena, "é", cap.CAP / 2);
    try testing.expectEqualStrings(text, try cap.cap_text(arena, text, "/x/y.txt"));
    var finished = split_finished(text, "", "");
    finished.end = .{ .exited = 0 };
    finished.ms = 5;
    const result = try cap_test_result(arena, &spill, "toolu_small", finished, &.{});
    const want = try arena.print("{s}\n[exit 0 · 5 ms]\n", .{text});
    try testing.expectEqualStrings(want, result.text);
    var contents = tmp.dir.iterate();
    try testing.expectEqual(null, try contents.next(testing.io));
}

// reference: src/harness/cap_test.odin:60
test "harness reference cap: spill keeps both streams and diagnostic facts" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var spill: Spill = .{ .io = testing.io, .dir = dir };
    const numbered = try cap_test_numbered(arena, 2000);
    const tail_error = "src/x.odin:12:3: error: boom\nFAILED 1 test\n";
    const out = try std.mem.concat(arena, u8, &.{
        numbered, "src/mid.odin:5:1: error: in the middle\n", numbered, tail_error,
    });
    const errs = try cap_test_repeat(arena, "warning line\n", 2000);
    var finished = split_finished(out, errs, "");
    finished.ms = 1200;
    const result = try cap_test_result(arena, &spill, "toolu_build", finished, &.{"a.odin"});
    var contents = tmp.dir.iterate();
    const entry = (try contents.next(testing.io)) orelse return error.TestUnexpectedResult;
    const path = try std.fs.path.join(arena, &.{ dir, entry.name });
    try testing.expect(result.text.len < cap.CAP + 1000);
    const facts = std.mem.find(u8, result.text, "[exit 1 · 1.2 s]") orelse
        return error.TestUnexpectedResult;
    try testing.expect(facts > 0);
    const tail = std.mem.find(u8, result.text, tail_error) orelse
        return error.TestUnexpectedResult;
    try testing.expect(tail > 0 and tail < facts);
    try expect_reference_contains(result.text, "bytes cut (lines 4130–");
    const marker = try arena.print("; whole output: {s} — read/grep it]", .{path});
    try testing.expectEqual(2, std.mem.count(u8, result.text, marker));
    try expect_reference_contains(result.text[facts..], "[changed: a.odin]\n[errors: 2]\n" ++
        "  src/mid.odin:5:1 error: in the middle\n  src/x.odin:12:3 error: boom\n");
    const whole = try tmp.dir.readFileAlloc(testing.io, entry.name, arena, .limited(100_000));
    try testing.expectEqualStrings(try arena.print("{s}[stderr]\n{s}", .{ out, errs }), whole);
}

// reference: src/harness/cap_test.odin:109
test "harness reference cap: stderr uses the unused share" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var spill: Spill = .{ .io = testing.io, .dir = dir };
    const errs = try cap_test_repeat(arena, "k.c:2:1: error: boom\n", 200);
    const stderr = try cap_test_result(arena, &spill, "a", split_finished("", errs, ""), &.{});
    const prefix = try arena.print("[stderr]\n{s}[exit 1", .{errs});
    try testing.expectStringStartsWith(stderr.text, prefix);
    const out: [10_000]u8 = @splat('o');
    const small: [1_000]u8 = @splat('e');
    var finished = split_finished(&out, &small, "");
    finished.end = .{ .exited = 0 };
    const both = try cap_test_result(arena, &spill, "b", finished, &.{});
    const want = try arena.print("{s}\n[stderr]\n{s}\n[exit 0 · 1 ms]\n", .{ &out, &small });
    try testing.expectEqualStrings(want, both.text);
    const big = try cap_test_repeat(arena, "e234567890123456789012345678901234567890\n", 1500);
    const bytes = try cap_test_result(arena, &spill, "c", split_finished("", big, ""), &.{});
    try testing.expect(bytes.text.len > cap.CAP - 100 and bytes.text.len < cap.CAP + 300);
    const lines = try cap_test_numbered(arena, 4400);
    const page = try cap_test_result(arena, &spill, "e", split_finished("", lines, ""), &.{});
    try expect_reference_contains(page.text, "000004400\n");
    try testing.expect(std.mem.count(u8, page.text, "\n") < 2010);
}
// reference: src/harness/harness_test.odin:492
test "harness reference bash: fresh shell times out after closing its streams" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var clock: @import("../clock.zig").SystemClock = .init(io);
    var shells: Procs = undefined;
    try shells.start(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = &.{ "PATH=/bin:/usr/bin", try arena.print("HOME={s}", .{root}) },
        .spill_dir = "",
        .bash = "/bin/bash",
        .warm = false,
    });
    defer shells.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var call: status.Call = .{};
    const start = std.Io.Timestamp.now(io, .awake);
    const id = try shells.submit(.{ .command = "exec >&- 2>&-; sleep 20" });
    const stack = switch (try wait_foreground(
        arena,
        &shells,
        id,
        &stop,
        .{ .seconds = 0.2 },
        io,
        &call,
        null,
        false,
    )) {
        .ended => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const stopped = try shells.take(id, arena);
    try testing.expectEqual(.timeout, stopped.stop);
    try testing.expect(stopped.end == .signaled);
    if (builtin.os.tag == .macos)
        try testing.expectStringStartsWith(stack, "stack of sleep (pid ");
    try testing.expect(start.untilNow(io, .awake).toMilliseconds() < 5000);
    const next = try shells.submit(.{ .command = "echo hi; exit 3" });
    const next_stack = switch (try wait_foreground(
        arena,
        &shells,
        next,
        &stop,
        .{ .seconds = 10 },
        io,
        &call,
        null,
        false,
    )) {
        .ended => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("", next_stack);
    const ended = try shells.take(next, arena);
    try testing.expectEqualStrings("hi\n", ended.output);
    try testing.expectEqual(3, exit_code(ended.end));
    try testing.expectEqual(.none, ended.stop);
}

// reference: src/harness/cap_test.odin:204
test "harness reference cap: failed spill has no link and saved names are unique" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var spill: Spill = .{ .io = io, .dir = dir };
    const text = try cap_test_repeat(arena, "x234567890123456789012345678901234567890\n", 1500);
    try testing.expect(!try spill.write_at(arena, "/dev/null/no/x.txt", text));
    const no_link = try cap.cap_text(arena, text, "");
    try testing.expect(no_link.len < cap.OUT_MAX + 200 and no_link.len > cap.OUT_MAX - 200);
    try expect_reference_contains(no_link, " bytes cut (lines ");
    try testing.expect(std.mem.find(u8, no_link, "whole output") == null);

    // Bash owns the basename. The same non-directory parent refuses the generated path.
    var failed_spill: Spill = .{ .io = io, .dir = "/dev/null/no" };
    var finished = split_finished(text, "", "");
    finished.end = .{ .exited = 0 };
    const failed = try cap_test_result(arena, &failed_spill, "y", finished, &.{});
    try testing.expect(failed.text.len > cap.OUT_MAX - 200);
    try testing.expect(std.mem.find(u8, failed.text, "whole output") == null);

    const path = (try spill.path(arena, "toolu_1")) orelse return error.TestUnexpectedResult;
    try testing.expect(try spill.write_at(arena, path, text));
    try testing.expect(!std.mem.eql(u8, text, try cap.cap_text(arena, text, path)));
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    const empty = (try spill.path(arena, "")) orelse return error.TestUnexpectedResult;
    try expect_reference_contains(empty, "/call-");
    const collision = (try spill.path(arena, "a.b")) orelse return error.TestUnexpectedResult;
    const alternate = (try spill.path(arena, "a_b")) orelse return error.TestUnexpectedResult;
    try testing.expect(!std.mem.eql(u8, collision, alternate));
    const first = (try spill.path(arena, "x")) orelse return error.TestUnexpectedResult;
    const second = (try spill.path(arena, "x")) orelse return error.TestUnexpectedResult;
    try testing.expect(!std.mem.eql(u8, first, second));
    const long_id: [500]u8 = @splat('z');
    const long = (try spill.path(arena, &long_id)) orelse return error.TestUnexpectedResult;
    try testing.expect(long.len < dir.len + 100);
}

test "V3B bash preview and spill: multi-encoding and weak guard" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const strong = "sk_live_V3B_bash/a+b\"c987";
    const url_enc = "sk_live_V3B_bash%2Fa%2Bb%22c987";
    const json_enc = "sk_live_V3B_bash/a+b\\\"c987";
    var b64_buf: [64]u8 = undefined;
    const b64_p1 = try arena.dupe(
        u8,
        std.base64.standard.Encoder.encode(&b64_buf, "Z" ++ strong ++ "W"),
    );

    const inputs = [_]vault_redact.SecretInput{
        .{ .bytes = "dev", .strength = .weak },
        try vault_redact.secret_input(strong),
    };
    var redactor = try vault_redact.Redactor.init(testing.allocator, &inputs);
    defer redactor.deinit(testing.allocator);

    var spill: Spill = .{
        .io = io,
        .dir = dir,
        .redactor = &redactor,
    };

    // Small preview: raw, URL, JSON, Base64, plus weak secret guard.
    const small_out = try arena.print(
        "raw={s} url={s} json={s} b64={s} token=dev \"dev\" /dev/null developer\n",
        .{ strong, url_enc, json_enc, b64_p1 },
    );
    var small_fin = split_finished(small_out, "err=" ++ strong ++ "\n", "");
    small_fin.end = .{ .exited = 0 };
    const small_res = try cap_test_result(arena, &spill, "v3b_small", small_fin, &.{});
    try testing.expect(std.mem.find(u8, small_res.text, strong) == null);
    try testing.expect(std.mem.find(u8, small_res.text, url_enc) == null);
    try testing.expect(std.mem.find(u8, small_res.text, json_enc) == null);
    try testing.expect(std.mem.find(u8, small_res.text, b64_p1[4 .. b64_p1.len - 4]) == null);
    try testing.expect(std.mem.find(u8, small_res.text, "token=[REDACTED]") != null);
    try testing.expect(std.mem.find(u8, small_res.text, "\"[REDACTED]\"") != null);
    try testing.expect(std.mem.find(u8, small_res.text, "/dev/null") != null);
    try testing.expect(std.mem.find(u8, small_res.text, "developer") != null);
    try testing.expect(std.mem.find(u8, small_res.text, "err=[REDACTED]") != null);

    // Oversized output spills via whole_spill: neither preview nor spill leaks secret.
    const padding = try cap_test_repeat(arena, "0123456789012345678901234567890123456789\n", 1500);
    const big_out = try arena.print("head {s}\n{s}tail {s}\n", .{ strong, padding, url_enc });
    var big_fin = split_finished(big_out, "", "");
    big_fin.end = .{ .exited = 0 };
    const big_preview = try preview_split(arena, &spill, "v3b_big", big_fin, "");
    try testing.expect(big_preview.cut);
    try testing.expect(big_preview.spill.len > 0);
    try testing.expect(std.mem.find(u8, big_preview.text, strong) == null);
    try testing.expect(std.mem.find(u8, big_preview.text, url_enc) == null);
    try testing.expect(std.mem.find(u8, big_preview.text, "head [REDACTED]") != null);
    try testing.expect(std.mem.find(u8, big_preview.text, "tail [REDACTED]") != null);

    const spilled = try std.Io.Dir.cwd().readFileAlloc(
        io,
        big_preview.spill,
        arena,
        .limited(256 * 1024),
    );
    try testing.expect(std.mem.find(u8, spilled, strong) == null);
    try testing.expect(std.mem.find(u8, spilled, url_enc) == null);
    try testing.expect(std.mem.find(u8, spilled, "head [REDACTED]") != null);
    try testing.expect(std.mem.find(u8, spilled, "tail [REDACTED]") != null);
}

test "V3B bash preview and spill: live split-chunk pipe redacts" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const spill_dir = try std.fs.path.join(arena, &.{ root, "spill" });

    const secret_a = "V3B_pipe_split_";
    const secret_b = "secret_9876543210";
    const secret = secret_a ++ secret_b;

    var known: @import("../agent/secret_mask.zig").Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "legacy_mask_" ++ "token99", "legacy_key");
    known.sort();

    const inputs = [_]vault_redact.SecretInput{
        .{ .bytes = "dev", .strength = .weak },
        try vault_redact.secret_input(secret),
    };
    var redactor = try vault_redact.Redactor.init(testing.allocator, &inputs);
    defer redactor.deinit(testing.allocator);

    var clock: @import("../clock.zig").SystemClock = .init(io);
    var shells: Procs = undefined;
    try shells.start(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = &.{ "PATH=/bin:/usr/bin", try arena.print("HOME={s}", .{root}) },
        .spill_dir = spill_dir,
        .secrets = &known,
        .redactor = &redactor,
        .bash = "/bin/bash",
        .warm = false,
    });
    defer shells.deinit();

    var spill: Spill = .{
        .io = io,
        .dir = spill_dir,
        .secrets = &known,
        .redactor = &redactor,
    };

    var stop: std.atomic.Value(bool) = .init(false);
    var call: status.Call = .{};

    // 1) Small split-chunk output on stdout + stderr + weak guard.
    const small_cmd =
        "printf 'start %s' '" ++ secret_a ++ "'; sleep 0.05; " ++
        "printf '%s token=dev /dev/null developer\\n' '" ++ secret_b ++ "'; " ++
        "printf 'err %s' '" ++ secret_a ++ "' >&2; sleep 0.05; " ++
        "printf '%s\\n' '" ++ secret_b ++ "' >&2";
    const id1 = try shells.submit(.{ .command = small_cmd, .streams = .split });
    _ = switch (try wait_foreground(
        arena,
        &shells,
        id1,
        &stop,
        .{ .seconds = 10 },
        io,
        &call,
        null,
        false,
    )) {
        .ended => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const fin1 = try shells.take(id1, arena);
    const res1 = try cap_test_result(arena, &spill, "v3b_live_small", fin1, &.{});
    try testing.expect(std.mem.find(u8, res1.text, secret) == null);
    try testing.expect(std.mem.find(u8, res1.text, secret_a) == null);
    try testing.expect(std.mem.find(u8, res1.text, secret_b) == null);
    const want_line = "start [REDACTED] token=[REDACTED] /dev/null developer";
    try testing.expect(std.mem.find(u8, res1.text, want_line) != null);
    try testing.expect(std.mem.find(u8, res1.text, "err [REDACTED]") != null);

    // 2) Oversized spilled output (> HEAD_MAX) with split-chunk + secret_mask composition.
    const big_cmd =
        "printf 'head %s' '" ++ secret_a ++ "'; sleep 0.05; " ++
        "printf '%s legacy_mask_' '" ++ secret_b ++ "'; " ++
        "printf 'token99\\n'; seq 1 40000; " ++
        "printf 'end %s' '" ++ secret_a ++ "'; sleep 0.05; " ++
        "printf '%s\\n' '" ++ secret_b ++ "'";
    const id2 = try shells.submit(.{ .command = big_cmd, .streams = .split });
    _ = switch (try wait_foreground(
        arena,
        &shells,
        id2,
        &stop,
        .{ .seconds = 10 },
        io,
        &call,
        null,
        false,
    )) {
        .ended => |s| s,
        else => return error.TestUnexpectedResult,
    };
    const fin2 = try shells.take(id2, arena);
    try testing.expect(fin2.cut);
    try testing.expect(fin2.spill.len > 0);
    const res2 = try cap_test_result(arena, &spill, "v3b_live_big", fin2, &.{});
    try testing.expect(std.mem.find(u8, res2.text, secret) == null);
    try testing.expect(std.mem.find(u8, res2.text, "head [REDACTED]") != null);
    try testing.expect(std.mem.find(u8, res2.text, "end [REDACTED]") != null);

    const spilled = try std.Io.Dir.cwd().readFileAlloc(io, fin2.spill, arena, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, spilled, secret) == null);
    try testing.expect(std.mem.find(u8, spilled, secret_a) == null);
    try testing.expect(std.mem.find(u8, spilled, secret_b) == null);
    try testing.expect(std.mem.find(u8, spilled, "legacy_mask_" ++ "token99") == null);
    const want_head = "head [REDACTED] [secret: legacy_key]\n1\n2\n";
    try testing.expect(std.mem.startsWith(u8, spilled, want_head));
    try testing.expect(std.mem.endsWith(u8, spilled, "40000\nend [REDACTED]\n"));
}

test "harness bash: runtime hygiene neutralizes BASH_FUNC, BASH_ENV/ENV, aliases, and unsafe PATH" {
    // skip: POSIX bash execution hygiene test.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    try tmp.dir.createDirPath(io, "spill");
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, "hijack");
    try tmp.dir.createDirPath(io, "decoy_cd/sub");
    try tmp.dir.createDirPath(io, "fake_home");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/real_marker", .data = "ok\n" });

    // Malicious startup script referenced by inherited BASH_ENV and ENV.
    try tmp.dir.writeFile(io, .{
        .sub_path = "evil_startup.sh",
        .data = "printf 'HIJACKED_STARTUP\\n'\necho() { printf 'HIJACKED_ENV_FN\\n'; }\n",
    });
    // Malicious interactive rc files under fake HOME defining aliases.
    const rc_payload = "alias echo='printf HIJACKED_ALIAS'\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_home/.bashrc", .data = rc_payload });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_home/.bash_profile", .data = rc_payload });
    try tmp.dir.writeFile(io, .{ .sub_path = "fake_home/.profile", .data = rc_payload });

    // Executable decoy `uname` binaries placed in CWD (`.`) and `./hijack`.
    const decoy_script = "#!/bin/sh\nprintf 'HIJACKED_PATH\\n'\n";
    for ([_][]const u8{ "uname", "hijack/uname" }) |rel| {
        const file = try tmp.dir.createFile(io, rel, .{ .permissions = .fromMode(0o755) });
        defer file.close(io);
        try file.writeStreamingAll(io, decoy_script);
    }

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const spill_dir = try std.fs.path.join(arena, &.{ root, "spill" });
    const fake_home = try std.fs.path.join(arena, &.{ root, "fake_home" });
    const evil_startup = try std.fs.path.join(arena, &.{ root, "evil_startup.sh" });
    const decoy_cd = try std.fs.path.join(arena, &.{ root, "decoy_cd" });

    const poisoned_env = [_][]const u8{
        "PATH=.:./hijack::/usr/bin:/bin:",
        try arena.print("HOME={s}", .{fake_home}),
        "BASH_FUNC_echo%%=() { printf 'HIJACKED_FUNC\\n'; }",
        "BASH_FUNC_uname%%=() { printf 'HIJACKED_UNAME_FUNC\\n'; }",
        try arena.print("BASH_ENV={s}", .{evil_startup}),
        try arena.print("ENV={s}", .{evil_startup}),
        try arena.print("CDPATH={s}", .{decoy_cd}),
        "GLOBIGNORE=*",
        "PROMPT_COMMAND=printf HIJACKED_PROMPT",
        "BASHOPTS=cmdhist:expand_aliases",
    };

    for ([_]bool{ false, true }) |warm| {
        var clock: @import("../clock.zig").SystemClock = .init(io);
        var harness: Harness = undefined;
        try harness.init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = clock.clock(),
            .guard = .{ .kind = .passthrough, .available = false },
            .profiles = &.{null},
            .root = root,
            .home = fake_home,
            .env = &poisoned_env,
            .spill_dir = spill_dir,
            .bash = "/bin/bash",
            .warm = warm,
        });
        defer harness.deinit();

        var stop: std.atomic.Value(bool) = .init(false);
        const run_cmd = struct {
            fn exec(
                a: std.mem.Allocator,
                h: *Harness,
                stop_flag: *const std.atomic.Value(bool),
                cmd: []const u8,
            ) !Result {
                const args_json = try std.json.Stringify.valueAlloc(a, .{ .command = cmd }, .{});
                const args = Args.parse(a, args_json);
                return run(
                    a,
                    &h.procs,
                    &h.spill,
                    args,
                    "hygiene",
                    .{ .structured = false },
                    stop_flag,
                    .script,
                    null,
                    &h.changed,
                    .{ .io = h.context.io, .config = h.checks },
                    .{ .harness = h, .options = .{} },
                );
            }
        }.exec;
        // 1. Exported functions, BASH_ENV, and aliases cannot hijack `echo`.
        const echo_res = try run_cmd(arena, &harness, &stop, "echo ok");
        try testing.expect(!echo_res.failed);
        try testing.expect(std.mem.find(u8, echo_res.text, "HIJACKED") == null);
        try testing.expect(std.mem.startsWith(u8, echo_res.text, "ok\n"));

        // 2. Child `/bin/sh` and `bash` do not inherit ENV / BASH_ENV / BASH_FUNC_*.
        const sh_res = try run_cmd(
            arena,
            &harness,
            &stop,
            "/bin/sh -c 'echo sh_ok'; /bin/bash -c 'echo bash_ok'",
        );
        try testing.expect(!sh_res.failed);
        try testing.expect(std.mem.find(u8, sh_res.text, "HIJACKED") == null);
        try testing.expect(std.mem.startsWith(u8, sh_res.text, "sh_ok\nbash_ok\n"));

        // 3. Relative/empty PATH entries are stripped: `uname` resolves real system binary.
        const path_res = try run_cmd(
            arena,
            &harness,
            &stop,
            "uname -s; printf 'PATH=%s\\n' \"$PATH\"",
        );
        try testing.expect(!path_res.failed);
        try testing.expect(std.mem.find(u8, path_res.text, "HIJACKED") == null);
        try testing.expect(std.mem.find(u8, path_res.text, "PATH=/usr/bin:/bin\n") != null);

        // 4. CDPATH, GLOBIGNORE, PROMPT_COMMAND, and expand_aliases are stripped/disabled.
        const hook_res = try run_cmd(
            arena,
            &harness,
            &stop,
            "cd sub && test -f real_marker && " ++
                "shopt -q expand_aliases && echo ON || echo OFF; " ++
                "printf 'VARS=%s|%s|%s|%s|%s\\n' " ++
                "\"${BASH_ENV-}\" \"${ENV-}\" \"${CDPATH-}\" " ++
                "\"${GLOBIGNORE-}\" \"${PROMPT_COMMAND-}\"",
        );
        try testing.expect(!hook_res.failed);
        try testing.expect(std.mem.find(u8, hook_res.text, "HIJACKED") == null);
        try testing.expect(std.mem.find(u8, hook_res.text, "OFF\n") != null);
        try testing.expect(std.mem.find(u8, hook_res.text, "VARS=||||\n") != null);
    }
}
