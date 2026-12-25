//! Owned rows for a stacked diff. Load once; drawing needs only indexed slices.
const std = @import("std");
pub const Span = @import("ymir_client").timeline.CodeSpan;
pub const FileInput = @import("ymir_client").diff.FileInput;
pub const RowKind = enum(u8) { context, added, removed, gap, note };
pub const Row = struct { number: u32, kind: RowKind, gap: u32 = 0 };
pub const Section = struct {
    first: u32,
    count: u32 = 0,
    digits: u8 = 1,
    kind: enum { changed, added, deleted } = .changed,
    /// The removed lines that an added line of the same change block replaces.
    modified: u32 = 0,
};

/// Pairs the removed and the added lines of one change block: each pair is one modified line.
/// A block ends at a context line, a gap or a hunk header.
const Pairing = struct {
    removed: u32 = 0,
    added: u32 = 0,
    modified: u32 = 0,

    fn take(p: *Pairing, kind: RowKind) void {
        switch (kind) {
            .removed => p.removed += 1,
            .added => p.added += 1,
            .context, .gap, .note => p.end_block(),
        }
    }

    fn end_block(p: *Pairing) void {
        p.modified += @min(p.removed, p.added);
        p.removed = 0;
        p.added = 0;
    }
};

/// The modified lines of one unified patch, for a view that keeps no rows of it.
pub fn modified_lines(patch: []const u8) u32 {
    var pairs: Pairing = .{};
    var hunk = false;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@")) hunk = true;
        if (!hunk or line.len == 0) continue;
        switch (line[0]) {
            '+' => pairs.take(.added),
            '-' => pairs.take(.removed),
            NO_NEWLINE_MARK => {},
            else => pairs.take(.context),
        }
    }
    pairs.end_block();
    return pairs.modified;
}

/// The first byte of the "No newline at end of file" note, which can stand inside a block.
const NO_NEWLINE_MARK = '\\';

pub const LoadError = error{
    OutOfMemory,
    TooManyFiles,
    PatchTooLarge,
    TooManyRows,
    TooManySpans,
    InvalidPatch,
    InvalidSpan,
};
const Range = struct {
    start: u32,
    len: u32,
    fn bytes(r: Range, data: []const u8) []const u8 {
        return data[r.start..][0..r.len];
    }
    fn spans(r: Range, data: []const Span) []const Span {
        return data[r.start..][0..r.len];
    }
};
const Side = struct {
    next: u64 = 1,
    left: u32 = 0,
    fn parse(s: []const u8, mark: u8) LoadError!Side {
        if (s.len < 2 or s[0] != mark) return error.InvalidPatch;
        var parts = std.mem.splitScalar(u8, s[1..], ',');
        const first = try decimal(parts.next().?);
        const count = if (parts.next()) |n| try decimal(n) else 1;
        if (parts.next() != null or (first == 0 and count != 0)) return error.InvalidPatch;
        if (@as(u64, first) + count > @as(u64, std.math.maxInt(u32)) + 1) return error.InvalidPatch;
        // A zero-length range names the line *before* the insertion point.
        return .{ .next = @as(u64, first) + @intFromBool(count == 0), .left = count };
    }
    fn take(s: *Side) LoadError!u32 {
        if (s.left == 0) return error.InvalidPatch;
        s.left -= 1;
        s.next += 1;
        return @intCast(s.next - 1);
    }
};
fn decimal(s: []const u8) LoadError!u32 {
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidPatch;
    return std.fmt.parseInt(u32, s, 10) catch error.InvalidPatch;
}

/// The most files of one load.
pub const FILES_MAX = 4096;
pub const PATCH_BYTES_MAX = 32 << 20;
/// The most rows of one file. Each file has its own rows, so a big file does not take the room
/// of the others (reference: src/gui/app_diff.odin:283, rows[i] = diff.file_rows(f)).
pub const FILE_ROWS_MAX = 1 << 18;
/// The most display bytes (with tabs expanded) and color spans of one file.
pub const FILE_BYTES_MAX = 128 << 20;
pub const FILE_SPANS_MAX = 1 << 20;

