//! Render the sections collected by one public bash call. Every section before the patch
//! consists of line records; Git prefixes or quotes user content in those records.
const std = @import("std");
const List = std.ArrayList(u8);
const Allocator = std.mem.Allocator;

pub const BREAK = "\n__ymir_git_section__";
pub const NEXT = " && printf '\\n__ymir_git_section__\\n' && ";

const END = "\n__ymir_git_end__";
pub const FINISH = " && printf '\\n__ymir_git_end__'";
pub const PATCH_LINES_MAX = 2000;
pub const BYTES_MAX = 1 << 20;
const RECORDS_MAX = 10000;

/// An absent final record is not an empty check or an empty patch.
fn check_patch(patch: []const u8) error{ReportLimit}!void {
    const lines = std.mem.count(u8, std.mem.trim(u8, patch, "\n"), "\n");
    if (lines >= PATCH_LINES_MAX) return error.ReportLimit;
}

pub const FILES_MAX = 12;
pub const LOG_MAX = 50;
pub const FILE_LOG_FORMAT = "--format='%x09%h%x09%s' --name-only --no-color --no-show-signature";

pub const CommitLog = struct {
    pub const Commit = struct {
        hash: []const u8,
        subject: []const u8,
        files: [FILES_MAX][]const u8 = undefined,
        total_files: u32 = 0,
    };

    commits: []const Commit,
    more: bool,
    limit: u32,
};

/// Only a commit header starts with a literal tab: Git quotes paths with tabs,
/// and writes each subject on the same line as its hash.
pub fn parse_file_log(
    arena: Allocator,
    bytes: []const u8,
    limit: u32,
) (Allocator.Error || error{ InvalidReport, ReportLimit })!CommitLog {
    std.debug.assert(limit <= LOG_MAX);
    if (bytes.len > BYTES_MAX) return error.ReportLimit;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var commits: std.ArrayList(CommitLog.Commit) = .empty;
    var more = false;
    while (lines.next()) |line| {
        if (line[0] == '\t') {
            const hash, const subject = std.mem.cutScalar(u8, line[1..], '\t') orelse
                return error.InvalidReport;
            if (hash.len == 0) return error.InvalidReport;
            if (commits.items.len == limit) {
                more = true;
                break;
            }
            try commits.append(arena, .{ .hash = hash, .subject = subject });
        } else {
            if (commits.items.len == 0) return error.InvalidReport;
            const commit = &commits.items[commits.items.len - 1];
            if (commit.total_files < FILES_MAX) commit.files[commit.total_files] = line;
            commit.total_files += 1;
        }
    }
    return .{ .commits = commits.items, .more = more, .limit = limit };
}

/// Append the log after the preceding report line, without a trailing newline.
pub fn append_file_log(arena: Allocator, out: *List, log: CommitLog) Allocator.Error!void {
    if (log.commits.len == 0) return;
    if (log.more) try out.print(arena, "\nshown: {d} newest (log={d} shows more)", .{
        log.commits.len, @min(LOG_MAX, log.limit * 2),
    });
    var with_files = false;
    for (log.commits) |*commit| {
        if (commit.total_files > 0) with_files = true;
    }
    try out.print(arena, "\ncommits[{d}]{{hash,subject{s}}}:", .{
        log.commits.len, if (with_files) ",files" else "",
    });
    var cells: std.Io.Writer.Allocating = .init(arena);
    var files: List = .empty;
    const model_text = @import("../harness/model_text.zig");
    for (log.commits) |*commit| {
        cells.clearRetainingCapacity();
        model_text.cell(&cells.writer, commit.hash) catch return error.OutOfMemory;
        cells.writer.writeByte(',') catch return error.OutOfMemory;
        model_text.cell(&cells.writer, commit.subject) catch return error.OutOfMemory;
        if (with_files) {
            files.clearRetainingCapacity();
            for (commit.files[0..@min(FILES_MAX, commit.total_files)], 0..) |path, i| {
                if (i > 0) try files.appendSlice(arena, ", ");
                try files.appendSlice(arena, path);
            }
            if (commit.total_files > FILES_MAX) {
                try files.print(arena, " … {d} more", .{commit.total_files - FILES_MAX});
            }
            cells.writer.writeByte(',') catch return error.OutOfMemory;
            model_text.cell(&cells.writer, files.items) catch return error.OutOfMemory;
        }
        try out.print(arena, "\n  {s}", .{cells.written()});
    }
}

