//! File inputs for the diff view, from Git replies or recorded timeline patches.
const std = @import("std");
const timeline = @import("timeline.zig");
const wire = @import("wire.zig");

pub const Patch = struct {
    text: []const u8,
    spans: []const timeline.CodeSpan = &.{},
};

pub const FileInput = struct {
    path: []const u8,
    old_path: []const u8 = "",
    status: wire.VcsFileStatus = .modified,
    is_test: bool = false,
    add: u32 = 0,
    del: u32 = 0,
    patch: []const u8 = "",
    spans: []const timeline.CodeSpan = &.{},
    /// Independent recorded patches. Git inputs use `patch` and `spans` instead.
    parts: []const Patch = &.{},
    /// Patch was omitted because the diff exceeded the output limit.
    omitted: bool = false,
    /// Omitted file is binary.
    binary: bool = false,
};

pub const DiffFiles = struct {
    files: []const FileInput,
    truncated: bool = false,
};

pub const Error = std.mem.Allocator.Error || error{TooManyFiles};

/// The bytes of a stray leading line that the log shows.
const LEADING_LINE_SHOWN_MAX = 120;

/// The path of a `diff --git a/X b/Y` header when both sides name the same file. The server
/// runs Git with rename detection (-M), so the sides differ for a rename or a copy: then null,
/// and the `rename to`, `copy to` or `+++` line names the file. Split at the midpoint: either
/// name may itself contain spaces or the text " b/".
fn same_path(names: []const u8) ?[]const u8 {
    const half = names.len / 2;
    if (half < 3 or names.len % 2 == 0 or names[half] != ' ') return null;
    const a = names[0..half];
    const b = names[half + 1 ..];
    const quoted = a[0] == '"';
    const i: usize = @intFromBool(quoted);
    if (quoted and (b[0] != '"' or a[half - 1] != '"')) return null;
    if (a[i] != 'a' or b[i] != 'b' or a[i + 1] != '/' or
        !std.mem.eql(u8, a[i + 1 ..], b[i + 1 ..])) return null;
    // Keep Git's escaped spelling of control bytes in display paths.
    if (half - i <= i + 2) return null;
    return a[i + 2 .. half - i];
}

/// The path in a `rename to`, `copy from` or `+++ b/` value, after `prefix`. Git quotes a name
/// with special bytes (keep its escaped spelling, drop the quotes) and ends a `---` or `+++`
/// name that has a space with a tab.
fn line_path(value: []const u8, prefix: []const u8) ?[]const u8 {
    var name = std.mem.trimEnd(u8, value, "\t");
    if (name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"') {
        name = name[1 .. name.len - 1];
    }
    if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len) return null;
    return name[prefix.len..];
}

/// The longest start of `patch` within `bytes_max` that ends before a file header, or else
/// at the end of a line.
fn cut_patch(patch: []const u8, bytes_max: usize) []const u8 {
    std.debug.assert(patch.len > bytes_max);
    const head = patch[0 .. bytes_max + 1];
    if (std.mem.findLast(u8, head, "\ndiff --git ")) |at| return patch[0 .. at + 1];
    if (std.mem.findLast(u8, head[0..bytes_max], "\n")) |at| return patch[0 .. at + 1];
    return patch[0..0];
}

/// Apply one header line (before the first hunk) of a Git file section to `file`.
fn header_line(file: *FileInput, line: []const u8) void {
    if (std.mem.startsWith(u8, line, "rename from ")) {
        file.status = .renamed;
        file.old_path = line_path(line["rename from ".len..], "") orelse file.old_path;
    } else if (std.mem.startsWith(u8, line, "rename to ")) {
        file.status = .renamed;
        file.path = line_path(line["rename to ".len..], "") orelse file.path;
    } else if (std.mem.startsWith(u8, line, "copy from ")) {
        file.status = .added;
        file.old_path = line_path(line["copy from ".len..], "") orelse file.old_path;
    } else if (std.mem.startsWith(u8, line, "copy to ")) {
        file.status = .added;
        file.path = line_path(line["copy to ".len..], "") orelse file.path;
    } else if (std.mem.startsWith(u8, line, "new file mode ")) {
        file.status = .added;
    } else if (std.mem.startsWith(u8, line, "deleted file mode ")) {
        file.status = .deleted;
    } else if (std.mem.startsWith(u8, line, "+++ ") and file.path.len == 0) {
        file.path = line_path(line["+++ ".len..], "b/") orelse "";
    }
}

/// Add `file` (when there is one) with its section `text`; false: it has no path, so it is
/// left out.
fn keep(
    arena: std.mem.Allocator,
    result: *std.ArrayList(FileInput),
    file: ?FileInput,
    text: []const u8,
    limit: usize,
) Error!bool {
    var done = file orelse return true;
    done.patch = text;
    if (done.path.len == 0) return false;
    if (result.items.len == limit) return error.TooManyFiles;
    try result.append(arena, done);
    return true;
}