/// Rows keep one index space over all files: row `i` is in the section whose range holds it.
pub const Store = struct {
    files: []FileRows = &.{},
    sections: []Section = &.{},
    section_count: u32 = 0,
    row_count: u32 = 0,

    pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
        for (s.files) |*file| file.deinit(gpa);
        gpa.free(s.files);
        gpa.free(s.sections);
        s.* = .{};
    }
    /// Each input has one file's patch. Span offsets count bytes in that patch,
    /// including its metadata, marks and line endings. Errors retain the old snapshot.
    pub fn load(s: *Store, gpa: std.mem.Allocator, files: []const FileInput) LoadError!void {
        if (files.len > FILES_MAX) return error.TooManyFiles;
        var bytes: usize = 0;
        for (files) |file| {
            bytes += file.patch.len;
            for (file.parts) |part| bytes += part.text.len;
        }
        if (bytes > PATCH_BYTES_MAX) return error.PatchTooLarge;
        for (files) |file| {
            if (file.parts.len > FILE_ROWS_MAX) return error.TooManyRows;
        }
        const sections = try gpa.alloc(Section, files.len);
        errdefer gpa.free(sections);
        const built = try gpa.alloc(FileRows, files.len);
        var built_count: usize = 0;
        errdefer {
            for (built[0..built_count]) |*file| file.deinit(gpa);
            gpa.free(built);
        }
        var row_count: u32 = 0;
        for (files, sections, built) |file, *file_section, *rows| {
            rows.* = .{};
            built_count += 1;
            file_section.* = .{ .first = row_count };
            if (file.parts.len == 0) {
                try rows.parse(gpa, file_section, file.patch, file.spans);
            } else {
                var last: u32 = 0;
                for (file.parts) |part| {
                    try rows.recorded(gpa, file_section, part.text, part.spans, &last);
                }
            }
            file_section.modified = rows.modified();
            row_count += file_section.count;
        }
        s.deinit(gpa);
        s.* = .{
            .files = built,
            .sections = sections,
            .section_count = @intCast(files.len),
            .row_count = row_count,
        };
    }
    pub fn section(s: *const Store, i: u32) Section {
        std.debug.assert(i < s.section_count);
        return s.sections[i];
    }
    pub fn row(s: *const Store, i: u32) Row {
        const at = s.locate(i);
        return s.files[at.file].lines.items(.row)[at.local];
    }
    /// The rows of all files that are not gaps: the body lines of the source.
    pub fn body_lines(s: *const Store) u32 {
        var n: u32 = 0;
        for (s.files) |*file| {
            for (file.lines.items(.row)) |r| n += @intFromBool(r.kind != .gap);
        }
        return n;
    }
    /// Exact new-side line, then the first greater line, then the section's last row.
    pub fn line_row(s: *const Store, file: u32, line: u32) ?u32 {
        const part = s.section(file);
        if (line == 0 or part.count == 0) return null;
        var next: ?u32 = null;
        for (s.files[file].lines.items(.row), 0..) |row_info, local| {
            const index: u32 = part.first + @as(u32, @intCast(local));
            switch (row_info.kind) {
                .added, .context => {
                    if (row_info.number == line) return index;
                    if (row_info.number > line and next == null) next = index;
                },
                .removed, .gap, .note => {},
            }
        }
        return next orelse ((part.first + part.count) - 1);
    }

    pub fn text(s: *const Store, i: u32) []const u8 {
        const at = s.locate(i);
        const file = &s.files[at.file];
        return file.lines.items(.display)[at.local].bytes(file.bytes.items);
    }
    pub fn original(s: *const Store, i: u32) []const u8 {
        const at = s.locate(i);
        const file = &s.files[at.file];
        return file.lines.items(.raw)[at.local].bytes(file.bytes.items);
    }
    pub fn spans(s: *const Store, i: u32) []const Span {
        const at = s.locate(i);
        const file = &s.files[at.file];
        return file.lines.items(.colors)[at.local].spans(file.highlights.items);
    }

    /// The file and its own row of the global row `i`: the last section that starts at or
    /// before `i`. An empty section starts where the next one starts, so it is never the last.
    fn locate(s: *const Store, i: u32) struct { file: u32, local: u32 } {
        std.debug.assert(i < s.row_count);
        var low: u32 = 0;
        var high: u32 = s.section_count;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (s.sections[middle].first <= i) low = middle else high = middle;
        }
        const local = i - s.sections[low].first;
        std.debug.assert(local < s.sections[low].count);
        return .{ .file = low, .local = local };
    }
};