pub fn render(
    arena: Allocator,
    bytes: []const u8,
    base: ?[]const u8,
    hunks: bool,
    file_log: ?CommitLog,
) ![]const u8 {
    if (bytes.len > BYTES_MAX or std.mem.count(u8, bytes, "\n") > RECORDS_MAX) {
        return error.ReportLimit;
    }
    const complete = std.mem.trimEnd(u8, bytes, "\r\n");
    if (!std.mem.endsWith(u8, complete, END)) return error.IncompleteReport;
    const records = complete[0 .. complete.len - END.len];
    const section_count: usize = if (hunks) 5 else 4;
    if (std.mem.count(u8, records, BREAK) != section_count) return error.IncompleteReport;
    var sections = std.mem.splitSequence(u8, records, BREAK);
    var header = std.mem.tokenizeScalar(u8, sections.next().?, '\n');
    const branch = header.next() orelse return error.InvalidReport;
    const head = header.next() orelse return error.InvalidReport;
    var out: List = .empty;
    try out.print(arena, "{s} @ {s}", .{ branch, head });
    if (base) |name| {
        const fork = header.next() orelse return error.InvalidReport;
        const count_line = header.next() orelse return error.InvalidReport;
        var counts = std.mem.tokenizeAny(u8, count_line, " \t");
        const behind = counts.next() orelse return error.InvalidReport;
        const ahead = counts.next() orelse return error.InvalidReport;
        try out.print(arena, ", base {s} (fork {s}): {s} ahead, {s} behind", .{
            name, fork[0..@min(7, fork.len)], ahead, behind,
        });
    }
    if (header.next() != null) return error.InvalidReport;
    const status_section = sections.next() orelse return error.InvalidReport;
    var status = std.mem.tokenizeScalar(u8, status_section, '\n');
    var rows: List = .empty;
    var count: usize = 0;
    var untracked: usize = 0;
    while (status.next()) |line| {
        if (line.len < 4) return error.InvalidReport;
        const code = std.mem.trim(u8, line[0..2], " ");
        if (std.mem.eql(u8, code, "??")) untracked += 1;
        try rows.print(arena, "{s}{s} {s}", .{ if (count == 0) ": " else ", ", code, line[3..] });
        count += 1;
    }
    try out.print(arena, "\nstatus: {d}{s}", .{ count, rows.items });
    rows.clearRetainingCapacity();
    count = 0;
    const log_section = sections.next() orelse return error.InvalidReport;
    var log = std.mem.tokenizeScalar(u8, log_section, '\n');
    if (file_log) |commits| try append_file_log(arena, &out, commits);
    while (file_log == null) {
        const line = log.next() orelse break;
        const hash, const subject = std.mem.cutScalar(u8, line, '\t') orelse
            return error.InvalidReport;
        var cells: std.Io.Writer.Allocating = .init(arena);
        const model_text = @import("../harness/model_text.zig");
        try model_text.cell(&cells.writer, hash);
        try cells.writer.writeByte(',');
        try model_text.cell(&cells.writer, subject);
        try rows.print(arena, "\n  {s}", .{cells.written()});
        count += 1;
    }
    if (count > 0) {
        try out.print(arena, "\ncommits[{d}]{{hash,subject}}:{s}", .{ count, rows.items });
    }
    var stats = std.mem.tokenizeScalar(u8, sections.next() orelse return error.InvalidReport, '\n');
    rows.clearRetainingCapacity();
    count = 0;
    var adds: u64 = 0;
    var dels: u64 = 0;
    while (stats.next()) |line| {
        const a, const rest = std.mem.cutScalar(u8, line, '\t') orelse return error.InvalidReport;
        const d, const path = std.mem.cutScalar(u8, rest, '\t') orelse return error.InvalidReport;
        try rows.print(arena, "{s}{s}", .{ if (count == 0) ": " else ", ", path });
        if (std.mem.eql(u8, a, "-")) try rows.appendSlice(arena, " (binary)") else {
            adds += try std.fmt.parseInt(u32, a, 10);
            dels += try std.fmt.parseInt(u32, d, 10);
            try rows.print(arena, " +{s} -{s}", .{ a, d });
        }
        count += 1;
    }
    try out.print(arena, "\ndiff ({s}): {d} file{s}, +{d} -{d}{s}", .{
        if (base != null) "vs fork point" else "uncommitted",
        count,
        if (count == 1) "" else "s",
        adds,
        dels,
        rows.items,
    });
    if (untracked > 0) try out.print(arena, " (and {d} untracked, not in the diff)", .{untracked});
    rows.clearRetainingCapacity();
    count = 0;
    var check = std.mem.tokenizeScalar(u8, sections.next() orelse return error.InvalidReport, '\n');
    while (check.next()) |line| {
        if (std.mem.findScalar(u8, " +-", line[0]) != null) continue;
        try rows.print(arena, "\n  {s}", .{line});
        count += 1;
    }
    if (count == 0) {
        try out.appendSlice(arena, "\ncheck: clean");
    } else {
        try out.print(arena, "\ncheck: {d} problem{s}{s}", .{
            count,
            if (count == 1) "" else "s",
            rows.items,
        });
    }
    if (hunks) {
        rows.clearRetainingCapacity();
        count = 0;
        var path: []const u8 = "";
        var body = false;
        try check_patch(sections.rest());
        var patch = std.mem.tokenizeScalar(u8, sections.rest(), '\n');
        while (patch.next()) |line| {
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                body = false;
                path = "";
            } else if (std.mem.startsWith(u8, line, "@@")) {
                try rows.print(arena, "\n{s} {s}", .{ path, line });
                body = true;
                count += 1;
            } else if (body) {
                try rows.print(arena, "\n{s}", .{line});
            } else if (std.mem.startsWith(u8, line, "+++ b/") or
                std.mem.startsWith(u8, line, "--- a/"))
            {
                path = line[6..];
            }
        }
        try out.print(arena, "\nhunks: {d}{s}", .{ count, rows.items });
    }
    return out.items;
}