/// The file sections of a Git patch. A section whose file has no path is left out, text
/// before the first file header is left out, and a patch over wire.MESSAGE_BYTES_MAX keeps
/// the whole files that fit: each marks `truncated`. One bad line never fails the whole diff.
pub fn files(arena: std.mem.Allocator, whole: []const u8, limit: usize) Error!DiffFiles {
    const over = whole.len > wire.MESSAGE_BYTES_MAX;
    const patch = if (over) cut_patch(whole, wire.MESSAGE_BYTES_MAX) else whole;
    var truncated = over;
    var result: std.ArrayList(FileInput) = .empty;
    var current: ?FileInput = null;
    var offset: usize = 0;
    var start: usize = 0;
    var hunk = false;
    while (offset < patch.len) {
        const end = std.mem.findScalarPos(u8, patch, offset, '\n') orelse patch.len;
        const line = patch[offset..end];
        const prefix = "diff --git ";
        if (std.mem.startsWith(u8, line, prefix)) {
            if (!try keep(arena, &result, current, patch[start..offset], limit)) truncated = true;
            start = offset;
            hunk = false;
            current = .{ .path = same_path(line[prefix.len..]) orelse "" };
        } else if (current) |*file| {
            if (std.mem.startsWith(u8, line, "@@ ")) {
                hunk = true;
            } else if (!hunk) {
                header_line(file, line);
            } else if (line.len > 0) {
                switch (line[0]) {
                    '+' => file.add += 1,
                    '-' => file.del += 1,
                    else => {},
                }
            }
        } else if (line.len > 0 and !truncated) {
            truncated = true;
            std.log.info("vcs/diff: text before the first file header was left out: {s}", .{
                line[0..@min(line.len, LEADING_LINE_SHOWN_MAX)],
            });
        }
        offset = end + 1;
    }
    if (!try keep(arena, &result, current, patch[start..], limit)) truncated = true;
    return .{ .files = result.items, .truncated = truncated };
}

/// Parse `result.diff` and enrich each file with S8 `result.files` metadata (`status`,
/// `is_test`, `old_path`, `added`, `deleted`). Files reported in `result.files` whose patches
/// were omitted (e.g. binary or size-truncated) are still included and mark `truncated`.
pub fn files_from_result(
    arena: std.mem.Allocator,
    result: wire.VcsDiffResult,
    limit: usize,
) Error!DiffFiles {
    const parsed_all = try files(arena, result.diff, limit);
    const parsed = parsed_all.files;
    if (result.files.len == 0 and result.omitted.len == 0) {
        return .{ .files = parsed, .truncated = parsed_all.truncated or result.truncated };
    }
    var out: std.ArrayList(FileInput) = .empty;
    const needed = @max(parsed.len, result.files.len) + result.omitted.len;
    try out.ensureTotalCapacity(arena, @min(needed, limit));
    var truncated = parsed_all.truncated or result.truncated;
    for (result.files) |meta| {
        if (out.items.len >= limit) {
            truncated = true;
            break;
        }
        var found: ?FileInput = null;
        for (parsed) |item| {
            if (std.mem.eql(u8, item.path, meta.path)) {
                found = item;
                break;
            }
        }
        var entry = found orelse FileInput{ .path = meta.path };
        if (found == null and result.diff.len > 0 and (meta.added > 0 or meta.deleted > 0)) {
            truncated = true;
        }
        entry.status = meta.status;
        entry.is_test = meta.is_test;
        entry.old_path = meta.old_path orelse "";
        if (meta.added > 0) entry.add = @intCast(@min(meta.added, std.math.maxInt(u32)));
        if (meta.deleted > 0) entry.del = @intCast(@min(meta.deleted, std.math.maxInt(u32)));
        if (meta.spans.len > 0 and entry.patch.len > 0) {
            entry.spans = try decode_diff_spans(arena, meta.spans, entry.patch.len);
        }
        out.appendAssumeCapacity(entry);
    }
    for (parsed) |item| {
        if (out.items.len >= limit) break;
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.path, item.path)) {
                seen = true;
                break;
            }
        }
        if (!seen) out.appendAssumeCapacity(item);
    }
    for (result.omitted) |item| {
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.path, item.path)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        if (out.items.len >= limit) {
            truncated = true;
            break;
        }
        out.appendAssumeCapacity(.{
            .path = item.path,
            .old_path = item.old_path orelse "",
            .status = if (item.old_path != null) .renamed else .modified,
            .is_test = item.is_test,
            .add = if (item.added > 0) @intCast(@min(item.added, std.math.maxInt(u32))) else 0,
            .del = if (item.removed > 0) @intCast(@min(item.removed, std.math.maxInt(u32))) else 0,
            .omitted = true,
            .binary = item.binary,
        });
    }
    return .{ .files = out.items, .truncated = truncated };
}

// The budgets of a recorded diff. Past one, the rest is left out (or a part's spans past a
// file's budget: its text stays without colour) and the diff is marked truncated. The store
// also bounds decoded rows and display bytes.
const FILES_MAX = 256;
const PATCH_BYTES_MAX = 256 << 10;
const PARTS_MAX = 2048;
/// The spans of one file: the most the server's highlighter gives one text
/// (server/src/syntax/highlight.zig SPANS_MAX), so a file keeps all the spans it gets.
const FILE_SPANS_MAX = 16 << 10;
const ROLE_COUNT = @typeInfo(wire.HighlightRole).@"enum".field_names.len;