const Line = struct {
    row: Row,
    raw: Range,
    display: Range,
    colors: Range,
};

/// The rows of one file, with their text and color spans.
const FileRows = struct {
    lines: std.MultiArrayList(Line) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    highlights: std.ArrayList(Span) = .empty,

    fn deinit(s: *FileRows, gpa: std.mem.Allocator) void {
        s.lines.deinit(gpa);
        s.bytes.deinit(gpa);
        s.highlights.deinit(gpa);
        s.* = undefined;
    }

    fn count(s: *const FileRows) u32 {
        return @intCast(s.lines.len);
    }

    fn modified(s: *const FileRows) u32 {
        var pairs: Pairing = .{};
        for (s.lines.items(.row), s.lines.items(.raw)) |line, raw| {
            const bytes = raw.bytes(s.bytes.items);
            if (line.kind == .note and bytes.len > 0 and bytes[0] == NO_NEWLINE_MARK) continue;
            pairs.take(line.kind);
        }
        pairs.end_block();
        return pairs.modified;
    }

    fn validate_spans(patch: []const u8, input: []const Span) LoadError!void {
        if (input.len > FILE_SPANS_MAX) return error.TooManySpans;
        var end: u32 = 0;
        for (input) |span| {
            const past = @as(u64, span.start) + span.len;
            if (span.start < end or span.len == 0 or past > patch.len) {
                return error.InvalidSpan;
            }
            end = span.start + span.len;
        }
    }

    fn parse(
        s: *FileRows,
        gpa: std.mem.Allocator,
        section: *Section,
        patch: []const u8,
        input: []const Span,
    ) LoadError!void {
        try validate_spans(patch, input);
        var colors = input;
        var old: Side = .{};
        var new: Side = .{};
        var hunk = false;
        var offset: u32 = 0;
        while (offset < patch.len) {
            const newline = std.mem.findScalarPos(u8, patch, offset, '\n') orelse patch.len;
            const line = std.mem.trimEnd(u8, patch[offset..newline], "\r");
            const start = offset + 1;
            offset = @intCast(newline + 1);
            if (std.mem.startsWith(u8, line, "@@")) {
                if (old.left != 0 or new.left != 0) return error.InvalidPatch;
                var words = std.mem.tokenizeScalar(u8, line, ' ');
                if (!std.mem.eql(u8, words.next().?, "@@")) return error.InvalidPatch;
                const a = try Side.parse(words.next() orelse return error.InvalidPatch, '-');
                const b = try Side.parse(words.next() orelse return error.InvalidPatch, '+');
                const close = words.next() orelse return error.InvalidPatch;
                if (!std.mem.eql(u8, close, "@@")) return error.InvalidPatch;
                if (a.next < old.next or b.next < new.next) return error.InvalidPatch;
                // The gap counts the old side's unmodified lines (src/diff/diff.odin:94).
                if (a.next > old.next or b.next > new.next) {
                    try s.recorded_gap(gpa, a.next - old.next, &colors);
                }
                old = a;
                new = b;
                hunk = true;
            } else if (!hunk) {
                if (std.mem.eql(u8, line, "--- /dev/null") or
                    std.mem.startsWith(u8, line, "new file mode "))
                {
                    section.kind = .added;
                }
                if (std.mem.eql(u8, line, "+++ /dev/null") or
                    std.mem.startsWith(u8, line, "deleted file mode "))
                {
                    section.kind = .deleted;
                }
            } else if (std.mem.eql(u8, line, "\\ No newline at end of file")) {
                try s.append(gpa, .note, 0, line, start - 1, &colors);
            } else {
                if (line.len == 0) return error.InvalidPatch;
                const kind: RowKind = switch (line[0]) {
                    ' ' => .context,
                    '+' => .added,
                    '-' => .removed,
                    else => return error.InvalidPatch,
                };
                const before = if (kind != .added) try old.take() else 0;
                const number = if (kind != .removed) try new.take() else before;
                try s.append(gpa, kind, number, line[1..], start, &colors);
                section.digits = @max(section.digits, std.math.log10_int(number) + 1);
            }
        }
        if (old.left != 0 or new.left != 0) return error.InvalidPatch;
        section.count = s.count();
    }

    /// Recorded parts can overlap, and a synthesized write has no hunk header.
    fn recorded(
        s: *FileRows,
        gpa: std.mem.Allocator,
        section: *Section,
        patch: []const u8,
        input: []const Span,
        last: *u32,
    ) LoadError!void {
        try validate_spans(patch, input);
        const hunk = std.mem.startsWith(u8, patch, "@@") or
            std.mem.find(u8, patch, "\n@@") != null;
        var body = !hunk;
        var old: u64 = 1;
        var new: u64 = 1;
        var offset: u32 = 0;
        var colors = input;
        const first = s.count();
        const previous = last.*;
        while (offset < patch.len) {
            const end = std.mem.findScalarPos(u8, patch, offset, '\n') orelse patch.len;
            const line = std.mem.trimEnd(u8, patch[offset..end], "\r");
            const start = offset;
            offset = @intCast(end + 1);
            if (line.len == 0 and offset >= patch.len) continue;
            if (std.mem.startsWith(u8, line, "@@")) {
                body = true;
                if (recorded_ranges(line)) |sides| {
                    if (sides[0].next > old) {
                        const gap = sides[0].next - old;
                        try s.recorded_gap(gpa, gap, &colors);
                    }
                    old = sides[0].next;
                    new = sides[1].next;
                    continue;
                }
            }
            if (!body) continue;
            if (s.count() == first and first > 0) try s.recorded_gap(gpa, 0, &colors);
            const mark = if (line.len == 0) ' ' else line[0];
            const kind: RowKind = switch (mark) {
                '+' => .added,
                '-' => .removed,
                ' ' => if (hunk) .context else .note,
                else => .note,
            };
            const number = switch (kind) {
                .added, .context => new,
                .removed => old,
                .note, .gap => 0,
            };
            if (number > std.math.maxInt(u32)) return error.InvalidPatch;
            const n: u32 = @intCast(number);
            if (n != 0) section.digits = @max(section.digits, std.math.log10_int(n) + 1);
            if (kind == .removed or kind == .context) old += 1;
            if (kind == .added or kind == .context) {
                last.* = @max(last.*, n);
                new += 1;
            }
            const skip: u32 = @intFromBool(kind != .note and line.len > 0);
            try s.append(gpa, kind, n, line[skip..], start + skip, &colors);
        }
        const rows = s.lines.items(.row);
        if (first > 0 and first < rows.len and rows[first].gap > 0) {
            for (rows[first + 1 ..]) |row| {
                if (row.number == 0) continue;
                rows[first].gap = @min(rows[first].gap, row.number -| previous -| 1);
                break;
            }
        }
        section.count = s.count();
    }

    fn recorded_ranges(line: []const u8) ?[2]Side {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse return null, "@@")) return null;
        const left = Side.parse(words.next() orelse return null, '-') catch return null;
        const right = Side.parse(words.next() orelse return null, '+') catch return null;
        if (!std.mem.eql(u8, words.next() orelse return null, "@@")) return null;
        return .{ left, right };
    }

    fn recorded_gap(
        s: *FileRows,
        gpa: std.mem.Allocator,
        gap: u64,
        colors: *[]const Span,
    ) LoadError!void {
        try s.append(gpa, .gap, 0, "", 0, colors);
        s.lines.items(.row)[s.lines.len - 1].gap = @intCast(@min(gap, std.math.maxInt(u32)));
    }

    fn append(
        s: *FileRows,
        gpa: std.mem.Allocator,
        kind: RowKind,
        number: u32,
        line: []const u8,
        offset: u32,
        colors: *[]const Span,
    ) LoadError!void {
        if (s.lines.len == FILE_ROWS_MAX) return error.TooManyRows;
        if (line.len > FILE_BYTES_MAX - s.bytes.items.len) return error.PatchTooLarge;
        try s.lines.ensureUnusedCapacity(gpa, 1);
        const raw: Range = .{ .start = @intCast(s.bytes.items.len), .len = @intCast(line.len) };
        try s.bytes.appendSlice(gpa, line);
        const expanded = std.mem.findScalar(u8, line, '\t') != null;
        const first: u32 = @intCast(s.bytes.items.len);
        const first_span: u32 = @intCast(s.highlights.items.len);
        var active = false;
        for (line, 0..) |c, j| {
            const pos = offset + j;
            // Move the span cursor forward only. A multiline span resumes on the next row.
            while (colors.len != 0 and colors.*[0].start + colors.*[0].len <= pos) {
                colors.* = colors.*[1..];
                active = false;
            }
            const width: u32 = if (c == '\t') 4 else 1;
            if (expanded) {
                if (width > FILE_BYTES_MAX - s.bytes.items.len) return error.PatchTooLarge;
                try s.bytes.appendNTimes(gpa, if (c == '\t') ' ' else c, width);
            }
            if (kind != .note and colors.len != 0 and colors.*[0].start <= pos) {
                if (!active) {
                    if (s.highlights.items.len == FILE_SPANS_MAX) return error.TooManySpans;
                    const used: u32 = @intCast(s.bytes.items.len);
                    try s.highlights.append(gpa, .{
                        .start = if (expanded) used - first - width else @intCast(j),
                        .len = 0,
                        .role = colors.*[0].role,
                    });
                    active = true;
                }
                s.highlights.items[s.highlights.items.len - 1].len += width;
            }
        }
        const used: u32 = @intCast(s.bytes.items.len);
        const spans_used: u32 = @intCast(s.highlights.items.len);
        s.lines.appendAssumeCapacity(.{
            .row = .{ .kind = kind, .number = number },
            .raw = raw,
            .display = if (expanded) .{ .start = first, .len = used - first } else raw,
            .colors = .{ .start = first_span, .len = spans_used - first_span },
        });
    }
};
const testing = std.testing;

