//! Owned rows for a stacked diff. Load once; drawing needs only indexed slices.
const std = @import("std");
pub const Span = @import("ymir_client").timeline.CodeSpan;
pub const FileInput = @import("ymir_client").diff.FileInput;
pub const RowKind = enum(u8) { context, added, removed, gap, note };
pub const Row = struct { number: u32, kind: RowKind };
pub const Section = struct {
    first: u32,
    count: u32 = 0,
    digits: u8 = 1,
    kind: enum { changed, added, deleted } = .changed,
};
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

pub const Store = struct {
    data: []Data = &.{},
    section_count: u32 = 0,
    row_count: u32 = 0,

    pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
        gpa.free(s.data);
        s.* = .{};
    }
    /// Each input has one file's patch. Span offsets count bytes in that patch,
    /// including its metadata, marks and line endings. Errors retain the old snapshot.
    pub fn load(s: *Store, gpa: std.mem.Allocator, files: []const FileInput) LoadError!void {
        if (files.len > 256) return error.TooManyFiles;
        const backing = try gpa.alloc(Data, 1);
        errdefer gpa.free(backing);
        const scratch = &backing[0];
        scratch.* = .{};
        var budget: usize = 256 << 10;
        for (files, 0..) |file, i| {
            if (file.patch.len > budget) return error.PatchTooLarge;
            budget -= file.patch.len;
            scratch.sections[i] = .{ .first = scratch.row_count };
            try scratch.parse(&scratch.sections[i], file.patch, file.spans);
        }
        s.deinit(gpa);
        s.* = .{
            .data = backing,
            .section_count = @intCast(files.len),
            .row_count = scratch.row_count,
        };
    }
    pub fn section(s: *const Store, i: u32) Section {
        std.debug.assert(i < s.section_count);
        return s.data[0].sections[i];
    }
    pub fn row(s: *const Store, i: u32) Row {
        std.debug.assert(i < s.row_count);
        return s.data[0].rows[i];
    }
    pub fn text(s: *const Store, i: u32) []const u8 {
        std.debug.assert(i < s.row_count);
        return s.data[0].display[i].bytes(s.data[0].bytes[0..]);
    }
    pub fn original(s: *const Store, i: u32) []const u8 {
        std.debug.assert(i < s.row_count);
        return s.data[0].raw[i].bytes(s.data[0].bytes[0..]);
    }
    pub fn spans(s: *const Store, i: u32) []const Span {
        std.debug.assert(i < s.row_count);
        return s.data[0].colors[i].spans(s.data[0].highlights[0..]);
    }
};

const Data = struct {
    sections: [256]Section = undefined,
    rows: [2048]Row = undefined,
    raw: [2048]Range = undefined,
    display: [2048]Range = undefined,
    colors: [2048]Range = undefined,
    bytes: [128 << 10]u8 = undefined,
    highlights: [4096]Span = undefined,
    row_count: u32 = 0,
    bytes_used: u32 = 0,
    spans_used: u32 = 0,

    fn parse(s: *Data, section: *Section, patch: []const u8, input: []const Span) LoadError!void {
        if (input.len > s.highlights.len) return error.TooManySpans;
        var end: u32 = 0;
        for (input) |span| {
            const past = @as(u64, span.start) + span.len;
            if (span.start < end or span.len == 0 or past > patch.len) {
                return error.InvalidSpan;
            }
            end = span.start + span.len;
        }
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
                if (a.next > old.next or b.next > new.next) try s.append(.gap, 0, "", 0, &colors);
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
                try s.append(.note, 0, line, start - 1, &colors);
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
                try s.append(kind, number, line[1..], start, &colors);
                section.digits = @max(section.digits, std.math.log10_int(number) + 1);
            }
        }
        if (old.left != 0 or new.left != 0) return error.InvalidPatch;
        section.count = s.row_count - section.first;
    }

    fn append(
        s: *Data,
        kind: RowKind,
        number: u32,
        line: []const u8,
        offset: u32,
        colors: *[]const Span,
    ) LoadError!void {
        const i = s.row_count;
        if (i == s.rows.len) return error.TooManyRows;
        if (line.len > s.bytes.len - s.bytes_used) return error.PatchTooLarge;
        s.rows[i] = .{ .kind = kind, .number = number };
        s.raw[i] = .{ .start = s.bytes_used, .len = @intCast(line.len) };
        @memcpy(s.bytes[s.bytes_used..][0..line.len], line);
        s.bytes_used += @intCast(line.len);
        const expanded = std.mem.findScalar(u8, line, '\t') != null;
        const first = s.bytes_used;
        const first_span = s.spans_used;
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
                if (width > s.bytes.len - s.bytes_used) return error.PatchTooLarge;
                @memset(s.bytes[s.bytes_used..][0..width], if (c == '\t') ' ' else c);
                s.bytes_used += width;
            }
            if (kind != .note and colors.len != 0 and colors.*[0].start <= pos) {
                if (!active) {
                    if (s.spans_used == s.highlights.len) return error.TooManySpans;
                    s.highlights[s.spans_used] = .{
                        .start = if (expanded) s.bytes_used - first - width else @intCast(j),
                        .len = 0,
                        .role = colors.*[0].role,
                    };
                    s.spans_used += 1;
                    active = true;
                }
                s.highlights[s.spans_used - 1].len += width;
            }
        }
        s.display[i] = if (expanded) .{ .start = first, .len = s.bytes_used - first } else s.raw[i];
        s.colors[i] = .{ .start = first_span, .len = s.spans_used - first_span };
        s.row_count += 1;
    }
};
const testing = std.testing;

test "diff patch: frozen changes scene" {
    // Per-file slices of 30416e4:docs/parity/visual/inputs/changes.patch.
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

test "diff patch: refused loads retain the previous rows" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const old: FileInput = .{ .path = "x", .patch = "@@ -0,0 +1 @@\n+keep" };
    try s.load(testing.allocator, &[_]FileInput{old});
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("@@ -0,0 +1,2049 @@\n");
    for (0..2049) |_| try w.writeAll("+\n");
    const too_many = w.buffered();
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
