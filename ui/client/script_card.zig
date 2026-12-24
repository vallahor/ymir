//! What the card of a script (a codemode call) says in both clients: its phase, one line of what
//! the script did, the reason of a failure and the output to show.

const std = @import("std");
const assert = std.debug.assert;
const clip_utf8 = @import("markdown.zig").clip_utf8;
const timeline_file = @import("timeline.zig");
const tool_words = @import("tool_words.zig");

const RowView = timeline_file.RowView;
const Timeline = timeline_file.Timeline;

/// The bytes of one composed line of the card; a longer line is cut.
pub const LINE_BYTES_MAX = 512;

/// The classes of calls that one line names; the calls past them are `more calls`.
const CLASSES_SHOWN_MAX = 3;

const SEPARATOR = " · ";

/// The output text of the server for a script that wrote nothing.
const NO_OUTPUT = "(no output)";

/// The start of the output when the server changed the script before it ran.
const REPAIRED_HEAD = "(repaired the ";

/// The lines of the code and of the output, and the calls, that an open card shows at first.
pub const CODE_LINES_SHOWN: u32 = 40;
pub const OUTPUT_LINES_SHOWN: u32 = 16;
pub const CALLS_SHOWN: u32 = 8;
/// The lines of the failed statement under a closed card.
pub const PREVIEW_LINES_MAX: u32 = 3;
/// The lines above the failed statement in a cut code section.
const LINES_BEFORE_FAILED: u32 = 2;

pub const TIME_BYTES_MAX = 32;

/// How far a script is, and how it ended.
pub const Phase = enum {
    running,
    passed,
    failed,
    timed_out,
    run_limit,
    /// By the user or by a steer: not a failure.
    stopped,

    pub fn of(row: RowView) Phase {
        if (row.state == .running or row.state == .pending) return .running;
        if (row.state != .failed) return .passed;
        if (row.detail != .tool) return .failed;
        const reason = row.detail.tool.stop_reason orelse return .failed;
        return switch (reason) {
            .cancelled, .steered => .stopped,
            .timed_out => .timed_out,
            .run_limit => .run_limit,
        };
    }

    pub fn word(phase: Phase) []const u8 {
        return switch (phase) {
            .running => "running",
            .passed => "passed",
            .failed => "failed",
            .timed_out => "timed out",
            .run_limit => "limit reached",
            .stopped => "stopped",
        };
    }

    pub fn is_failure(phase: Phase) bool {
        return switch (phase) {
            .failed, .timed_out, .run_limit => true,
            .running, .passed, .stopped => false,
        };
    }
};

/// What a call did, in the order in which the line names it: a change comes first.
const CallClass = enum {
    edits,
    commands,
    failed,
    searches,
    reads,
    listings,
    other,

    /// Null: the call did not end, or it was stopped.
    fn of(row: RowView) ?CallClass {
        const tool = row.detail.tool;
        switch (row.state) {
            .completed => {},
            .failed => return if (tool.is_quiet_stop()) null else .failed,
            else => return null,
        }
        return switch (tool.verb) {
            .edit, .write => .edits,
            .bash => .commands,
            .read => .reads,
            .ls, .shell_list => .listings,
            .codemode, .ask_user => .other,
            .other => if (SEARCHES.has(row.title)) .searches else .other,
        };
    }

    fn noun(class: CallClass, count: u32) []const u8 {
        const one = count == 1;
        return switch (class) {
            .edits => if (one) "edit" else "edits",
            .commands => if (one) "command" else "commands",
            .failed => if (one) "failed call" else "failed calls",
            .searches => if (one) "search" else "searches",
            .reads => if (one) "read" else "reads",
            .listings => if (one) "listing" else "listings",
            .other => if (one) "other call" else "other calls",
        };
    }
};

const SEARCHES: std.StaticStringMap(void) = .initComptime(.{
    .{"grep"},        .{"ffgrep"},         .{"find"},       .{"fffind"}, .{"symbols"}, .{"files"},
    .{"tool_search"}, .{"search_context"}, .{"web_search"},
});