test "diff patch: frozen changes scene" {
    // Per-file slices of one fixed two-file patch.
    const files = [_]FileInput{
        .{
            .path = "src/main.odin",
            .patch = "diff --git a/src/main.odin b/src/main.odin\n" ++
                "--- a/src/main.odin\n" ++
                "+++ b/src/main.odin\n" ++
                "@@ -1,5 +1,6 @@\n" ++
                " package main\n" ++
                " \n" ++
                " main :: proc() {\n" ++
                "-\tprintln(\"hi\")\n" ++
                "+\tprintln(\"hello\")\n" ++
                "+\tprintln(\"world\")\n" ++
                " }\n",
        },
        .{
            .path = "notes.txt",
            .patch = "diff --git a/notes.txt b/notes.txt\n" ++
                "new file mode 100644\n" ++
                "--- /dev/null\n" ++
                "+++ b/notes.txt\n" ++
                "@@ -0,0 +1 @@\n" ++
                "+Review the main procedure.\n",
        },
        .{ .path = "empty" },
    };
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    try s.load(testing.allocator, &files);
    try testing.expectEqual(.changed, s.section(0).kind);
    try testing.expectEqual(7, s.section(0).count);
    try testing.expectEqual(.added, s.section(1).kind);
    try testing.expectEqual(7, s.section(1).first);
    try testing.expectEqual(1, s.section(1).count);
    try testing.expectEqual(0, s.section(2).count);
    try testing.expectEqual(1, s.section(0).modified);
    try testing.expectEqual(1, modified_lines(files[0].patch));
    try testing.expectEqual(0, s.section(1).modified);
    try testing.expectEqual(0, modified_lines(files[1].patch));
    // The note between the two lines of a pair does not end their block; a context line does.
    try testing.expectEqual(1, modified_lines("@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+b"));
    try testing.expectEqual(0, modified_lines("@@ -1,2 +1,2 @@\n-a\n same\n+b\n"));
    const kinds = [_]RowKind{
        .context,
        .context,
        .context,
        .removed,
        .added,
        .added,
        .context,
        .added,
    };
    const numbers = [_]u32{ 1, 2, 3, 4, 4, 5, 6, 1 };
    for (kinds, numbers, 0..) |kind, n, i| {
        try testing.expectEqual(kind, s.row(@intCast(i)).kind);
        try testing.expectEqual(n, s.row(@intCast(i)).number);
        try testing.expectEqual(0, s.spans(@intCast(i)).len);
    }
    try testing.expectEqualStrings("    println(\"hello\")", s.text(4));
    try testing.expectEqualStrings("\tprintln(\"hello\")", s.original(4));
    try testing.expectEqualStrings("Review the main procedure.", s.text(7));
}

