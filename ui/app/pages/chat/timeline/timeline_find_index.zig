//! Match visible text. Hits keep source offsets, not slices into a streaming timeline.
const std = @import("std");
const model = @import("ymir_client").timeline;
const markdown = @import("titan").markdown;
const view = @import("timeline_view.zig");
const PathCache = @import("../../../state/PathCache.zig");

pub const QUERY_BYTES_MAX = 256;
pub const HITS_MAX = 256;
pub const HitIndex = enum(u32) { first = 0, _ };
pub const Hit = struct { row: model.RowIndex, start: u32, end: u32 };
comptime {
    std.debug.assert(@sizeOf(Hit) == 12);
}

pub const Index = struct {
    hits: [HITS_MAX]Hit = undefined,
    count: u32 = 0,
    capped: bool = false,
    current: HitIndex = .first,
    revision: ?u32 = null,
    case_sensitive: bool = false,
    /// The path cache generation of the hits: a new one finds again, because a path span
    /// draws as a file chip only when its file exists.
    paths_generation: u32 = 0,
    pub fn selected(index: *const Index) ?Hit {
        return if (index.count > 0) index.hits[@backingInt(index.current)] else null;
    }

    pub fn step(index: *Index, distance: i32) void {
        if (index.count == 0) return;
        const next = @as(i64, @backingInt(index.current)) + distance;
        index.current = @fromBackingInt(@as(u32, @intCast(@mod(next, index.count))));
    }

    /// Finds `query` in the text as drawn; `paths` decides which path spans are file chips
    /// (null: every path span is a file chip, as the timeline draws them).
    pub fn sync(
        index: *Index,
        timeline: *const model.Timeline,
        query: []const u8,
        paths: ?*const PathCache,
    ) bool {
        const generation = if (paths) |cache| cache.generation else 0;
        if (index.paths_generation != generation) {
            index.paths_generation = generation;
            index.revision = null;
        }
        if (index.revision == timeline.revision) return false;
        const old = index.selected();
        var first: u32 = 0;
        if (index.revision) |since| {
            if (timeline.changes_since(since)) |log| {
                first = timeline.row_count();
                var changes = log;
                while (changes.next()) |row| first = @min(first, row);
            }
        }
        index.revision = timeline.revision;
        // If the retained prefix is already full we must still distinguish exactly full
        // from truncated. Restart at the final retained row in that case.
        if (index.count == HITS_MAX) first = @min(first, index.hits[HITS_MAX - 1].row.get().?);
        while (index.count > 0 and index.hits[index.count - 1].row.get().? >= first) {
            index.count -= 1;
        }
        index.capped = false;
        if (query.len != 0) {
            var scan: Scan = .init(query, paths, index.case_sensitive);
            for (first..timeline.row_count()) |i| {
                scan.row(index, timeline.row(@intCast(i)));
                if (index.capped) break;
            }
        }
        index.current = @fromBackingInt(@min(@backingInt(index.current), index.count -| 1));
        return !std.meta.eql(old, index.selected());
    }
};

fn fold(bytes: []const u8, i: usize) u8 {
    const b = bytes[i];
    if (i > 0 and bytes[i - 1] == 0xc3 and b >= 0x80 and b <= 0x9e and b != 0x97) {
        return b + 0x20;
    }
    return std.ascii.toLower(b);
}

// Prefix fallback lets a match span multiple inline text runs without making a plain-text
// copy of the message. A ring maps the last query-length displayed bytes to source bytes.
const Scan = struct {
    query: [QUERY_BYTES_MAX]u8 = undefined,
    prefix: [QUERY_BYTES_MAX]u32 = undefined,
    positions: [QUERY_BYTES_MAX]u32 = undefined,
    len: u32,
    paths: ?*const PathCache,
    case_sensitive: bool = false,
    matched: u32 = 0,
    write: u32 = 0,

    fn init(query: []const u8, paths: ?*const PathCache, case_sensitive: bool) Scan {
        std.debug.assert(query.len > 0 and query.len <= QUERY_BYTES_MAX);
        var scan: Scan = .{
            .len = @intCast(query.len),
            .paths = paths,
            .case_sensitive = case_sensitive,
        };
        var prefix: u32 = 0;
        for (0..query.len) |i| {
            const b = if (case_sensitive) query[i] else fold(query, i);
            scan.query[i] = b;
            if (i > 0) {
                while (prefix > 0 and b != scan.query[prefix]) prefix = scan.prefix[prefix - 1];
                if (b == scan.query[prefix]) prefix += 1;
            }
            scan.prefix[i] = prefix;
        }
        return scan;
    }
    fn row(scan: *Scan, index: *Index, item: model.RowView) void {
        const is_md = switch (item.kind) {
            .agent_message => true,
            .user_message, .tool_call, .command => false,
            else => return,
        };
        var lines: markdown.Lines = .init(item.body, is_md);
        while (lines.next()) |line| {
            scan.matched = 0;
            const part = lines.bytes(line);
            switch (line.kind) {
                .rule, .fence => {},
                .code => scan.feed(index, item, part),
                .heading => scan.feed(index, item, markdown.heading_of(part).?.content),
                .list => scan.inline_text(index, item, markdown.list_item_of(part).?.content),
                .quote => scan.inline_text(index, item, part[2..]),
                .table_head, .table_body => {
                    const cells = markdown.table_cells(part);
                    for (cells.values[0..cells.count]) |cell| {
                        scan.matched = 0;
                        if (line.kind == .table_head) {
                            scan.feed(index, item, cell);
                        } else scan.inline_text(index, item, cell);
                        if (index.capped) return;
                    }
                },
                .text => if (is_md) {
                    scan.inline_text(index, item, part);
                } else scan.feed(index, item, part),
            }
            if (index.capped) return;
        }
    }

    fn inline_text(scan: *Scan, index: *Index, item: model.RowView, part: []const u8) void {
        var spans: markdown.Inline = .init(part);
        for (1..view.INLINE_SPANS_MAX) |_| {
            const span = spans.next() orelse return;
            const bytes = spans.bytes(span);
            // The same rule as the drawn line: a file chip shows the base name only.
            const chip = span.kind == .path and view.file_known(scan.paths, bytes);
            const shown = if (chip) std.fs.path.basenamePosix(bytes) else bytes;
            scan.feed(index, item, shown);
            if (index.capped) return;
        }
        scan.feed(index, item, part[spans.position..]);
    }

    fn feed(scan: *Scan, index: *Index, item: model.RowView, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const base: u32 = @intCast(bytes.ptr - item.body.ptr);
        for (0..bytes.len) |i| {
            const pos = base + @as(u32, @intCast(i));
            const b = if (scan.case_sensitive) bytes[i] else fold(bytes, i);
            scan.positions[scan.write] = pos;
            scan.write = (scan.write + 1) % scan.len;
            while (scan.matched > 0 and b != scan.query[scan.matched]) {
                scan.matched = scan.prefix[scan.matched - 1];
            }
            if (b == scan.query[scan.matched]) scan.matched += 1;
            if (scan.matched != scan.len) continue;
            if (index.count == HITS_MAX) {
                index.capped = true;
                return;
            }
            index.hits[index.count] = .{
                .row = .of(item.index),
                .start = scan.positions[scan.write],
                .end = pos + 1,
            };
            index.count += 1;
            scan.matched = 0;
        }
    }
};