/// The calls of one script, added in their order.
pub const Calls = struct {
    counts: std.enums.EnumArray(CallClass, u32) = .initFill(0),
    /// The calls that have a row.
    total: u32 = 0,
    newest: ?u32 = null,
    newest_running: ?u32 = null,

    pub fn add(calls: *Calls, row: RowView) void {
        assert(row.detail == .tool);
        calls.total += 1;
        calls.newest = row.index;
        if (row.state == .running or row.state == .pending) calls.newest_running = row.index;
        if (CallClass.of(row)) |class| calls.counts.getPtr(class).* += 1;
    }

    pub fn failed(calls: *const Calls) u32 {
        return calls.counts.get(.failed);
    }

    /// The calls of the ended `script`: the rows, or the larger count of its result.
    pub fn total_of(calls: *const Calls, script: RowView) u32 {
        assert(script.detail == .tool);
        const tool = script.detail.tool;
        return @max(calls.total, tool.calls, tool.retained);
    }
};

/// One line that is cut at the end of its buffer, on a whole character.
const Line = struct {
    buffer: *[LINE_BYTES_MAX]u8,
    len: usize = 0,

    fn put(line: *Line, text: []const u8) void {
        const part = clip_utf8(text, line.buffer.len - line.len);
        @memcpy(line.buffer[line.len..][0..part.len], part);
        line.len += part.len;
    }

    fn put_count(line: *Line, count: u32, noun: []const u8) void {
        var number: [10]u8 = undefined;
        if (line.len > 0) line.put(SEPARATOR);
        line.put(std.mem.print(&number, "{d}", .{count}) catch unreachable);
        line.put(" ");
        line.put(noun);
    }

    fn written(line: *const Line) []const u8 {
        return line.buffer[0..line.len];
    }
};

/// The middle text of the closed line: the live call while `script` runs, then what it did.
pub fn summary(
    timeline: *const Timeline,
    script: RowView,
    calls: *const Calls,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    assert(script.detail == .tool);
    var line: Line = .{ .buffer = buffer };
    if (Phase.of(script) == .running) {
        if (calls.newest_running orelse calls.newest) |index| {
            put_call(&line, timeline.row(index));
        } else {
            line.put(first_line(script.subject));
        }
        var plain: [LINE_BYTES_MAX]u8 = undefined;
        const status = tool_words.strip_ansi_line(first_line(script.status_text), &plain);
        if (status.len > 0) {
            if (line.len > 0) line.put(SEPARATOR);
            line.put(status);
        }
        return line.written();
    }
    const total = calls.total_of(script);
    if (total == 0) return first_line(script.subject);
    if (calls.total == 0) {
        line.put_count(total, if (total == 1) "call" else "calls");
        line.put(SEPARATOR);
        line.put(first_line(script.subject));
        return line.written();
    }
    if (total == 1) {
        put_call(&line, timeline.row(calls.newest.?));
        return line.written();
    }
    var named: u32 = 0;
    var classes: u32 = 0;
    for (std.enums.values(CallClass)) |class| {
        const count = calls.counts.get(class);
        if (count == 0 or classes == CLASSES_SHOWN_MAX) continue;
        classes += 1;
        named += count;
        line.put_count(count, class.noun(count));
    }
    assert(named <= total);
    const rest = total - named;
    if (rest > 0) {
        const one = rest == 1;
        line.put_count(rest, if (classes == 0) "calls" else if (one) "more call" else "more calls");
    }
    return line.written();
}