/// The valid spans of `raw` over a text of `patch_len` bytes: sorted, apart, inside the text,
/// with a known role; at most FILE_SPANS_MAX.
pub fn decode_diff_spans(
    arena: std.mem.Allocator,
    raw: []const wire.HighlightSpan,
    patch_len: usize,
) std.mem.Allocator.Error![]const timeline.CodeSpan {
    var list: std.ArrayList(timeline.CodeSpan) = .empty;
    try list.ensureTotalCapacity(arena, @min(raw.len, FILE_SPANS_MAX));
    var end: u32 = 0;
    for (raw) |triple| {
        if (list.items.len >= FILE_SPANS_MAX) break;
        const start = triple[0];
        const len = triple[1];
        const role = triple[2];
        if (len == 0 or role >= ROLE_COUNT or start < end) continue;
        const past = @as(u64, start) + len;
        if (past > patch_len) continue;
        list.appendAssumeCapacity(.{
            .start = start,
            .len = len,
            .role = @fromBackingInt(@as(u8, @intCast(role))),
        });
        end = start + len;
    }
    return list.items;
}

/// Collect patches from successful edits, writes, nested records, and completed file changes.
/// Paths under `root` become relative, ordered by first appearance. Independent parts keep
/// their original line numbers and sort stably by their first numbered row. Text borrows
/// `source` until its next change; result arrays and rebased spans use `arena`.
/// Past the file limit or a patch budget, the rest is left out and the result is `truncated`.
pub fn recorded_files(
    arena: std.mem.Allocator,
    source: *const timeline.Timeline,
    root: []const u8,
    limit: usize,
) std.mem.Allocator.Error!DiffFiles {
    return recorded_turn_files(arena, source, root, limit, "");
}

/// `recorded_files` of the rows of one turn; an empty `turn` takes every row.
pub fn recorded_turn_files(
    arena: std.mem.Allocator,
    source: *const timeline.Timeline,
    root: []const u8,
    limit: usize,
    turn: []const u8,
) std.mem.Allocator.Error!DiffFiles {
    var collected: Recorded = .{
        .arena = arena,
        .root = root,
        .limit = @min(limit, FILES_MAX),
    };
    for (0..source.row_count()) |index| {
        const row = source.row(@intCast(index));
        if (turn.len > 0 and !std.mem.eql(u8, row.turn, turn)) continue;
        switch (row.detail) {
            .tool => |tool| switch (tool.verb) {
                .codemode => {
                    // The nested records are individually successful, even if the script failed.
                    if (row.state == .completed or row.state == .failed) {
                        try collected.script(row);
                    }
                },
                .edit, .write => {
                    if (row.state != .completed or row.subject.len == 0 or row.patch.len == 0) {
                        continue;
                    }
                    const path = relative_path(row.subject, root);
                    if (collected.has_record(source, tool.parent, path, row.patch)) continue;
                    try collected.add(path, .{ .text = row.patch, .spans = row.patch_code });
                },
                else => {},
            },
            .file_change => {
                if (row.state == .completed and row.title.len != 0 and row.body.len != 0) {
                    try collected.add(relative_path(row.title, root), .{
                        .text = row.body,
                        .spans = row.body_code,
                    });
                }
            },
            else => {},
        }
    }
    return collected.finish();
}

/// The most turns the source picker lists under Runs.
pub const TURNS_MAX = 200;

/// A turn with recorded changes: its number (1 = the first turn of the timeline), its id
/// and the first line of its prompt. The texts borrow the timeline until its next change.
pub const TurnRef = struct {
    number: u32,
    id: []const u8,
    prompt: []const u8 = "",
};

/// The turns that recorded a change, newest first, at most `out.len` (the newest ones).
pub fn changed_turns(source: *const timeline.Timeline, out: []TurnRef) []TurnRef {
    std.debug.assert(out.len <= TURNS_MAX);
    var count: usize = 0;
    var current: ?TurnRef = null;
    var changed = false;
    for (0..source.row_count()) |index| {
        const row = source.row(@intCast(index));
        if (row.turn.len == 0) continue;
        const same = if (current) |turn| std.mem.eql(u8, turn.id, row.turn) else false;
        if (!same) {
            if (current) |turn| if (changed) push_turn(out, &count, turn);
            const number = if (current) |turn| turn.number + 1 else 1;
            current = .{ .number = number, .id = row.turn };
            changed = false;
        }
        const prompt = row.kind == .user_message and !row.automatic and !row.steer;
        if (prompt and current.?.prompt.len == 0) current.?.prompt = first_line(row.body);
        if (records_change(row)) changed = true;
    }
    if (current) |turn| if (changed) push_turn(out, &count, turn);
    const turns = out[0..count];
    std.mem.reverse(TurnRef, turns);
    return turns;
}

/// Appends `turn`; when `out` is full, the oldest turn makes room.
fn push_turn(out: []TurnRef, count: *usize, turn: TurnRef) void {
    if (out.len == 0) return;
    if (count.* == out.len) {
        @memmove(out[0 .. out.len - 1], out[1..]);
        count.* -= 1;
    }
    out[count.*] = turn;
    count.* += 1;
}

fn first_line(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..end], " \t\r");
}