test "diff patch: wire byte ranges after a tab and multibyte text" {
    const patch = "@@ -1 +1 @@\r\n-\tlocal x\r\n+\tlocal é = 2\r\n";
    const local: u32 = @intCast(std.mem.find(u8, patch, "local é").?);
    const highlights = [_]Span{
        .{ .start = local, .len = 5, .role = .keyword },
        .{ .start = local + 11, .len = 1, .role = .number },
    };
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    try s.load(testing.allocator, &[_]FileInput{.{
        .path = "x.lua",
        .patch = patch,
        .spans = &highlights,
    }});
    try testing.expectEqual(0, s.spans(0).len);
    try testing.expectEqual(2, s.spans(1).len);
    for (s.spans(1), [_][]const u8{ "local", "2" }, highlights) |span, want, wire| {
        try testing.expectEqualStrings(want, s.text(1)[span.start..][0..span.len]);
        try testing.expectEqual(wire.role, span.role);
    }
}

test "diff patch: a midline tab shows four spaces but copies as one byte" {
    const header = "@@ -0,0 +1 @@\n+";
    const files = [_]FileInput{.{
        .path = "x",
        .patch = header ++ "a\tb",
        .spans = &.{.{ .start = header.len + 1, .len = 2, .role = .string }},
    }};
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    try s.load(testing.allocator, &files);
    try testing.expectEqualStrings("a    b", s.text(0));
    try testing.expectEqualStrings("a\tb", s.original(0));
    try testing.expectEqual(1, s.spans(0).len);
    try testing.expectEqual(1, s.spans(0)[0].start);
    try testing.expectEqual(5, s.spans(0)[0].len);
}

