//! The text edits of a huge file: the file goes through the steps a window at a time, so the
//! memory does not grow with the file. The count pass of edit{} gives a `Request`; the write tool
//! runs it again into the temp file of an atomic write (harness/files.zig `rewrite`).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const file_helpers = @import("file_helpers.zig");
const huge_file = @import("huge_file.zig");
const regex = @import("../regex/regex.zig");
const regex_call = @import("../regex/call.zig");
const unified_grep = @import("unified_grep.zig");

/// The bytes read at a time.
const WINDOW_BYTES: usize = 1 << 20;
/// The longest line that a regex step holds.
pub const REGEX_LINE_BYTES_MAX: usize = 8 << 20;
/// The most bytes that one step hands to the next one for one window.
const HANDOVER_BYTES_MAX: usize = 32 << 20;
/// The steps of one edit{}: the limit of its steps list.
pub const STEPS_MAX: usize = 256;

pub const Step = struct {
    find: []const u8 = "",
    with: []const u8 = "",
    regex: bool = false,
    /// The regex of the lines to delete; empty: the step is a find.
    delete: []const u8 = "",
};

/// The file as the count pass saw it. The write is refused when the file is another one.
pub const Source = struct {
    inode: Io.File.INode,
    size: u64,
    mtime_ns: i64,

    pub fn of(stat: Io.File.Stat) Source {
        return .{
            .inode = stat.inode,
            .size = stat.size,
            .mtime_ns = @truncate(stat.mtime.nanoseconds),
        };
    }

    pub fn eql(a: Source, b: Source) bool {
        return a.inode == b.inode and a.size == b.size and a.mtime_ns == b.mtime_ns;
    }
};

/// The write of a counted edit, as the `rewrite` argument of the write tool.
pub const Request = struct {
    steps: []const Step,
    /// A line break of a step follows a CRLF file, as in the steps of a normal file.
    crlf: bool = false,
    source: Source,
    counts: []const u32,
    /// The size of the new text: the disk must have it free.
    out_bytes: u64,
};

pub const Report = struct {
    counts: []const u32,
    /// The first match: its line in the text that its step got, and the start of that line.
    line: u32 = 0,
    preview: []const u8 = "",
};

/// When a pass ends early.
pub const Limits = struct {
    stop: ?*const std.atomic.Value(bool) = null,
    /// On the awake clock.
    deadline_ms: ?i64 = null,

    fn check(limits: Limits, io: Io) error{ Canceled, Timeout }!void {
        if (limits.stop) |stop| if (stop.load(.monotonic)) return error.Canceled;
        const deadline = limits.deadline_ms orelse return;
        if (Io.Timestamp.now(io, .awake).toMilliseconds() >= deadline) return error.Timeout;
    }
};

pub const Error = Allocator.Error || error{
    Canceled,
    Timeout,
    ReadFailed,
    WriteFailed,
    /// The file lost bytes while it was read.
    FileChanged,
    LineTooLong,
    HandoverTooLarge,
    /// `Diagnostics.text` says why.
    StepFailed,
};

pub const Diagnostics = struct {
    /// The failed step, from 1.
    step: usize = 0,
    text: []const u8 = "",
};

/// The refusal of an error of `run`, with a next call that works; without a final line break.
pub fn error_text(
    arena: Allocator,
    path: []const u8,
    err: Error,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const step = diagnostics.step;
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => "the run was stopped",
        error.Timeout => "the time of the script ended",
        error.ReadFailed => arena.print("cannot read \"{s}\"", .{path}),
        error.WriteFailed => arena.print("cannot write the new text of \"{s}\"", .{path}),
        error.FileChanged => arena.print("\"{s}\" changed during the edit", .{path}),
        error.LineTooLong => arena.print(
            "step {d}: \"{s}\" has a line over {d} MiB, too long for a regex; " ++
                "use a literal find (no regex=true)",
            .{ step, path, REGEX_LINE_BYTES_MAX >> 20 },
        ),
        error.HandoverTooLarge => arena.print(
            "step {d} makes over {d} MiB of new text from {d} MiB of \"{s}\"; " ++
                "make that step its own edit{{path=, find=, with=, huge=true}}",
            .{ step, HANDOVER_BYTES_MAX >> 20, WINDOW_BYTES >> 20, path },
        ),
        error.StepFailed => arena.print("step {d}: {s}", .{ step, diagnostics.text }),
    };
}