/// The verb and the subject of one call: `Reading src/a.zig`, `Failed to edit src/a.zig`.
fn put_call(line: *Line, row: RowView) void {
    const tool = row.detail.tool;
    var label: [tool_words.LABEL_BYTES_MAX]u8 = undefined;
    if (row.state == .failed and !tool.is_quiet_stop()) switch (tool.verb) {
        .read, .edit, .write => {},
        else => return line.put_count(1, CallClass.failed.noun(1)),
    };
    const verb = tool_words.tool_verb_with_server(
        row.title,
        row.subject,
        row.state,
        row.tool_verb,
        &label,
    );
    line.put(verb);
    var subject = first_line(row.subject);
    if (tool.verb == .bash) {
        const shell = tool_words.bash_kind(row.subject);
        if (shell.kind == .read) subject = shell.target;
    }
    if (subject.len == 0) return;
    line.put(" ");
    line.put(subject);
}

/// The first line of `text` that is not empty, with no spaces around it.
pub fn first_line(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const shown = std.mem.trim(u8, line, " \t\r");
        if (shown.len > 0) return shown;
    }
    return "";
}

/// The name of the closed line for a reader of the screen: its phase, `summary_text` and
/// `time`, as one sentence with commas.
pub fn accessible_name(
    phase: Phase,
    summary_text: []const u8,
    time: []const u8,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    var line: Line = .{ .buffer = buffer };
    line.put("Script, ");
    line.put(phase.word());
    var parts = std.mem.splitSequence(u8, summary_text, SEPARATOR);
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        line.put(", ");
        line.put(part);
    }
    if (time.len > 0) line.put(", ");
    for (time, 0..) |byte, index| {
        const unit = std.ascii.isAlphabetic(byte) and index > 0 and
            std.ascii.isDigit(time[index - 1]);
        if (unit) line.put(" ");
        line.put(time[index..][0..1]);
    }
    return line.written();
}

/// Why a script failed, as parts of its error text.
pub const Reason = struct {
    /// The tool whose error it is, when the line does not name it; "": none.
    tool: []const u8 = "",
    /// "": the text has no known reason.
    line: []const u8 = "",
    /// The error text has nothing more than its failure head and this line.
    alone: bool = false,

    pub fn of(text: []const u8) Reason {
        const whole = std.mem.trim(u8, text, " \t\r\n");
        var end = whole.len;
        // The output of the script comes before the failure head, so the last head counts.
        while (end > 0) {
            const start = if (std.mem.findScalarLast(u8, whole[0..end], '\n')) |at| at + 1 else 0;
            if (head_of(whole[start..end])) |head| {
                const after = whole[@min(end + 1, whole.len)..];
                const line = first_line(after);
                const rest = std.mem.trim(u8, after, " \t\r\n");
                return .{
                    .tool = if (std.mem.startsWith(u8, line, head.tool)) "" else head.tool,
                    .line = line,
                    .alone = start == 0 and rest.len == line.len,
                };
            }
            end = start -| 1;
        }
        if (std.mem.findScalar(u8, whole, '\n') == null) return .{ .line = whole, .alone = true };
        end = whole.len;
        while (end > 0) {
            const start = if (std.mem.findScalarLast(u8, whole[0..end], '\n')) |at| at + 1 else 0;
            const line = std.mem.trim(u8, whole[start..end], " \t\r");
            if (std.mem.startsWith(u8, line, "codemode: line ")) return .{ .line = line };
            end = start -| 1;
        }
        return .{};
    }

    pub fn write(reason: Reason, buffer: *[LINE_BYTES_MAX]u8) []const u8 {
        if (reason.tool.len == 0) return clip_utf8(reason.line, buffer.len);
        var line: Line = .{ .buffer = buffer };
        line.put(reason.tool);
        line.put(": ");
        line.put(reason.line);
        return line.written();
    }
};

const Head = struct { tool: []const u8 = "" };