test "diff patch: gaps, adjacent hunks, deletion and EOF note" {
    const patch = "+++ /dev/null\n@@ -9 +0,0 @@\n-old\n" ++
        "@@ -10 +0,0 @@\n-more\n" ++
        "@@ -13 +0,0 @@\n-end\n\\ No newline at end of file";
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    try s.load(testing.allocator, &[_]FileInput{.{ .path = "x", .patch = patch }});
    try testing.expectEqual(.deleted, s.section(0).kind);
    try testing.expectEqual(2, s.section(0).digits);
    try testing.expectEqual(6, s.section(0).count);
    try testing.expectEqual(.gap, s.row(0).kind);
    try testing.expectEqual(10, s.row(2).number);
    try testing.expectEqual(.gap, s.row(3).kind);
    try testing.expectEqual(.note, s.row(5).kind);
    try testing.expectEqualStrings("\\ No newline at end of file", s.text(5));
}

// reference: src/diff/diff_test.odin:11 (test_rows_numbers_and_gaps)
test "diff patch: a gap row counts the unmodified lines before its hunk" {
    const patch = "--- a.txt\n+++ a.txt\n@@ -3,3 +3,3 @@\n c\n-old\n+new\n d\n" ++
        "@@ -20,2 +20,3 @@\n x\n+y\n z\n\\ No newline at end of file\n";
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    try s.load(testing.allocator, &[_]FileInput{.{ .path = "a.txt", .patch = patch }});
    try testing.expectEqual(10, s.section(0).count);
    try testing.expectEqual(Row{ .number = 0, .kind = .gap, .gap = 2 }, s.row(0));
    try testing.expectEqual(Row{ .number = 3, .kind = .context }, s.row(1));
    try testing.expectEqual(Row{ .number = 0, .kind = .gap, .gap = 14 }, s.row(5));
    try testing.expectEqual(Row{ .number = 20, .kind = .context }, s.row(6));
    try testing.expectEqual(.note, s.row(9).kind);
}