/// True for a regex that names a line break: on a huge file a regex sees one line at a time.
pub fn regex_names_line_break(pattern: []const u8) bool {
    if (std.mem.findAny(u8, pattern, "\n\r") != null) return true;
    var index: usize = 0;
    while (index + 1 < pattern.len) : (index += 1) {
        if (pattern[index] != '\\') continue;
        index += 1;
        if (pattern[index] == 'n' or pattern[index] == 'r') return true;
    }
    return false;
}

/// One step with the text that it keeps for the next window.
const Stage = struct {
    find: []const u8,
    with: []const u8,
    kind: enum { literal, regex, delete },
    /// A text that each match of the regex holds; empty: not known.
    needed: []const u8 = "",
    cache: regex.Cache,
    held: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    /// The line breaks of the text before `held`, up to the first match.
    line_breaks: u32 = 0,
    preview: []const u8 = "",

    fn init(gpa: Allocator, arena: Allocator, step: Step, crlf: bool) Allocator.Error!Stage {
        const with = if (crlf) try with_crlf(arena, step.with) else step.with;
        if (step.delete.len > 0) return .{
            .find = step.delete,
            .with = "",
            .kind = .delete,
            .needed = unified_grep.required_literal_of(step.delete),
            .cache = .init(gpa),
        };
        if (step.regex) return .{
            .find = step.find,
            .with = with,
            .kind = .regex,
            .needed = unified_grep.required_literal_of(step.find),
            .cache = .init(gpa),
        };
        return .{
            .find = if (crlf) try with_crlf(arena, step.find) else step.find,
            .with = with,
            .kind = .literal,
            .cache = .init(gpa),
        };
    }

    fn deinit(stage: *Stage, gpa: Allocator) void {
        stage.held.deinit(gpa);
        stage.cache.deinit();
        stage.* = undefined;
    }

    /// Notes a match at `at` of `text`, whose bytes before `from` are counted already.
    fn note(stage: *Stage, arena: Allocator, text: []const u8, at: usize) Allocator.Error!void {
        if (stage.count == 0) {
            stage.line_breaks +|= @intCast(std.mem.count(u8, text[0..at], "\n"));
            const shown = file_helpers.preview_of(text, at);
            stage.preview = try arena.dupe(u8, shown.text);
        }
        stage.count +|= 1;
    }

    /// Edits `text`, writes the result and gives how many bytes of `text` are done.
    fn process(
        stage: *Stage,
        arena: Allocator,
        scratch: Allocator,
        text: []const u8,
        last: bool,
        out: *Io.Writer,
        handover: ?*Io.Writer.Allocating,
        diagnostics: *Diagnostics,
    ) Error!usize {
        const done = switch (stage.kind) {
            .literal => try stage.process_literal(arena, text, last, out, handover),
            .regex, .delete => try stage.process_lines(
                arena,
                scratch,
                text,
                last,
                out,
                handover,
                diagnostics,
            ),
        };
        if (stage.count == 0) {
            stage.line_breaks +|= @intCast(std.mem.count(u8, text[0..done], "\n"));
        }
        return done;
    }

    fn process_literal(
        stage: *Stage,
        arena: Allocator,
        text: []const u8,
        last: bool,
        out: *Io.Writer,
        handover: ?*Io.Writer.Allocating,
    ) Error!usize {
        var pos: usize = 0;
        while (std.mem.findPos(u8, text, pos, stage.find)) |at| {
            try stage.note(arena, text, at);
            try out.writeAll(text[pos..at]);
            try out.writeAll(stage.with);
            try check_handover(handover);
            pos = at + stage.find.len;
        }
        // The end can be the start of a match that the next window completes.
        const keep = if (last) 0 else @min(text.len - pos, stage.find.len - 1);
        try out.writeAll(text[pos .. text.len - keep]);
        return text.len - keep;
    }

    fn process_lines(
        stage: *Stage,
        arena: Allocator,
        scratch: Allocator,
        text: []const u8,
        last: bool,
        out: *Io.Writer,
        handover: ?*Io.Writer.Allocating,
        diagnostics: *Diagnostics,
    ) Error!usize {
        const end = if (last)
            text.len
        else if (std.mem.findScalarLast(u8, text, '\n')) |at| at + 1 else 0;
        if (text.len - end > REGEX_LINE_BYTES_MAX) return error.LineTooLong;
        var pos: usize = 0;
        var start: usize = 0;
        while (start < end) {
            // A line without the needed text has no match: go to the next one that has it.
            if (stage.needed.len > 0) {
                const at = std.mem.findPos(u8, text[0..end], start, stage.needed) orelse break;
                if (std.mem.findScalarLast(u8, text[start..at], '\n')) |nl| start += nl + 1;
            }
            const stop = std.mem.findScalarPos(u8, text[0..end], start, '\n') orelse end;
            const next = @min(stop + 1, end);
            const line = std.mem.trimEnd(u8, text[start..stop], "\r");
            var ints: std.ArrayList(i64) = .empty;
            const groups = regex.exec_cached_options(
                scratch,
                line,
                stage.find,
                "",
                0,
                regex.MATCHES_MAX,
                &ints,
                true,
                regex.INTS_MAX,
                -1,
                &stage.cache,
                .{ .hash_comments = regex.hash_comments_enabled(stage.find, "") },
            ) catch |err| return stage.failed(arena, err, diagnostics);
            if (ints.items.len == 0) {
                start = next;
                continue;
            }
            switch (stage.kind) {
                .literal => unreachable,
                .delete => {
                    try stage.note(arena, text, start);
                    try out.writeAll(text[pos..start]);
                    pos = next;
                },
                .regex => {
                    const res = try file_helpers.substitute(
                        scratch,
                        line,
                        stage.with,
                        ints.items,
                        groups,
                        false,
                    );
                    if (res.err.len > 0) {
                        diagnostics.text = try arena.dupe(u8, res.err);
                        return error.StepFailed;
                    }
                    try stage.note(arena, text, start);
                    stage.count +|= @intCast(ints.items.len / (2 * groups) - 1);
                    try out.writeAll(text[pos..start]);
                    try out.writeAll(res.out);
                    pos = start + line.len;
                },
            }
            try check_handover(handover);
            start = next;
        }
        try out.writeAll(text[pos..end]);
        return end;
    }

    fn failed(
        stage: *const Stage,
        arena: Allocator,
        err: (regex.ExecError || Allocator.Error),
        diagnostics: *Diagnostics,
    ) Error {
        const cause = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |rest| rest,
        };
        diagnostics.text = regex_call.describe_with_pattern(arena, cause, .{}, stage.find) catch
            return error.OutOfMemory;
        return error.StepFailed;
    }
};