test "codemode helpers: git refuses missing report records and bounded reads" {
    const t = std.testing;
    var owner: std.heap.ArenaAllocator = .init(t.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const section = BREAK ++ "\n";
    const prefix = "main\na123456\n" ++ section ++ section ++ section ++ section;
    try t.expectError(error.IncompleteReport, render(arena, prefix, null, false, null));
    try t.expectError(error.IncompleteReport, render(arena, prefix ++ END, null, true, null));
    const partial_patch = prefix ++ BREAK ++ "\ndiff --git a/f b/f\n";
    try t.expectError(error.IncompleteReport, render(arena, partial_patch, null, true, null));
    const too_large = try arena.alloc(u8, BYTES_MAX + 1);
    @memset(too_large, 'x');
    try t.expectError(error.ReportLimit, render(arena, too_large, null, false, null));
    const records = too_large[0 .. RECORDS_MAX + 1];
    @memset(records, '\n');
    try t.expectError(error.ReportLimit, render(arena, records, null, false, null));
    var patch: List = .empty;
    try patch.appendSlice(arena, prefix ++ BREAK ++ "\n");
    for (0..PATCH_LINES_MAX + 1) |_| try patch.appendSlice(arena, "+x\n");
    try patch.appendSlice(arena, END);
    try t.expectError(error.ReportLimit, render(arena, patch.items, null, true, null));
}