test "diff patch: overlapping recorded parts keep their line numbers" {
    const files = [_]FileInput{.{ .path = "notes.txt", .parts = &.{
        .{ .text = "+First\n+Second" },
        .{ .text = "@@ -2 +2 @@\n-Second\n+Again" },
        .{ .text = "@@ -7 +7 @@\n-Before\n+After" },
    } }};
    var store: Store = .{};
    defer store.deinit(testing.allocator);
    try store.load(testing.allocator, &files);
    try testing.expectEqual(8, store.section(0).count);
    try testing.expectEqual(.gap, store.row(2).kind);
    try testing.expectEqual(0, store.row(2).gap);
    try testing.expectEqual(2, store.row(4).number);
    try testing.expectEqualStrings("Again", store.text(4));
    try testing.expectEqual(.gap, store.row(5).kind);
    try testing.expectEqual(4, store.row(5).gap);
    try testing.expectEqual(@as(?u32, 1), store.line_row(0, 2));
    try testing.expectEqual(@as(?u32, 7), store.line_row(0, 6));
    try testing.expectEqual(@as(?u32, 7), store.line_row(0, 99));
    try testing.expectEqual(@as(?u32, null), store.line_row(0, 0));
}

// no reference test: src/diff/diff_test.odin tests the rows of one file only; the rows of each
// file are their own slice in src/gui/app_diff.odin:283 (rows[i] = diff.file_rows(f)).
test "diff patch: more than 2048 rows over several files load, and each file keeps its rows" {
    const gpa = testing.allocator;
    const names = [_][]const u8{ "a.txt", "b.txt", "c.txt" };
    var patches: [names.len]std.Io.Writer.Allocating = undefined;
    for (&patches) |*p| p.* = .init(gpa);
    defer for (&patches) |*p| p.deinit();
    var files: [names.len]FileInput = undefined;
    for (&patches, &files, names) |*p, *file, name| {
        try p.writer.writeAll("@@ -0,0 +1,1000 @@\n");
        for (0..1000) |line| try p.writer.print("+{s} {d}\n", .{ name, line + 1 });
        file.* = .{ .path = name, .patch = p.written() };
    }
    var s: Store = .{};
    defer s.deinit(gpa);
    try s.load(gpa, &files);
    try testing.expectEqual(3000, s.row_count);
    for (names, 0..) |name, i| {
        const part = s.section(@intCast(i));
        try testing.expectEqual(@as(u32, @intCast(i * 1000)), part.first);
        try testing.expectEqual(1000, part.count);
        try testing.expectEqual(4, part.digits);
        const last = part.first + part.count - 1;
        try testing.expectEqual(1000, s.row(last).number);
        var buffer: [32]u8 = undefined;
        const want = try std.mem.print(&buffer, "{s} 1000", .{name});
        try testing.expectEqualStrings(want, s.text(last));
        try testing.expectEqual(@as(?u32, part.first), s.line_row(@intCast(i), 1));
    }
}

// no reference test: git grep -n -i -E 'TooManyRows|InvalidPatch|InvalidSpan|ROWS_MAX|rows_max'
//   a0301b53d -- src/diff src/gui
test "diff patch: refused loads retain the previous rows" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const old: FileInput = .{ .path = "x", .patch = "@@ -0,0 +1 @@\n+keep" };
    try s.load(testing.allocator, &[_]FileInput{old});
    // One file over FILE_ROWS_MAX rows. The limit was 2048 rows for all files together.
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try w.writer.print("@@ -0,0 +1,{d} @@\n", .{FILE_ROWS_MAX + 1});
    for (0..FILE_ROWS_MAX + 1) |_| try w.writer.writeAll("+\n");
    const too_many = w.written();
    const large = [_]FileInput{.{ .path = "y", .patch = too_many }};
    try testing.expectError(error.TooManyRows, s.load(testing.allocator, &large));
    const incomplete = [_]FileInput{ old, .{ .path = "y", .patch = "@@ -8 +2 @@\n" } };
    try testing.expectError(error.InvalidPatch, s.load(testing.allocator, &incomplete));
    const outside = [_]FileInput{.{
        .path = "y",
        .spans = &.{.{ .start = 0, .len = 1, .role = .keyword }},
    }};
    try testing.expectError(error.InvalidSpan, s.load(testing.allocator, &outside));
    try testing.expectEqual(1, s.row_count);
    try testing.expectEqualStrings("keep", s.text(0));
}