fn check_handover(handover: ?*Io.Writer.Allocating) Error!void {
    const next = handover orelse return;
    if (next.written().len > HANDOVER_BYTES_MAX) return error.HandoverTooLarge;
}

fn with_crlf(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\n') == null) return text;
    const plain = try std.mem.replaceOwned(u8, arena, text, "\r\n", "\n");
    return std.mem.replaceOwned(u8, arena, plain, "\n", "\r\n");
}

/// Runs `steps` over the first `size` bytes of `file` and writes the new text to `out`, which
/// the caller flushes. The report lives in `arena`.
pub fn run(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    file: Io.File,
    size: u64,
    steps: []const Step,
    crlf_steps: bool,
    limits: Limits,
    out: *Io.Writer,
    diagnostics: *Diagnostics,
) Error!Report {
    assert(steps.len > 0 and steps.len <= STEPS_MAX);
    const window = try gpa.alloc(u8, WINDOW_BYTES);
    defer gpa.free(window);
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // The output of a step is the input of the next one; the two buffers change places.
    var given: Io.Writer.Allocating = .init(gpa);
    defer given.deinit();
    var made: Io.Writer.Allocating = .init(gpa);
    defer made.deinit();

    const stages = try arena.alloc(Stage, steps.len);
    var ready: usize = 0;
    defer for (stages[0..ready]) |*stage| stage.deinit(gpa);

    var offset: u64 = 0;
    while (true) {
        try limits.check(io);
        const want: usize = @intCast(@min(size - offset, window.len));
        const got = file.readPositionalAll(io, window[0..want], offset) catch |err|
            return if (err == error.Canceled) error.Canceled else error.ReadFailed;
        if (got < want) return error.FileChanged;
        if (ready == 0) {
            const crlf = crlf_steps and std.mem.find(u8, window[0..got], "\r\n") != null;
            for (steps, stages) |step, *stage| {
                stage.* = try .init(gpa, arena, step, crlf);
                ready += 1;
            }
        }
        offset += got;
        const last = offset == size;
        given.clearRetainingCapacity();
        for (stages, 1..) |*stage, number| {
            diagnostics.step = number;
            const input = if (number == 1) window[0..got] else given.written();
            // Without kept text the input is used where it is.
            const text = if (stage.held.items.len == 0) input else blk: {
                try stage.held.appendSlice(gpa, input);
                break :blk stage.held.items;
            };
            const final = number == stages.len;
            made.clearRetainingCapacity();
            const target = if (final) out else &made.writer;
            const done = stage.process(
                arena,
                scratch,
                text,
                last,
                target,
                if (final) null else &made,
                diagnostics,
            ) catch |err| {
                // A buffer in memory fails only for memory.
                if (err == error.WriteFailed and !final) return error.OutOfMemory;
                return err;
            };
            const rest = text[done..];
            if (stage.held.items.len == 0) {
                try stage.held.appendSlice(gpa, rest);
            } else {
                @memmove(stage.held.items[0..rest.len], rest);
                stage.held.shrinkRetainingCapacity(rest.len);
            }
            _ = scratch_state.reset(.{ .retain_with_limit = WINDOW_BYTES });
            std.mem.swap(Io.Writer.Allocating, &given, &made);
        }
        if (last) break;
    }

    const counts = try arena.alloc(u32, stages.len);
    var report: Report = .{ .counts = counts };
    for (stages, counts) |stage, *count| {
        count.* = stage.count;
        if (stage.count == 0 or report.line > 0) continue;
        report.line = stage.line_breaks + 1;
        report.preview = stage.preview;
    }
    return report;
}