/// The rows `recorded_turn_files` takes a patch from.
pub fn records_change(row: timeline.RowView) bool {
    return switch (row.detail) {
        .tool => |tool| switch (tool.verb) {
            .codemode => (row.state == .completed or row.state == .failed) and row.patch.len != 0,
            .edit, .write => row.state == .completed and row.subject.len != 0 and
                row.patch.len != 0,
            else => false,
        },
        .file_change => row.state == .completed and row.title.len != 0 and row.body.len != 0,
        else => false,
    };
}

/// The display spelling of a path in the project.
pub fn relative_path(path: []const u8, root: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "./")) return path[2..];
    if (root.len == 0) return path;
    const base = std.mem.trimEnd(u8, root, "/");
    if (path.len > base.len + 1 and path[base.len] == '/' and
        std.mem.startsWith(u8, path, base)) return path[base.len + 1 ..];
    return path;
}

const Recorded = struct {
    const Part = struct {
        file: u32,
        line: u64,
        patch: Patch,
        claimed: bool = false,

        fn less(_: void, a: Part, b: Part) bool {
            if (a.file != b.file) return a.file < b.file;
            return a.line < b.line;
        }
    };
    const Counts = struct { add: u32 = 0, del: u32 = 0, spans_left: u32 = FILE_SPANS_MAX };
    const Range = struct { start: u32, end: u32 };

    arena: std.mem.Allocator,
    root: []const u8,
    limit: usize,
    paths: std.array_hash_map.String(u32) = .empty,
    counts: std.ArrayList(Counts) = .empty,
    parts: std.ArrayList(Part) = .empty,
    scripts: std.AutoHashMapUnmanaged(timeline.RowIndex, Range) = .empty,
    bytes_left: usize = PATCH_BYTES_MAX,
    /// A file, a part or a span was left out at a limit.
    truncated: bool = false,

    /// Keeps the part when it fits the file limit and the budgets; a part's spans past its
    /// file's span budget are left out, and its text stays.
    fn add(records: *Recorded, path: []const u8, patch: Patch) std.mem.Allocator.Error!void {
        if (patch.text.len > records.bytes_left or records.parts.items.len == PARTS_MAX) {
            records.truncated = true;
            return;
        }
        const file: u32 = records.paths.get(path) orelse file: {
            if (records.counts.items.len == records.limit) {
                records.truncated = true;
                return;
            }
            const index: u32 = @intCast(records.counts.items.len);
            try records.parts.ensureUnusedCapacity(records.arena, 1);
            try records.counts.append(records.arena, .{});
            try records.paths.put(records.arena, path, index);
            break :file index;
        };
        try records.parts.ensureUnusedCapacity(records.arena, 1);
        const counts = &records.counts.items[file];
        const kept: u32 = @intCast(@min(patch.spans.len, counts.spans_left));
        if (kept < patch.spans.len) records.truncated = true;
        counts.spans_left -= kept;
        records.bytes_left -= patch.text.len;
        const stats = patch_stats(patch.text);
        counts.add += stats.add;
        counts.del += stats.del;
        records.parts.appendAssumeCapacity(.{
            .file = file,
            .line = stats.line,
            .patch = .{ .text = patch.text, .spans = patch.spans[0..kept] },
        });
    }

    fn script(records: *Recorded, row: timeline.RowView) std.mem.Allocator.Error!void {
        if (row.patch.len == 0) return;
        const first = records.parts.items.len;
        var path: []const u8 = "";
        var start: usize = 0;
        var spans = row.patch_code;
        var lines = std.mem.splitScalar(u8, row.patch, '\n');
        var offset: usize = 0;
        while (lines.next()) |line| {
            const mark = line.len != 0 and line[0] == timeline.PATCH_PATH_MARK;
            // This is a timeline summary, not a line of the preceding patch.
            const summary = lines.rest().len == 0 and
                std.mem.startsWith(u8, line, "\\ ") and std.mem.endsWith(u8, line, " not shown");
            if (mark or summary) {
                try records.section(path, row.patch, start, offset, &spans);
                path = if (mark) line[1..] else "";
                start = offset + line.len + 1;
            }
            offset += line.len + 1;
        }
        if (path.len != 0) try records.section(path, row.patch, start, row.patch.len, &spans);
        if (first != records.parts.items.len) {
            try records.scripts.put(records.arena, .of(row.index), .{
                .start = @intCast(first),
                .end = @intCast(records.parts.items.len),
            });
        }
    }

    fn section(
        records: *Recorded,
        path: []const u8,
        text: []const u8,
        start: usize,
        end: usize,
        spans: *[]const timeline.CodeSpan,
    ) std.mem.Allocator.Error!void {
        if (path.len == 0 or start == end) return;
        while (spans.len != 0 and @as(usize, spans.*[0].start) + spans.*[0].len <= start) {
            spans.* = spans.*[1..];
        }
        var local: std.ArrayList(timeline.CodeSpan) = .empty;
        for (spans.*) |span| {
            if (span.start >= end) break;
            const begin = @max(span.start, start);
            const past = @min(@as(usize, span.start) + span.len, end);
            try local.append(records.arena, .{
                .start = @intCast(begin - start),
                .len = @intCast(past - begin),
                .role = span.role,
            });
        }
        try records.add(relative_path(path, records.root), .{
            .text = text[start..end],
            .spans = local.items,
        });
    }

    /// A linked child can repeat a marker section, or carry a patch the script did not retain.
    /// Match one for one so equal patches from distinct calls do not collapse.
    fn has_record(
        records: *Recorded,
        source: *const timeline.Timeline,
        parent: timeline.RowIndex,
        path: []const u8,
        patch: []const u8,
    ) bool {
        const file = records.paths.get(path) orelse return false;
        const text = without_final_newline(patch);
        var ancestor = parent;
        for (0..timeline.DEPTH_MAX) |_| {
            const index = ancestor.get() orelse break;
            if (records.scripts.get(ancestor)) |range| {
                for (records.parts.items[range.start..range.end]) |*part| {
                    if (part.claimed or part.file != file) continue;
                    if (std.mem.eql(u8, text, without_final_newline(part.patch.text))) {
                        part.claimed = true;
                        return true;
                    }
                }
            }
            const row = source.row(index);
            ancestor = if (row.detail == .tool) row.detail.tool.parent else .none;
        }
        return false;
    }

    fn finish(records: *Recorded) std.mem.Allocator.Error!DiffFiles {
        std.mem.sort(Part, records.parts.items, {}, Part.less);
        const result = try records.arena.alloc(FileInput, records.counts.items.len);
        const parts = try records.arena.alloc(Patch, records.parts.items.len);
        var offset: usize = 0;
        for (result, records.paths.keys(), records.counts.items, 0..) |*file, path, count, index| {
            const start = offset;
            while (offset < parts.len) : (offset += 1) {
                if (records.parts.items[offset].file != index) break;
                parts[offset] = records.parts.items[offset].patch;
            }
            file.* = .{
                .path = path,
                .add = count.add,
                .del = count.del,
                .parts = parts[start..offset],
            };
        }
        return .{ .files = result, .truncated = records.truncated };
    }
};

