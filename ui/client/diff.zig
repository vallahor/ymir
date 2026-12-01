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
};

pub const DiffFiles = struct {
    files: []const FileInput,
    truncated: bool = false,
};

pub const Error = std.mem.Allocator.Error || error{ BadPatch, TooManyFiles };

/// Git emits a/ and b/ with the same path because the server disables rename detection.
/// Split at their midpoint: either name may itself contain spaces or the text " b/".
fn path_of(names: []const u8) error{BadPatch}![]const u8 {
    const half = names.len / 2;
    if (half < 3 or names.len % 2 == 0 or names[half] != ' ') return error.BadPatch;
    const a = names[0..half];
    const b = names[half + 1 ..];
    const quoted = a[0] == '"';
    const i: usize = @intFromBool(quoted);
    if (quoted and (b[0] != '"' or a[half - 1] != '"')) return error.BadPatch;
    if (a[i] != 'a' or b[i] != 'b' or a[i + 1] != '/' or
        !std.mem.eql(u8, a[i + 1 ..], b[i + 1 ..])) return error.BadPatch;
    // Keep Git's escaped spelling of control bytes in display paths.
    if (half - i <= i + 2) return error.BadPatch;
    return a[i + 2 .. half - i];
}

pub fn files(arena: std.mem.Allocator, patch: []const u8, limit: usize) Error![]const FileInput {
    if (patch.len > wire.MESSAGE_BYTES_MAX) return error.BadPatch;
    var result: std.ArrayList(FileInput) = .empty;
    var offset: usize = 0;
    var start: usize = 0;
    var hunk = false;
    while (offset < patch.len) {
        const end = std.mem.findScalarPos(u8, patch, offset, '\n') orelse patch.len;
        const line = patch[offset..end];
        const prefix = "diff --git ";
        if (std.mem.startsWith(u8, line, prefix)) {
            if (result.items.len == limit) return error.TooManyFiles;
            if (result.items.len != 0) {
                result.items[result.items.len - 1].patch = patch[start..offset];
            }
            start = offset;
            hunk = false;
            try result.append(arena, .{ .path = try path_of(line[prefix.len..]) });
        } else if (result.items.len == 0) {
            return error.BadPatch;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            hunk = true;
        } else if (hunk and line.len > 0) {
            const file = &result.items[result.items.len - 1];
            switch (line[0]) {
                '+' => file.add += 1,
                '-' => file.del += 1,
                else => {},
            }
        }
        offset = end + 1;
    }
    if (result.items.len > 0) result.items[result.items.len - 1].patch = patch[start..];
    return result.items;
}

/// Parse `result.diff` and enrich each file with S8 `result.files` metadata (`status`,
/// `is_test`, `old_path`, `added`, `deleted`). Files reported in `result.files` whose patches
/// were omitted (e.g. binary or size-truncated) are still included and mark `truncated`.
pub fn files_from_result(
    arena: std.mem.Allocator,
    result: wire.VcsDiffResult,
    limit: usize,
) Error!DiffFiles {
    const parsed = try files(arena, result.diff, limit);
    if (result.files.len == 0) return .{ .files = parsed, .truncated = false };
    var out: std.ArrayList(FileInput) = .empty;
    try out.ensureTotalCapacity(arena, @min(@max(parsed.len, result.files.len), limit));
    var truncated = false;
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
    return .{ .files = out.items, .truncated = truncated };
}

// Match the diff store's input limits. The store also bounds decoded rows and display bytes.
const FILES_MAX = 256;
const PATCH_BYTES_MAX = 256 << 10;
const PARTS_MAX = 2048;
const SPANS_MAX = 4096;
const ROLE_COUNT = @typeInfo(wire.HighlightRole).@"enum".field_names.len;