/// The line that the server puts before the reason of a failure (`part` in the server's
/// codemode.zig): `[stopped]`, `[tool error: git]`, `[script error]`,
/// `[syntax error: no code ran]`, `[loop brake: no code ran]`.
fn head_of(raw: []const u8) ?Head {
    const line = std.mem.trimEnd(u8, raw, "\r");
    if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') return null;
    const inner = line[1 .. line.len - 1];
    const tool_error = "tool error: ";
    if (std.mem.startsWith(u8, inner, tool_error)) return .{ .tool = inner[tool_error.len..] };
    const heads = [_][]const u8{ "stopped", "script error", "syntax error", "loop brake" };
    for (heads) |head| {
        if (std.mem.startsWith(u8, inner, head)) return .{};
    }
    return null;
}

/// The output that a card shows; "": the script wrote nothing.
pub fn output_of(script: RowView) []const u8 {
    return if (std.mem.eql(u8, script.body, NO_OUTPUT)) "" else script.body;
}

/// The code that ran: the source that the server repaired, or the code as the model wrote it.
/// The spans of the block, the failed line and the views all belong to it.
pub fn source_of(script: RowView) []const u8 {
    return if (script.source.len > 0) script.source else script.subject;
}

/// Whether the server changed the script before it ran.
pub fn is_repaired(script: RowView) bool {
    return std.mem.startsWith(u8, script.body, REPAIRED_HEAD);
}

/// The line of `source_of` that the error names; 0: none. A script that an older server repaired
/// has no text of the code that ran, so its line is not a line of the shown code.
pub fn error_line_of(script: RowView) u32 {
    if (script.source.len == 0 and is_repaired(script)) return 0;
    return script.detail.tool.error_line;
}

test {
    _ = @import("script_card_test.zig");
}

/// The time of a closed line, whole seconds while the script runs; "": under one second.
pub fn time_text(buffer: *[TIME_BYTES_MAX]u8, ms: i64, phase: Phase) []const u8 {
    if (ms < 1000) return "";
    const tenths: u64 = @intCast(@divTrunc(ms, 100));
    const seconds = tenths / 10;
    // The longest text has 19 digits and two units.
    return if (seconds < 10 and phase != .running)
        std.mem.print(buffer, "{d}.{d}s", .{ seconds, tenths % 10 }) catch unreachable
    else if (seconds < 60)
        std.mem.print(buffer, "{d}s", .{seconds}) catch unreachable
    else if (seconds < 3600)
        std.mem.print(buffer, "{d}m {d}s", .{ seconds / 60, seconds % 60 }) catch unreachable
    else
        std.mem.print(
            buffer,
            "{d}h {d}m",
            .{ seconds / 3600, (seconds / 60) % 60 },
        ) catch unreachable;
}

/// The first line of a code section that shows `shown` of `total` lines: the lines of the failed
/// statement, which starts at `failed_line`, are in it.
pub fn first_code_line(total: u32, shown: u32, failed_line: ?u32) u32 {
    assert(shown <= total);
    const line = failed_line orelse return 0;
    if (line < shown) return 0;
    return @min(line -| LINES_BEFORE_FAILED, total - shown);
}

pub fn code_title(
    shown: u32,
    total: u32,
    repaired: bool,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    assert(shown <= total);
    const end: []const u8 = if (repaired) " · repaired before the run" else "";
    if (shown == total) return std.mem.print(buffer, "Code{s}", .{end}) catch unreachable;
    return std.mem.print(
        buffer,
        "Code · {d} of {d} lines{s}",
        .{ shown, total, end },
    ) catch unreachable;
}

pub fn output_title(shown: u32, total: u32, buffer: *[LINE_BYTES_MAX]u8) []const u8 {
    assert(shown <= total);
    if (shown == total) return "Output";
    return std.mem.print(
        buffer,
        "Output · last {d} of {d} lines",
        .{ shown, total },
    ) catch unreachable;
}

pub fn calls_title(total: u32, failed: u32, buffer: *[LINE_BYTES_MAX]u8) []const u8 {
    return if (failed > 0)
        std.mem.print(buffer, "Executed calls ({d}, {d} failed)", .{ total, failed }) catch
            unreachable
    else
        std.mem.print(buffer, "Executed calls ({d})", .{total}) catch unreachable;
}