fn without_final_newline(text: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
}

fn range_start(range: []const u8, side: u8) ?u64 {
    if (range.len < 2 or range[0] != side) return null;
    const end = std.mem.findScalar(u8, range, ',') orelse range.len;
    const first = std.fmt.parseInt(u32, range[1..end], 10) catch return null;
    return @as(u64, first) + @intFromBool(std.mem.eql(u8, range[end..], ",0"));
}

pub const LineCounts = struct { add: u32, del: u32 };

/// The added and the removed lines of a unified patch, as `recorded_turn_files` counts them.
pub fn patch_counts(text: []const u8) LineCounts {
    const stats = patch_stats(text);
    return .{ .add = stats.add, .del = stats.del };
}

const PatchStats = struct { line: u64 = std.math.maxInt(u64), add: u32 = 0, del: u32 = 0 };

fn patch_stats(text: []const u8) PatchStats {
    var hunk: ?usize = if (std.mem.startsWith(u8, text, "@@ ")) 0 else null;
    if (hunk == null) {
        if (std.mem.find(u8, text, "\n@@ ")) |start| hunk = start + 1;
    }
    if (hunk == null and std.mem.startsWith(u8, text, "diff --git ")) return .{};
    var lines = std.mem.splitScalar(u8, text[hunk orelse 0 ..], '\n');
    var stats: PatchStats = .{};
    var old: u64 = 1;
    var new: u64 = 1;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@ ")) {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            _ = words.next();
            old = range_start(words.next() orelse "", '-') orelse old;
            new = range_start(words.next() orelse "", '+') orelse new;
            continue;
        }
        switch (line[0]) {
            '+' => stats.add += 1,
            '-' => stats.del += 1,
            ' ' => {},
            else => continue,
        }
        if (stats.line == std.math.maxInt(u64)) stats.line = if (line[0] == '-') old else new;
    }
    return stats;
}

test "vcs/diff: split file sections including metadata and count only hunk lines" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const one = "diff --git a/one b/two b/one b/two\n" ++
        "--- a/one b/two\n+++ b/one b/two\n@@ -1 +1 @@\n---old\n+++new\n";
    const two = "diff --git a/x b/x\ndeleted file mode 100644\n";
    const found = (try files(state.allocator(), one ++ two, 2)).files;
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqualStrings("one b/two", found[0].path);
    try std.testing.expectEqualStrings(one, found[0].patch);
    try std.testing.expectEqualStrings(two, found[1].patch);
    try std.testing.expectEqual(1, found[0].add);
    try std.testing.expectEqual(1, found[0].del);
    try std.testing.expectError(error.TooManyFiles, files(state.allocator(), one ++ two, 1));
}

test "vcs/diff: text before the first file header is left out and marks the diff truncated" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const two = "diff --git a/x b/x\ndeleted file mode 100644\n";
    const found = try files(state.allocator(), "warning: text\n\n" ++ two, 1);
    try std.testing.expect(found.truncated);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("x", found.files[0].path);
    try std.testing.expectEqualStrings(two, found.files[0].patch);
    const whole = try files(state.allocator(), two, 1);
    try std.testing.expect(!whole.truncated);
}