/// The valid spans of `raw` over a text of `patch_len` bytes: sorted, apart, inside the text,
/// with a known role; at most SPANS_MAX.
pub fn decode_diff_spans(
    arena: std.mem.Allocator,
    raw: []const wire.HighlightSpan,
    patch_len: usize,
) std.mem.Allocator.Error![]const timeline.CodeSpan {
    var list: std.ArrayList(timeline.CodeSpan) = .empty;
    try list.ensureTotalCapacity(arena, @min(raw.len, SPANS_MAX));
    var end: u32 = 0;
    for (raw) |triple| {
        if (list.items.len >= SPANS_MAX) break;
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
/// `TooManyFiles` means the file limit was exceeded; `BadPatch` means a patch budget was exceeded.
pub fn recorded_files(
    arena: std.mem.Allocator,
    source: *const timeline.Timeline,
    root: []const u8,
    limit: usize,
) Error![]const FileInput {
    return recorded_turn_files(arena, source, root, limit, "");
}

/// `recorded_files` of the rows of one turn; an empty `turn` takes every row.
pub fn recorded_turn_files(
    arena: std.mem.Allocator,
    source: *const timeline.Timeline,
    root: []const u8,
    limit: usize,
    turn: []const u8,
) Error![]const FileInput {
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
    const Counts = struct { add: u32 = 0, del: u32 = 0 };
    const Range = struct { start: u32, end: u32 };

    arena: std.mem.Allocator,
    root: []const u8,
    limit: usize,
    paths: std.array_hash_map.String(u32) = .empty,
    counts: std.ArrayList(Counts) = .empty,
    parts: std.ArrayList(Part) = .empty,
    scripts: std.AutoHashMapUnmanaged(timeline.RowIndex, Range) = .empty,
    bytes_left: usize = PATCH_BYTES_MAX,
    spans_left: usize = SPANS_MAX,

    fn add(records: *Recorded, path: []const u8, patch: Patch) Error!void {
        if (patch.text.len > records.bytes_left or patch.spans.len > records.spans_left or
            records.parts.items.len == PARTS_MAX) return error.BadPatch;
        const entry = try records.paths.getOrPut(records.arena, path);
        if (!entry.found_existing) {
            if (records.counts.items.len == records.limit) return error.TooManyFiles;
            entry.value_ptr.* = @intCast(records.counts.items.len);
            try records.counts.append(records.arena, .{});
        }
        records.bytes_left -= patch.text.len;
        records.spans_left -= patch.spans.len;
        const file = entry.value_ptr.*;
        const stats = patch_stats(patch.text);
        records.counts.items[file].add += stats.add;
        records.counts.items[file].del += stats.del;
        try records.parts.append(records.arena, .{
            .file = file,
            .line = stats.line,
            .patch = patch,
        });
    }

    fn script(records: *Recorded, row: timeline.RowView) Error!void {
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
    ) Error!void {
        if (path.len == 0 or start == end) return;
        while (spans.len != 0 and @as(usize, spans.*[0].start) + spans.*[0].len <= start) {
            spans.* = spans.*[1..];
        }
        var local: std.ArrayList(timeline.CodeSpan) = .empty;
        for (spans.*) |span| {
            if (span.start >= end) break;
            if (local.items.len == records.spans_left) return error.BadPatch;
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

    fn finish(records: *Recorded) Error![]const FileInput {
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
        return result;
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
    const found = try files(state.allocator(), one ++ two, 2);
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqualStrings("one b/two", found[0].path);
    try std.testing.expectEqualStrings(one, found[0].patch);
    try std.testing.expectEqualStrings(two, found[1].patch);
    try std.testing.expectEqual(1, found[0].add);
    try std.testing.expectEqual(1, found[0].del);
    try std.testing.expectError(error.TooManyFiles, files(state.allocator(), one ++ two, 1));
    try std.testing.expectError(error.BadPatch, files(state.allocator(), "diff --git ?", 1));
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

    const result = try recorded_files(arena, &source, "/work", 3);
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
    try testing.expectError(error.TooManyFiles, recorded_files(arena, &source, "/work", 2));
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
    try testing.expectEqual(1, one.len);
    try testing.expectEqualStrings("z", one[0].path);
    const all = try recorded_turn_files(arena, &source, "/work", 8, "");
    try testing.expectEqual(2, all.len);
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