test "huge_edit: the windows give the text and the counts of a replace in memory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var prng: std.Random.DefaultPrng = .init(2636);
    const random = prng.random();
    // Few letters give many matches; the size puts two borders of windows in the text.
    const text = try arena.alloc(u8, 2 * WINDOW_BYTES + 12_345);
    for (text) |*byte| byte.* = "aab\n"[random.uintLessThan(usize, 4)];
    // A match on each border, whatever the random bytes are.
    for ([_]usize{ WINDOW_BYTES, 2 * WINDOW_BYTES }) |border|
        @memcpy(text[border - 2 ..][0..4], "a\nab");
    try tmp.dir.writeFile(io, .{ .sub_path = "text", .data = text });
    const file = try tmp.dir.openFile(io, "text", .{});
    defer file.close(io);

    const steps = [_]Step{
        .{ .find = "a\na", .with = "<\n>" },
        .{ .find = "ab", .with = "AAB", .regex = true },
        .{ .delete = "^AAB$" },
    };
    const first = try std.mem.replaceOwned(u8, arena, text, steps[0].find, steps[0].with);
    const second = try std.mem.replaceOwned(u8, arena, first, steps[1].find, steps[1].with);
    var expected: Io.Writer.Allocating = .init(arena);
    var deleted: u32 = 0;
    var lines = std.mem.splitScalar(u8, second, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "AAB")) {
            deleted += 1;
            continue;
        }
        try expected.writer.writeAll(line);
        if (lines.index != null) try expected.writer.writeByte('\n');
    }

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var diagnostics: Diagnostics = .{};
    const report = try run(
        gpa,
        arena,
        io,
        file,
        text.len,
        &steps,
        false,
        .{},
        &out.writer,
        &diagnostics,
    );
    try std.testing.expect(std.mem.eql(u8, expected.written(), out.written()));
    try std.testing.expectEqualSlices(u32, &.{
        @intCast(std.mem.count(u8, text, steps[0].find)),
        @intCast(std.mem.count(u8, first, steps[1].find)),
        deleted,
    }, report.counts);
}