// no reference test: git grep -n recorded_files a0301b53d -- 'src/*_test.odin'
test "recorded changes: file order, grouped parts, and only recorded successes" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var source: timeline.Timeline = .init(testing.allocator);
    defer source.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":9,"session":{"id":"s","status":"idle","last_seq":9},"items":[
        \\ {"id":"late","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"/work/z"},"result":{"patch":"@@ -9 +9 @@\n-old\n+late"}}},
        \\ {"id":"failed","kind":"tool_call","status":"failed","data":{"tool":"edit",
        \\  "args":{"path":"failed"},"result":{"patch":"+no"}}},
        \\ {"id":"args","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"args","oldText":"old","newText":"new"}}},
        \\ {"id":"change","kind":"file_change","status":"completed","data":{"path":"a",
        \\  "kind":"modify","diff":"--- a/a\n+++ b/a\n@@ -2 +2 @@\n-old\n+new"}},
        \\ {"id":"script","kind":"tool_call","status":"failed","data":{"tool":"codemode",
        \\  "result":{"nestedCalls":{"omitted":1,"calls":[
        \\   {"status":"ok","arguments":{"path":"z"},"details":{"patch":"@@ -2 +0,0 @@\n-cut"}},
        \\   {"status":"error","arguments":{"path":"ignored"},"details":{"patch":"+no"}},
        \\   {"status":"ok","arguments":{"path":"z"},"details":{"patch":"@@ -2 +2 @@\n-x\n+y"}}]}},
        \\  "x-ymir/highlight":[{"field":"x-ymir/nested","index":2,"spans":[[16,1,1]]}]}},
        \\ {"id":"child","kind":"tool_call","status":"completed","data":{
        \\  "tool":"edit","parent":"script",
        \\  "args":{"path":"/work/z"},"result":{"patch":"@@ -2 +2 @@\n-x\n+y"}}},
        \\ {"id":"other_child","kind":"tool_call","status":"completed","data":{"tool":"write",
        \\  "parent":"script","args":{"path":"/workspace/top"},"result":{"patch":"+++ text"}}}
        \\ ]}
    , .{});
    try source.load(arena, snapshot);

    const recorded = try recorded_files(arena, &source, "/work", 3);
    try testing.expect(!recorded.truncated);
    const result = recorded.files;
    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings("z", result[0].path);
    try testing.expectEqualStrings("a", result[1].path);
    try testing.expectEqualStrings("/workspace/top", result[2].path);
    try testing.expectEqual(2, result[0].add);
    try testing.expectEqual(3, result[0].del);
    try testing.expectEqual(3, result[0].parts.len);
    // The equal line-2 keys retain record order, before the earlier line-9 edit.
    try testing.expectEqualStrings("@@ -2 +0,0 @@\n-cut\n", result[0].parts[0].text);
    try testing.expectEqualStrings("@@ -2 +2 @@\n-x\n+y\n", result[0].parts[1].text);
    try testing.expectEqualStrings("@@ -9 +9 @@\n-old\n+late", result[0].parts[2].text);
    try testing.expectEqual(1, result[0].parts[1].spans.len);
    try testing.expectEqual(16, result[0].parts[1].spans[0].start);
    const replacement = "--- a/a\n+++ b/a\n@@ -2 +2 @@\n-old\n+new";
    try testing.expectEqualStrings(replacement, result[1].parts[0].text);
    try testing.expectEqual(1, result[1].add);
    try testing.expectEqual(1, result[1].del);
    try testing.expectEqualStrings("+++ text", result[2].parts[0].text);
    try testing.expectEqual(1, result[2].add);
    // Past the file limit, the first files stay and the result says that some are left out.
    const cut = try recorded_files(arena, &source, "/work", 2);
    try testing.expect(cut.truncated);
    try testing.expectEqual(2, cut.files.len);
    try testing.expectEqualStrings("z", cut.files[0].path);
    try testing.expectEqualStrings("a", cut.files[1].path);
}

// reference: src/diff/diff_test.odin:73 (turns: the turns that changed something, newest first);
// the Zig input is the timeline, so the fixture is timeline items, not change records.
test "recorded changes: changed turns newest first with their prompts; one turn's files" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var source: timeline.Timeline = .init(testing.allocator);
    defer source.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":9,"session":{"id":"s","status":"idle","last_seq":9},"items":[
        \\ {"id":"p1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"fix the parser\nsecond line"}},
        \\ {"id":"e1","turn":"t1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"/work/z"},"result":{"patch":"@@ -9 +9 @@\n-old\n+new"}}},
        \\ {"id":"p2","turn":"t2","kind":"user_message","status":"completed",
        \\  "data":{"text":"just a question"}},
        \\ {"id":"a2","turn":"t2","kind":"agent_message","status":"completed",
        \\  "data":{"text":"an answer"}},
        \\ {"id":"p3","turn":"t3","kind":"user_message","status":"completed",
        \\  "data":{"text":"rename"}},
        \\ {"id":"c3","turn":"t3","kind":"file_change","status":"completed","data":{"path":"a",
        \\  "kind":"modify","diff":"--- a/a\n+++ b/a\n@@ -2 +2 @@\n-old\n+new"}}
        \\ ]}
    , .{});
    try source.load(arena, snapshot);

    var buffer: [TURNS_MAX]TurnRef = undefined;
    const turns = changed_turns(&source, &buffer);
    try testing.expectEqual(2, turns.len);
    try testing.expectEqual(3, turns[0].number);
    try testing.expectEqualStrings("t3", turns[0].id);
    try testing.expectEqualStrings("rename", turns[0].prompt);
    try testing.expectEqual(1, turns[1].number);
    try testing.expectEqualStrings("fix the parser", turns[1].prompt);
    // A full buffer keeps the newest turn.
    const newest = changed_turns(&source, buffer[0..1]);
    try testing.expectEqual(1, newest.len);
    try testing.expectEqual(3, newest[0].number);
    const one = try recorded_turn_files(arena, &source, "/work", 8, "t1");
    try testing.expectEqual(1, one.files.len);
    try testing.expectEqualStrings("z", one.files[0].path);
    const all = try recorded_turn_files(arena, &source, "/work", 8, "");
    try testing.expectEqual(2, all.files.len);
}

// no reference test: git grep -n -i "spans_max\|max_spans" a0301b53d -- src/gui finds no cap.
test "diff: a file with more than 4096 spans keeps its colour past the old cap" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const header = "diff --git a/a.zig b/a.zig\n--- /dev/null\n+++ b/a.zig\n" ++
        "@@ -0,0 +1,5000 @@\n";
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, header);
    const raw = try arena.alloc(wire.HighlightSpan, 5000);
    for (raw, 0..) |*span, line| {
        span.* = .{ @intCast(header.len + line * 3 + 1), 1, 1 };
        try text.appendSlice(arena, "+a\n");
    }
    const meta = [_]wire.VcsDiffFile{
        .{ .path = "a.zig", .status = .added, .added = 5000, .spans = raw },
    };
    const result = try files_from_result(arena, .{ .diff = text.items, .files = &meta }, 8);
    try testing.expectEqual(1, result.files.len);
    const spans = result.files[0].spans;
    try testing.expectEqual(5000, spans.len);
    try testing.expectEqual(header.len + 4999 * 3 + 1, spans[4999].start);
}

// no reference test: Zig wire VcsDiffFile.spans decoded into FileInput.spans
test "diff: files_from_result preserves validated wire highlight spans" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const patch =
        "diff --git a/a.odin b/a.odin\n" ++
        "--- a/a.odin\n" ++
        "+++ b/a.odin\n" ++
        "@@ -1 +1 @@\n" ++
        "+package main\n";
    const pkg_pos: u32 = @intCast(std.mem.find(u8, patch, "package").?);
    const spans = [_]wire.HighlightSpan{
        .{ pkg_pos, "package".len, @backingInt(wire.HighlightRole.keyword) },
        .{ pkg_pos + 2, 2, 1 }, // overlapping: dropped
        .{ 9999, 2, 1 }, // out of bounds: dropped
    };
    const meta = [_]wire.VcsDiffFile{.{
        .path = "a.odin",
        .status = .modified,
        .added = 1,
        .spans = &spans,
    }};
    const out = try files_from_result(arena, .{ .diff = patch, .files = &meta }, 8);
    try testing.expectEqual(1, out.files.len);
    try testing.expectEqual(1, out.files[0].spans.len);
    try testing.expectEqual(pkg_pos, out.files[0].spans[0].start);
    try testing.expectEqual(@as(u32, "package".len), out.files[0].spans[0].len);
    try testing.expectEqual(wire.HighlightRole.keyword, out.files[0].spans[0].role);
}

// no reference test: rename, copy and size cases of the Git diff parser are Zig client behavior
fn git_files(arena: std.mem.Allocator, patch: []const u8) Error!DiffFiles {
    return files_from_result(arena, .{ .diff = patch }, 8);
}

test "diff: git rename with edits takes the new path and the old path" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const patch = "diff --git a/src/old.zig b/src/new.zig\n" ++
        "similarity index 80%\nrename from src/old.zig\nrename to src/new.zig\n" ++
        "index 1111111..2222222 100644\n--- a/src/old.zig\n+++ b/src/new.zig\n" ++
        "@@ -1,2 +1,2 @@\n const a = 1;\n-const b = 2;\n+const b = 3;\n";
    const found = try git_files(state.allocator(), patch);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expect(!found.truncated);
    try std.testing.expectEqualStrings("src/new.zig", found.files[0].path);
    try std.testing.expectEqualStrings("src/old.zig", found.files[0].old_path);
    try std.testing.expectEqual(wire.VcsFileStatus.renamed, found.files[0].status);
    try std.testing.expectEqual(1, found.files[0].add);
    try std.testing.expectEqual(1, found.files[0].del);
    try std.testing.expectEqualStrings(patch, found.files[0].patch);
}

test "diff: git pure rename with no hunks is listed" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const patch = "diff --git a/a.txt b/b.txt\n" ++
        "similarity index 100%\nrename from a.txt\nrename to b.txt\n";
    const found = try git_files(state.allocator(), patch);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("b.txt", found.files[0].path);
    try std.testing.expectEqualStrings("a.txt", found.files[0].old_path);
    try std.testing.expectEqual(wire.VcsFileStatus.renamed, found.files[0].status);
    try std.testing.expectEqual(0, found.files[0].add);
    try std.testing.expectEqual(0, found.files[0].del);
}

test "diff: git copy takes the new path and keeps the source as the old path" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const patch = "diff --git a/a.zig b/c.zig\n" ++
        "similarity index 90%\ncopy from a.zig\ncopy to c.zig\n" ++
        "index 1111111..2222222 100644\n--- a/a.zig\n+++ b/c.zig\n@@ -1 +1 @@\n-x\n+y\n";
    const found = try git_files(state.allocator(), patch);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("c.zig", found.files[0].path);
    try std.testing.expectEqualStrings("a.zig", found.files[0].old_path);
    try std.testing.expectEqual(wire.VcsFileStatus.added, found.files[0].status);
    try std.testing.expectEqual(1, found.files[0].add);
    try std.testing.expectEqual(1, found.files[0].del);
}

test "diff: git rename whose names contain spaces" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const patch = "diff --git a/my dir/old name.zig b/my dir/new b/name.zig\n" ++
        "similarity index 90%\nrename from my dir/old name.zig\n" ++
        "rename to my dir/new b/name.zig\nindex 1111111..2222222 100644\n" ++
        "--- a/my dir/old name.zig\t\n+++ b/my dir/new b/name.zig\t\n@@ -1 +1 @@\n-x\n+y\n";
    const found = try git_files(state.allocator(), patch);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("my dir/new b/name.zig", found.files[0].path);
    try std.testing.expectEqualStrings("my dir/old name.zig", found.files[0].old_path);
    try std.testing.expectEqual(wire.VcsFileStatus.renamed, found.files[0].status);
}

test "diff: git rename among normal files lists every file with its counts" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const modified = "diff --git a/one.zig b/one.zig\nindex 1..2 100644\n" ++
        "--- a/one.zig\n+++ b/one.zig\n@@ -1,2 +1,3 @@\n-a\n+b\n+c\n d\n";
    const renamed = "diff --git a/old.zig b/new.zig\nsimilarity index 75%\n" ++
        "rename from old.zig\nrename to new.zig\nindex 3..4 100644\n" ++
        "--- a/old.zig\n+++ b/new.zig\n@@ -1,2 +1 @@\n-x\n-y\n+z\n";
    const deleted = "diff --git a/gone.zig b/gone.zig\ndeleted file mode 100644\n" ++
        "index 5..0\n--- a/gone.zig\n+++ /dev/null\n@@ -1 +0,0 @@\n-q\n";
    const added = "diff --git a/new file.txt b/new file.txt\nnew file mode 100644\n" ++
        "--- /dev/null\n+++ b/new file.txt\n@@ -0,0 +1 @@\n+w\n";
    const found = try git_files(state.allocator(), modified ++ renamed ++ deleted ++ added);
    try std.testing.expectEqual(4, found.files.len);
    try std.testing.expect(!found.truncated);
    const paths = [_][]const u8{ "one.zig", "new.zig", "gone.zig", "new file.txt" };
    const adds = [_]u32{ 2, 1, 0, 1 };
    const dels = [_]u32{ 1, 2, 1, 0 };
    const statuses = [_]wire.VcsFileStatus{ .modified, .renamed, .deleted, .added };
    for (found.files, paths, adds, dels, statuses) |file, path, add, del, status| {
        try std.testing.expectEqualStrings(path, file.path);
        try std.testing.expectEqual(add, file.add);
        try std.testing.expectEqual(del, file.del);
        try std.testing.expectEqual(status, file.status);
    }
    try std.testing.expectEqualStrings(renamed, found.files[1].patch);
}

test "diff: git bad file header skips that file, keeps the rest and marks truncated" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const good = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n";
    const found = try git_files(state.allocator(), "diff --git ?\n@@ -1 +1 @@\n+no\n" ++ good);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expect(found.truncated);
    try std.testing.expectEqualStrings("x", found.files[0].path);
    try std.testing.expectEqual(1, found.files[0].add);
}

test "diff: git over-size patch keeps the whole files that fit and marks truncated" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const first = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-a\n+b\n";
    const second = "diff --git a/big b/big\n--- a/big\n+++ b/big\n@@ -0,0 +1 @@\n";
    const line = "+0123456789abcdef\n";
    const count = wire.MESSAGE_BYTES_MAX / line.len + 1;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, first ++ second);
    for (0..count) |_| try text.appendSlice(arena, line);
    try std.testing.expect(text.items.len > wire.MESSAGE_BYTES_MAX);
    const found = try git_files(arena, text.items);
    try std.testing.expect(found.truncated);
    try std.testing.expectEqual(1, found.files.len);
    try std.testing.expectEqualStrings("a", found.files[0].path);
    try std.testing.expectEqualStrings(first, found.files[0].patch);

    // One file over the limit keeps its whole lines.
    const one = try git_files(arena, text.items[first.len..]);
    try std.testing.expect(one.truncated);
    try std.testing.expectEqual(1, one.files.len);
    try std.testing.expectEqualStrings("big", one.files[0].path);
    try std.testing.expect(one.files[0].patch.len <= wire.MESSAGE_BYTES_MAX);
    try std.testing.expect(std.mem.endsWith(u8, one.files[0].patch, "\n"));
}
