//! Markdown blocks and inline spans in timeline replies. Block lines keep offsets into the
//! original source. Unclosed fences run to the end; unmatched inline marks stay visible.

const std = @import("std");

const assert = std.debug.assert;
const Fence = @import("markdown_fence").Fence;

pub const Kind = enum(u8) { text, code, fence, heading, list, rule, quote, table_head, table_body };

/// A line of the text, without its line end.
pub const Line = struct {
    kind: Kind,
    start: u32,
    len: u32,
};

/// The lines of a text, one per `next` call; with `markdown` off every line is `.text`.
pub const Lines = struct {
    text: []const u8,
    markdown: bool = true,
    position: u32 = 0,
    in_code: bool = false,
    /// The fence that opened the last code block.
    fence: ?Fence = null,
    table_columns: u8 = 0,
    table_aligns: [TABLE_COLUMNS_MAX]TableAlign = @splat(.left),

    pub fn init(text: []const u8, markdown: bool) Lines {
        std.debug.assert(text.len <= std.math.maxInt(u32));
        return .{ .text = text, .markdown = markdown };
    }

    pub fn next(lines: *Lines) ?Line {
        if (lines.position >= lines.text.len) return null;
        const rest = lines.text[lines.position..];
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var len = end;
        if (len > 0 and rest[len - 1] == '\r') len -= 1;
        const start = lines.position;
        lines.position += @intCast(@min(end + 1, rest.len));
        const line_bytes = rest[0..len];
        var kind: Kind = .text;
        if (lines.markdown) {
            if (!lines.in_code) {
                if (lines.table_columns > 0) {
                    const trimmed = std.mem.trim(u8, line_bytes, " \t\r");
                    if (trimmed.len > 0 and
                        !is_table_interrupter(line_bytes) and
                        scan_table_pipes(trimmed).has_pipe)
                    {
                        return .{ .kind = .table_body, .start = start, .len = @intCast(len) };
                    }
                    lines.table_columns = 0;
                    lines.table_aligns = @splat(.left);
                }
                if (!is_table_interrupter(line_bytes)) {
                    const cells = table_cells(line_bytes);
                    if (cells.count > 0) {
                        const tail = lines.text[lines.position..];
                        const sep_len = std.mem.findScalar(u8, tail, '\n') orelse tail.len;
                        const sep = parse_table_rule(tail[0..sep_len]);
                        if (sep.count == cells.count) {
                            lines.table_columns = cells.count;
                            lines.table_aligns = sep.aligns;
                            lines.position += @intCast(@min(sep_len + 1, tail.len));
                            return .{ .kind = .table_head, .start = start, .len = @intCast(len) };
                        }
                    }
                }
            }
            if (lines.in_code) {
                lines.in_code = !lines.fence.?.closed_by(line_bytes);
                kind = if (lines.in_code) .code else .fence;
            } else if (Fence.of(line_bytes)) |fence| {
                kind = .fence;
                lines.in_code = true;
                lines.fence = fence;
            } else if (heading_of(line_bytes) != null) {
                kind = .heading;
            } else if (is_rule(line_bytes)) {
                kind = .rule;
            } else if (list_item_of(line_bytes) != null) {
                kind = .list;
            } else if (std.mem.startsWith(u8, line_bytes, "> ")) {
                kind = .quote;
            }
        }
        return .{ .kind = kind, .start = start, .len = @intCast(len) };
    }

    /// Probe from just after an opening fence. The real iterator stays at the source.
    pub fn closed_fence(lines: Lines, line_limit: u32) ?ClosedFence {
        assert(lines.in_code);
        var scan = lines;
        var end = scan.position;
        for (0..line_limit) |_| {
            const line = scan.next() orelse return null;
            if (!scan.in_code) return .{ .end = end, .after = scan };
            end = line.start + line.len;
        }
        return null;
    }

    pub const ClosedFence = struct { end: u32, after: Lines };

    pub fn bytes(lines: *const Lines, line: Line) []const u8 {
        return lines.text[line.start..][0..line.len];
    }
};

fn is_blockquote_line(line: []const u8) bool {
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    return index < line.len and line[index] == '>';
}

fn is_table_interrupter(line: []const u8) bool {
    return Fence.of(line) != null or
        heading_of(line) != null or
        is_rule(line) or
        list_item_of(line) != null or
        is_blockquote_line(line);
}

fn is_rule(line: []const u8) bool {
    const marks = std.mem.trimStart(u8, line, " \t");
    if (marks.len < 3) return false;
    switch (marks[0]) {
        '-', '_', '*' => {},
        else => return false,
    }
    var count: u32 = 0;
    for (marks) |byte| {
        if (byte == marks[0]) {
            count += 1;
        } else if (byte != ' ' and byte != '\t') return false;
    }
    return count >= 3;
}

pub const Heading = struct {
    /// 1 to 6: the count of `#`.
    level: u8,
    /// The text after the marks and the space.
    content: []const u8,
};

/// A heading line: at most three spaces, one to six `#`, then a space or the line end.
pub fn heading_of(line: []const u8) ?Heading {
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    const marks_start = index;
    while (index < line.len and line[index] == '#' and index - marks_start < 7) index += 1;
    const level = index - marks_start;
    if (level == 0 or level > 6) return null;
    if (index == line.len) return .{ .level = @intCast(level), .content = line[index..] };
    if (line[index] != ' ') return null;
    return .{ .level = @intCast(level), .content = std.mem.trim(u8, line[index + 1 ..], " #") };
}

pub const Task = enum { none, open, done };

pub const ListItem = struct {
    task: Task,
    /// The spaces before the marker.
    indent: []const u8,
    /// `-`, `*`, `+`, or a number with `.` or `)`.
    marker: []const u8,
    content: []const u8,

    pub fn ordered(item: ListItem) bool {
        return std.ascii.isDigit(item.marker[0]);
    }
};

/// The digits of an ordered marker; more is a number, not a list.
const LIST_NUMBER_DIGITS_MAX = 9;

/// A list item line: spaces, a marker, then a space.
pub fn list_item_of(line: []const u8) ?ListItem {
    var index: usize = 0;
    while (index < line.len and line[index] == ' ') index += 1;
    const indent = line[0..index];
    if (index >= line.len) return null;
    const marker_start = index;
    switch (line[index]) {
        '-', '*', '+' => index += 1,
        '0'...'9' => {
            while (index < line.len and std.ascii.isDigit(line[index])) : (index += 1) {
                if (index - marker_start == LIST_NUMBER_DIGITS_MAX) return null;
            }
            if (index >= line.len) return null;
            if (line[index] != '.' and line[index] != ')') return null;
            index += 1;
        },
        else => return null,
    }
    if (index >= line.len or line[index] != ' ') return null;
    const tail = line[index + 1 ..];
    const task: Task = if (tail.len >= 3 and tail[0] == '[' and tail[2] == ']' and
        (tail.len == 3 or std.ascii.isWhitespace(tail[3]))) switch (tail[1]) {
        ' ' => .open,
        'x', 'X' => .done,
        else => .none,
    } else .none;
    return .{
        .task = task,
        .indent = indent,
        .marker = line[marker_start..index],
        .content = if (task == .none) tail else std.mem.trimStart(u8, tail[3..], " \t"),
    };
}

pub const TABLE_COLUMNS_MAX = 16;

pub const TableAlign = enum(u8) { left, center, right };

pub const TableRule = struct {
    aligns: [TABLE_COLUMNS_MAX]TableAlign = @splat(.left),
    count: u8 = 0,
};

pub const TableCells = struct {
    values: [TABLE_COLUMNS_MAX][]const u8 = undefined,
    count: u8 = 0,
};

/// Parses a GFM table delimiter row (`:---`, `:---:`, `---:`, `---`), returning column count
/// and per-column alignments. Returns `count = 0` when the line is not a valid delimiter row.
pub fn parse_table_rule(bytes: []const u8) TableRule {
    const cells = table_cells(bytes);
    if (cells.count == 0) return .{};
    var rule: TableRule = .{ .count = cells.count };
    for (cells.values[0..cells.count], 0..) |cell, idx| {
        if (cell.len == 0) return .{};
        const left = cell[0] == ':';
        const right = cell.len > 1 and cell[cell.len - 1] == ':';
        const start: usize = if (left) 1 else 0;
        const end: usize = if (right) cell.len - 1 else cell.len;
        if (start >= end) return .{};
        for (cell[start..end]) |byte| {
            if (byte != '-') return .{};
        }
        rule.aligns[idx] = if (left and right)
            .center
        else if (right)
            .right
        else
            .left;
    }
    return rule;
}

/// Returns whether `bytes[index]` is preceded by an odd number of backslashes.
fn is_escaped(bytes: []const u8, index: usize) bool {
    assert(index < bytes.len);
    var slashes: usize = 0;
    var at = index;
    while (at > 0 and bytes[at - 1] == '\\') {
        slashes += 1;
        at -= 1;
    }
    return slashes % 2 == 1;
}

/// Returns the index after the first maximal run of exactly `ticks` backticks at or after `start`.
fn find_closing_backticks(bytes: []const u8, start: usize, ticks: usize) ?usize {
    assert(ticks > 0);
    var i = start;
    while (i < bytes.len) {
        if (bytes[i] != '`') {
            i += 1;
            continue;
        }
        const run_start = i;
        while (i < bytes.len and bytes[i] == '`') i += 1;
        if (i - run_start == ticks) return i;
    }
    return null;
}

/// Yields contiguous slices of `text` with escaped table pipes (`\|`) unescaped to `|`,
/// keeping every slice pointing directly into `text`.
pub const UnescapedPipeSlices = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(it: *UnescapedPipeSlices) ?[]const u8 {
        while (it.pos < it.text.len) {
            const start = it.pos;
            if (it.text[start] == '\\' and start + 1 < it.text.len and
                it.text[start + 1] == '|' and is_escaped(it.text, start + 1))
            {
                it.pos = start + 1;
                continue;
            }
            var i = start + 1;
            while (i < it.text.len) : (i += 1) {
                if (it.text[i] == '|' and is_escaped(it.text, i)) {
                    it.pos = i;
                    return it.text[start .. i - 1];
                }
            }
            it.pos = it.text.len;
            return it.text[start..];
        }
        return null;
    }
};

const PipeScan = struct {
    has_pipe: bool = false,
    trailing_pipe: bool = false,
};

/// Scans `row` for unescaped `|` characters outside inline code spans.
fn scan_table_pipes(row: []const u8) PipeScan {
    var has_pipe = false;
    var last_pipe: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == '`' and !is_escaped(row, i)) {
            var ticks: usize = 0;
            while (i + ticks < row.len and row[i + ticks] == '`') ticks += 1;
            i = find_closing_backticks(row, i + ticks, ticks) orelse (i + ticks);
            continue;
        }
        if (row[i] == '|' and !is_escaped(row, i)) {
            has_pipe = true;
            last_pipe = i;
        }
        i += 1;
    }
    return .{
        .has_pipe = has_pipe,
        .trailing_pipe = has_pipe and row.len > 0 and last_pipe == row.len - 1,
    };
}

fn parse_table_cells(bytes: []const u8, limit: u8, reject_overflow: bool) TableCells {
    const row = std.mem.trim(u8, bytes, " \t\r");
    if (row.len < 2 or limit == 0) return .{};
    const scan = scan_table_pipes(row);
    if (!scan.has_pipe) return .{};
    const start: usize = if (row[0] == '|') 1 else 0;
    const end: usize = if (scan.trailing_pipe and row.len - 1 >= start) row.len - 1 else row.len;
    const inner = row[start..end];
    var cells: TableCells = .{};
    var cell_start: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] == '`' and !is_escaped(inner, i)) {
            var ticks: usize = 0;
            while (i + ticks < inner.len and inner[i + ticks] == '`') ticks += 1;
            i = find_closing_backticks(inner, i + ticks, ticks) orelse (i + ticks);
            continue;
        }
        if (inner[i] == '|' and !is_escaped(inner, i)) {
            if (cells.count == limit) return if (reject_overflow) .{} else cells;
            cells.values[cells.count] = std.mem.trim(u8, inner[cell_start..i], " \t");
            cells.count += 1;
            i += 1;
            cell_start = i;
            continue;
        }
        i += 1;
    }
    if (cells.count == limit) return if (reject_overflow) .{} else cells;
    cells.values[cells.count] = std.mem.trim(u8, inner[cell_start..], " \t");
    cells.count += 1;
    return cells;
}

/// Parses GFM pipe table cells with optional leading and trailing pipes. Requires at least one
/// unescaped non-code `|`. A row with more columns than the display limit stays ordinary text.
pub fn table_cells(bytes: []const u8) TableCells {
    return parse_table_cells(bytes, TABLE_COLUMNS_MAX, true);
}

/// Parses a table row normalized to `columns` cells: pads missing cells with `""` and drops
/// excess cells beyond `columns`.
pub fn table_cells_for(bytes: []const u8, columns: u8) TableCells {
    assert(columns <= TABLE_COLUMNS_MAX);
    if (columns == 0) return .{};
    var cells = parse_table_cells(bytes, columns, false);
    while (cells.count < columns) {
        cells.values[cells.count] = "";
        cells.count += 1;
    }
    return cells;
}

/// The source of the table whose header line starts at `start`: from the header to the end of
/// its last row, with the rule line. Empty when no table starts there.
pub fn table_source(source: []const u8, start: u32) []const u8 {
    assert(start <= source.len);
    var lines: Lines = .init(source[start..], true);
    const head = lines.next() orelse return "";
    if (head.kind != .table_head) return "";
    // The rule line goes with the header: the header ends after it.
    var end = std.mem.trimEnd(u8, source[start..][0..lines.position], "\r\n").len;
    while (lines.next()) |line| {
        if (line.kind != .table_body) break;
        end = line.start + line.len;
    }
    return source[start..][0..end];
}

/// The table of `source` (its header first) as CSV (RFC 4180): one record per row with CRLF
/// between the records, the cells as drawn without their inline marks. A field with a comma,
/// a quote, CR or LF is in quotes, with each quote doubled. The rule line is not a record.
pub fn write_table_csv(source: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    var lines: Lines = .init(source, true);
    var records: u32 = 0;
    var cols: u8 = 0;
    while (lines.next()) |line| {
        if (line.kind != .table_head and line.kind != .table_body) break;
        if (records > 0) try out.writeAll("\r\n");
        records += 1;
        const cells = if (line.kind == .table_head) blk: {
            const head = table_cells(lines.bytes(line));
            cols = head.count;
            break :blk head;
        } else table_cells_for(lines.bytes(line), cols);
        for (cells.values[0..cells.count], 0..) |cell, index| {
            if (index > 0) try out.writeByte(',');
            try write_csv_field(cell, out);
        }
    }
}

fn write_csv_field(cell: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    var quoted = false;
    var scan: Inline = .init(cell);
    while (scan.next()) |span| {
        if (std.mem.findAny(u8, cell[span.start..][0..span.len], ",\"\r\n") != null) quoted = true;
    }
    if (quoted) try out.writeByte('"');
    var parts: Inline = .init(cell);
    while (parts.next()) |span| {
        var pieces: UnescapedPipeSlices = .{ .text = cell[span.start..][0..span.len] };
        while (pieces.next()) |text| {
            if (!quoted) {
                try out.writeAll(text);
                continue;
            }
            for (text) |byte| {
                if (byte == '"') try out.writeByte('"');
                try out.writeByte(byte);
            }
        }
    }
    if (quoted) try out.writeByte('"');
}

test "markdown: a table as CSV quotes a comma, doubles a quote and drops the inline marks" {
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try write_table_csv(
        "| a | b, c |\n|---|---|\n| say \"hi\" | `x.zig` and **bold** |\nafter",
        &out,
    );
    try std.testing.expectEqualStrings(
        "a,\"b, c\"\r\n\"say \"\"hi\"\"\",x.zig and bold",
        out.buffered(),
    );
}

test "markdown: the table source runs from its header to its last row, with the rule" {
    const text = "intro\n| a | b |\n|---|---|\n| c | d |\r\n| e | f |\nafter";
    try std.testing.expectEqualStrings(
        "| a | b |\n|---|---|\n| c | d |\r\n| e | f |",
        table_source(text, 6),
    );
    try std.testing.expectEqualStrings("| a |\n|---|", table_source("| a |\n|---|\n", 0));
    try std.testing.expectEqualStrings("", table_source(text, 0));
}

/// An absolute ASCII web URL. Refuse ambiguous authorities and characters that a browser
/// would fix up. Never truncate a target to fit the platform request.
pub const WebUrl = struct {
    pub const BYTES_MAX = 2048;
    bytes: []const u8,

    pub fn parse(bytes: []const u8) ?WebUrl {
        if (bytes.len > BYTES_MAX) return null;
        const scheme, const rest = std.mem.cut(u8, bytes, "://") orelse return null;
        if (!std.ascii.eqlIgnoreCase(scheme, "http") and
            !std.ascii.eqlIgnoreCase(scheme, "https")) return null;
        const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
        const authority = rest[0..end];
        if (authority.len == 0) return null;
        const host_end = if (authority[0] == '[') ip: {
            const close = std.mem.findScalar(u8, authority, ']') orelse return null;
            switch (std.Io.net.Ip6Address.Unresolved.parse(authority[1..close])) {
                .success => |parsed| if (parsed.interface_name != null) return null,
                else => return null,
            }
            break :ip close + 1;
        } else dns: {
            const colon = std.mem.findScalar(u8, authority, ':') orelse authority.len;
            std.Io.net.HostName.validate(authority[0..colon]) catch return null;
            break :dns colon;
        };
        if (host_end < authority.len) {
            if (authority[host_end] != ':') return null;
            const port = authority[host_end + 1 ..];
            for (port) |c| if (!std.ascii.isDigit(c)) return null;
            _ = std.fmt.parseInt(u16, port, 10) catch return null;
        }
        var i: u32 = @intCast(end);
        while (i < rest.len) : (i += 1) switch (rest[i]) {
            'A'...'Z',
            'a'...'z',
            '0'...'9',
            '-',
            '.',
            '_',
            '~',
            '/',
            '?',
            '#',
            ':',
            '@',
            '!',
            '$',
            '&',
            '\'',
            '(',
            ')',
            '*',
            '+',
            ',',
            ';',
            '=',
            => {},
            '%' => {
                if (rest.len - i < 3) return null;
                const high = std.fmt.charToDigit(rest[i + 1], 16) catch return null;
                const low = std.fmt.charToDigit(rest[i + 2], 16) catch return null;
                const decoded = high * 16 + low;
                if (decoded < 0x20 or decoded == 0x7f) return null;
                i += 2;
            },
            else => return null,
        };
        return .{ .bytes = bytes };
    }
};

/// A project path from a chat chip or `file://` link. A `:line` or `#L<n>[-L<m>]` suffix
/// names a one-based source line (and optional end line).
pub const SourceTarget = struct {
    pub const PATH_BYTES_MAX = 1024;
    path: []const u8,
    line: ?u32 = null,
    end_line: ?u32 = null,

    pub fn is_file_url(text: []const u8) bool {
        var buf: [PATH_BYTES_MAX]u8 = undefined;
        return parse_file_url(&buf, text) != null;
    }

    pub fn parse(text: []const u8) ?SourceTarget {
        if (is_file_scheme(text)) return parse_file_url_raw(text);
        return parse_plain(text);
    }

    pub fn parse_into(buf: []u8, text: []const u8) ?SourceTarget {
        if (is_file_scheme(text)) return parse_file_url(buf, text);
        return parse_plain(text);
    }

    fn is_file_scheme(text: []const u8) bool {
        return text.len >= "file://".len and
            std.ascii.eqlIgnoreCase(text[0.."file://".len], "file://");
    }

    fn parse_plain(text: []const u8) ?SourceTarget {
        if (text.len == 0 or text.len > PATH_BYTES_MAX) return null;
        for (text) |byte| if (std.ascii.isControl(byte)) return null;
        if (std.mem.findScalar(u8, text, '#')) |hash| if (is_line_fragment(text[hash + 1 ..])) {
            const lines = parse_line_fragment(text[hash + 1 ..]) orelse return null;
            if (hash == 0) return null;
            return .{ .path = text[0..hash], .line = lines.line, .end_line = lines.end_line };
        };
        const parts = split_line(text);
        if (parts.line.len > 0 and parts.path.len > 0) {
            const first = if (std.mem.findScalar(u8, parts.line, ':')) |colon|
                parts.line[0..colon]
            else
                parts.line;
            const line = std.fmt.parseInt(u32, first, 10) catch return null;
            if (line == 0) return null;
            return .{ .path = parts.path, .line = line };
        }
        return .{ .path = text };
    }

    fn is_line_fragment(fragment: []const u8) bool {
        return fragment.len >= 2 and (fragment[0] == 'L' or fragment[0] == 'l') and
            std.ascii.isDigit(fragment[1]);
    }

    fn parse_line_fragment(fragment: []const u8) ?struct { line: ?u32, end_line: ?u32 } {
        if (fragment.len < 2) return .{ .line = null, .end_line = null };
        if (fragment[0] != 'L' and fragment[0] != 'l') return .{ .line = null, .end_line = null };
        if (!std.ascii.isDigit(fragment[1])) return .{ .line = null, .end_line = null };
        const rest = fragment[1..];
        if (std.mem.findScalar(u8, rest, '-')) |dash| {
            const start = std.fmt.parseInt(u32, rest[0..dash], 10) catch return null;
            if (start == 0) return null;
            var end_part = rest[dash + 1 ..];
            if (end_part.len > 0 and (end_part[0] == 'L' or end_part[0] == 'l')) {
                end_part = end_part[1..];
            }
            const end = std.fmt.parseInt(u32, end_part, 10) catch return null;
            if (end < start) return null;
            return .{ .line = start, .end_line = end };
        }
        const start = std.fmt.parseInt(u32, rest, 10) catch return null;
        if (start == 0) return null;
        return .{ .line = start, .end_line = null };
    }

    fn strip_file_authority(text: []const u8) ?[]const u8 {
        if (!is_file_scheme(text)) return null;
        var rest = text["file://".len..];
        if (rest.len >= "localhost/".len and
            std.ascii.eqlIgnoreCase(rest[0.."localhost/".len], "localhost/"))
        {
            rest = rest["localhost".len..];
        }
        if (!std.mem.startsWith(u8, rest, "/") or std.mem.startsWith(u8, rest, "//")) return null;
        return rest;
    }

    fn parse_file_url_raw(text: []const u8) ?SourceTarget {
        const rest = strip_file_authority(text) orelse return null;
        const hash = std.mem.findScalar(u8, rest, '#');
        const raw_path = if (hash) |h| rest[0..h] else rest;
        const fragment = if (hash) |h| rest[h + 1 ..] else "";
        if (std.mem.findScalar(u8, raw_path, '%') != null) return null;
        if (raw_path.len == 0 or raw_path.len > PATH_BYTES_MAX) return null;
        for (raw_path) |byte| if (std.ascii.isControl(byte)) return null;
        if (!std.unicode.utf8ValidateSlice(raw_path)) return null;
        const lines = parse_line_fragment(fragment) orelse return null;
        if (lines.line != null) {
            return .{ .path = raw_path, .line = lines.line, .end_line = lines.end_line };
        }
        return parse_plain(raw_path);
    }

    fn parse_file_url(buf: []u8, text: []const u8) ?SourceTarget {
        const rest = strip_file_authority(text) orelse return null;
        const hash = std.mem.findScalar(u8, rest, '#');
        const raw_path = if (hash) |h| rest[0..h] else rest;
        const fragment = if (hash) |h| rest[h + 1 ..] else "";
        const limit = @min(buf.len, PATH_BYTES_MAX);
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < raw_path.len) {
            if (out_len >= limit) return null;
            if (raw_path[i] == '%') {
                if (i + 2 >= raw_path.len) return null;
                const hi = std.fmt.charToDigit(raw_path[i + 1], 16) catch return null;
                const lo = std.fmt.charToDigit(raw_path[i + 2], 16) catch return null;
                const byte = (hi << 4) | lo;
                if (std.ascii.isControl(byte)) return null;
                buf[out_len] = byte;
                out_len += 1;
                i += 3;
            } else {
                if (std.ascii.isControl(raw_path[i])) return null;
                buf[out_len] = raw_path[i];
                out_len += 1;
                i += 1;
            }
        }
        const decoded = buf[0..out_len];
        if (decoded.len == 0 or std.mem.startsWith(u8, decoded, "//")) return null;
        if (!std.unicode.utf8ValidateSlice(decoded)) return null;
        const lines = parse_line_fragment(fragment) orelse return null;
        if (lines.line != null) {
            return .{ .path = decoded, .line = lines.line, .end_line = lines.end_line };
        }
        return parse_plain(decoded);
    }
};

/// The file extensions that make a word without a `/` a path.
const PATH_EXTENSIONS = [_][]const u8{
    "odin",  "md",  "txt",    "json",   "jsonl", "toml",       "yaml", "yml",  "ts",    "tsx",
    "js",    "jsx", "mjs",    "cjs",    "css",   "scss",       "html", "htm",  "py",    "rs",
    "go",    "c",   "h",      "cpp",    "hpp",   "cc",         "m",    "mm",   "swift", "java",
    "kt",    "rb",  "php",    "lua",    "zig",   "sh",         "zsh",  "bash", "sql",   "xml",
    "svg",   "csv", "tsv",    "log",    "env",   "ini",        "cfg",  "conf", "lock",  "mod",
    "sum",   "vue", "svelte", "pdf",    "png",   "jpg",        "jpeg", "gif",  "webp",  "diff",
    "patch", "mdx", "proto",  "gradle", "plist", "dockerfile",
};

/// The bytes of the longest path a word can be.
const LINK_PATH_BYTES_MAX = 400;

/// A link in a word of plain text: its bytes `start..end`, and whether it is a web URL (else
/// a path with its `:line[:column]`).
pub const LinkAt = struct { start: u32, end: u32, url: bool };

/// The link in the word of `text` around byte `at`: an http(s) URL anywhere in the word (no
/// trailing `.` `,` …, a `)` only when balanced), else a path with its `:line[:column]`
/// (grep's `src/a.zig:12:text` gives `src/a.zig:12`). Whether the file exists is the caller's
/// business.
pub fn link_at(text: []const u8, at: usize) ?LinkAt {
    if (at > text.len) return null;
    var start = at;
    var end = at;
    while (start > 0 and !is_space(text[start - 1])) start -= 1;
    while (end < text.len and !is_space(text[end])) end += 1;
    const word = text[start..end];
    var scheme = std.mem.find(u8, word, "https://");
    if (std.mem.find(u8, word, "http://")) |http| {
        if (scheme == null or http < scheme.?) scheme = http;
    }
    if (scheme) |k| {
        var j = k;
        while (j < word.len and std.mem.findScalar(u8, "\"'<>`", word[j]) == null) j += 1;
        j = trim_url_end(word, k, j);
        if (j - k <= "https://".len) return null; // just the scheme
        return .{ .start = @intCast(start + k), .end = @intCast(start + j), .url = true };
    }
    var path_start: usize = 0;
    var path_end = word.len;
    while (path_start < path_end and std.mem.findScalar(u8, "([{\"'<`", word[path_start]) != null) {
        path_start += 1;
    }
    while (path_end > path_start and
        std.mem.findScalar(u8, ".,;:!?)]}\"'>`", word[path_end - 1]) != null)
    {
        path_end -= 1;
    }
    var token = word[path_start..path_end];
    if (std.mem.findScalar(u8, token, ':')) |colon| {
        // The path, then up to two numbers.
        if (colon > 0) {
            var j = colon;
            for (0..2) |_| {
                if (j + 1 >= token.len or token[j] != ':') break;
                if (!std.ascii.isDigit(token[j + 1])) break;
                j += 1;
                while (j < token.len and std.ascii.isDigit(token[j])) j += 1;
            }
            token = token[0..j];
        }
    }
    if (!looks_like_path(token)) return null;
    const token_start = start + path_start;
    return .{
        .start = @intCast(token_start),
        .end = @intCast(token_start + token.len),
        .url = false,
    };
}

/// The source that a path of `link_at` opens: the path and its line; the column is not used.
pub fn link_source(token: []const u8) ?SourceTarget {
    const parts = split_line(token);
    if (parts.path.len == 0 or parts.path.len > SourceTarget.PATH_BYTES_MAX) return null;
    var target: SourceTarget = .{ .path = parts.path };
    const number = parts.line[0 .. std.mem.findScalar(u8, parts.line, ':') orelse parts.line.len];
    if (number.len == 0) return target;
    const value = std.fmt.parseInt(u32, number, 10) catch return target;
    if (value > 0) target.line = value;
    return target;
}

/// A `/` or a known extension, no spaces or shell characters, not a URL.
pub fn looks_like_path(token: []const u8) bool {
    const path = split_line(token).path;
    if (path.len < 2 or path.len > LINK_PATH_BYTES_MAX) return false;
    if (std.mem.findAny(u8, path, " \t\n<>|*?\"'`$\\") != null) return false;
    if (std.mem.find(u8, path, "://") != null or std.mem.startsWith(u8, path, "//")) return false;
    if (std.mem.trim(u8, path, "/").len == 0) return false;
    if (std.mem.findScalar(u8, path, '/') != null) return true;
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    if (dot == 0 or dot == path.len - 1) return false;
    const extension = path[dot + 1 ..];
    for (PATH_EXTENSIONS) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

/// A path and its `line[:column]` (without the first colon); no suffix: the token and "".
pub const SplitLine = struct { path: []const u8, line: []const u8 };

pub fn split_line(token: []const u8) SplitLine {
    var end = token.len;
    for (0..2) |_| { // line, column
        var i = end;
        while (i > 0 and std.ascii.isDigit(token[i - 1])) i -= 1;
        if (i == end or i == 0 or token[i - 1] != ':') break;
        end = i - 1;
    }
    if (end == token.len) return .{ .path = token, .line = "" };
    return .{ .path = token[0..end], .line = token[end + 1 ..] };
}

/// The end of the URL from `start` to `end` without its trailing punctuation and an
/// unbalanced `)`.
fn trim_url_end(text: []const u8, start: usize, end: usize) usize {
    var j = end;
    while (j > start) {
        switch (text[j - 1]) {
            '.', ',', ';', ':', '!', '?', '\'', '"', ']', '}' => j -= 1,
            ')' => {
                const opened = std.mem.count(u8, text[start..j], "(");
                const closed = std.mem.count(u8, text[start..j], ")");
                if (opened >= closed) break;
                j -= 1;
            },
            else => break,
        }
    }
    return j;
}

fn is_space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

pub const SpanKind = enum(u8) { text, code, path, bold, italic, strike, link };

/// A part of a line's text: its shown bytes and, for a link, its target.
pub const Span = struct {
    kind: SpanKind,
    start: u32,
    len: u32,
    url_start: u32 = 0,
    url_len: u32 = 0,
    bold: bool = false,
};

/// Active enclosing emphasis delimiter while streaming inner inline spans.
const Emphasis = enum(u8) {
    none,
    bold,
    italic,
    strike,

    fn span_kind(emphasis: Emphasis) SpanKind {
        return switch (emphasis) {
            .none => .text,
            .bold => .bold,
            .italic => .italic,
            .strike => .strike,
        };
    }
};

/// The ends an inline part looks ahead for.
const Closer = enum(u8) { backtick, stars, star, underscore, tildes, bracket, paren };

/// The first match of a closer at or after a search start. The searches of one line move
/// forward, so a later search that starts inside [from, at] gets `at` again and reads no byte
/// twice: a line full of open parts parses in time linear in its length.
const Found = struct {
    /// The start of the search that found `at`; maxInt(u32): no search yet.
    from: u32 = std.math.maxInt(u32),
    /// The first match at or after `from`; the text length: none.
    at: u32 = 0,
};

/// The inline parts of one line, one per `next` call. Adjacent plain parts come as one part.
/// Each call moves on at least one byte.
pub const Inline = struct {
    text: []const u8,
    position: u32 = 0,
    emphasis: Emphasis = .none,
    emphasis_end: u32 = 0,
    emphasis_close_len: u8 = 0,
    found: std.enums.EnumArray(Closer, Found) = .initFill(.{}),
    /// The bytes the closer searches read (saturated): at most one pass per closer kind.
    scanned: u32 = 0,

    pub fn init(text: []const u8) Inline {
        assert(text.len <= std.math.maxInt(u32));
        return .{ .text = text };
    }

    pub fn next(parts: *Inline) ?Span {
        var span = parts.raw() orelse return null;
        const mergeable = switch (span.kind) {
            .text, .bold, .italic, .strike => true,
            .code, .path, .link => false,
        };
        if (!mergeable) return span;
        while (parts.position < parts.text.len) {
            const saved_position = parts.position;
            const saved_emphasis = parts.emphasis;
            const saved_end = parts.emphasis_end;
            const saved_close_len = parts.emphasis_close_len;
            const following = parts.raw() orelse break;
            if (following.kind != span.kind or following.start != span.start + span.len) {
                parts.position = saved_position;
                parts.emphasis = saved_emphasis;
                parts.emphasis_end = saved_end;
                parts.emphasis_close_len = saved_close_len;
                break;
            }
            span.len += following.len;
        }
        return span;
    }

    fn close_emphasis(parts: *Inline) void {
        parts.position = parts.emphasis_end + parts.emphasis_close_len;
        parts.emphasis = .none;
        parts.emphasis_end = 0;
        parts.emphasis_close_len = 0;
    }

    pub fn bytes(parts: *const Inline, span: Span) []const u8 {
        return parts.text[span.start..][0..span.len];
    }

    pub fn url(parts: *const Inline, span: Span) []const u8 {
        return parts.text[span.url_start..][0..span.url_len];
    }

    /// The file that a link names, for `SourceTarget`: a `file://` URL or a path
    /// (`[a.zig](src/a.zig:12)`). Null for a web link, an image and any other scheme.
    pub fn file_link(parts: *const Inline, span: Span) ?[]const u8 {
        if (span.kind != .link) return null;
        if (span.start >= 2 and parts.text[span.start - 2] == '!') return null;
        const target = parts.url(span);
        if (SourceTarget.is_file_url(target)) return target;
        const hash = std.mem.findScalar(u8, target, '#') orelse target.len;
        const path = target[0..hash];
        if (!looks_like_path(path)) return null;
        // A colon left in the path is a scheme (`mailto:`), but for a drive letter.
        const colon = std.mem.findScalarLast(u8, split_line(path).path, ':');
        if (colon != null and colon.? != 1) return null;
        const lines = hash < target.len and SourceTarget.is_line_fragment(target[hash + 1 ..]);
        return if (lines) target else path;
    }

    /// The first `closer` at or after `from`; null: none.
    fn find(parts: *Inline, closer: Closer, from_wanted: u32) ?u32 {
        const text = parts.text;
        const from: u32 = @min(from_wanted, @as(u32, @intCast(text.len)));
        const found = parts.found.getPtr(closer);
        if (found.from <= from and from <= found.at) {
            return if (found.at < text.len) found.at else null;
        }
        const hit_pos: ?usize = switch (closer) {
            .backtick => std.mem.findScalarPos(u8, text, from, '`'),
            .stars => std.mem.findPos(u8, text, from, "**"),
            .tildes => std.mem.findPos(u8, text, from, "~~"),
            .star => std.mem.findScalarPos(u8, text, from, '*'),
            .underscore => std.mem.findScalarPos(u8, text, from, '_'),
            .bracket => std.mem.findScalarPos(u8, text, from, ']'),
            .paren => std.mem.findScalarPos(u8, text, from, ')'),
        };
        const at: u32 = if (hit_pos) |pos| @intCast(pos) else @intCast(text.len);
        parts.scanned +|= (at - from) + @intFromBool(hit_pos != null);
        found.* = .{ .from = from, .at = at };
        return if (at < text.len) at else null;
    }

    fn raw(parts: *Inline) ?Span {
        const text = parts.text;
        while (parts.position < text.len) {
            if (parts.emphasis != .none and parts.position >= parts.emphasis_end) {
                parts.close_emphasis();
                continue;
            }
            const start: u32 = parts.position;
            const limit: u32 = if (parts.emphasis != .none)
                parts.emphasis_end
            else
                @intCast(text.len);
            switch (text[start]) {
                '`' => if (parts.find(.backtick, start + 1)) |end| {
                    if (end > start + 1 and end < limit) {
                        const bold = parts.emphasis == .bold;
                        parts.position = end + 1;
                        if (parts.emphasis != .none and parts.position == parts.emphasis_end) {
                            parts.close_emphasis();
                        }
                        const value = text[start + 1 .. end];
                        // A path candidate: the view shows it as a file chip only when the
                        // file exists.
                        const path = looks_like_path(value);
                        return .{
                            .kind = if (path) .path else .code,
                            .start = start + 1,
                            .len = @intCast(value.len),
                            .bold = bold,
                        };
                    }
                },
                '*', '_' => if (parts.emphasis == .none) {
                    if (std.mem.startsWith(u8, text[start..], "**")) {
                        if (parts.find(.stars, start + 2)) |end| {
                            if (end > start + 2) {
                                parts.emphasis = .bold;
                                parts.emphasis_end = end;
                                parts.emphasis_close_len = 2;
                                parts.position = start + 2;
                                continue;
                            }
                        }
                    } else if (start == 0 or !std.ascii.isAlphanumeric(text[start - 1])) {
                        const closer: Closer = if (text[start] == '*') .star else .underscore;
                        if (parts.find(closer, start + 1)) |end| {
                            if (end > start + 1 and !std.ascii.isWhitespace(text[start + 1]) and
                                !std.ascii.isWhitespace(text[end - 1]) and
                                (end + 1 == text.len or !std.ascii.isAlphanumeric(text[end + 1])))
                            {
                                parts.emphasis = .italic;
                                parts.emphasis_end = end;
                                parts.emphasis_close_len = 1;
                                parts.position = start + 1;
                                continue;
                            }
                        }
                    }
                },
                '~' => if (parts.emphasis == .none and
                    std.mem.startsWith(u8, text[start..], "~~"))
                {
                    if (parts.find(.tildes, start + 2)) |end| {
                        if (end > start + 2 and !std.ascii.isWhitespace(text[start + 2]) and
                            !std.ascii.isWhitespace(text[end - 1]))
                        {
                            parts.emphasis = .strike;
                            parts.emphasis_end = end;
                            parts.emphasis_close_len = 2;
                            parts.position = start + 2;
                            continue;
                        }
                    }
                },
                // The mark of an image belongs to its link, and does not show as text.
                '!', '[' => image_or_link: {
                    const open = start + @intFromBool(text[start] == '!');
                    if (open >= limit or text[open] != '[') break :image_or_link;
                    const close = parts.find(.bracket, open + 1) orelse break :image_or_link;
                    const has_url = close + 1 < limit and text[close + 1] == '(';
                    if (has_url and close > open + 1) {
                        if (parts.find(.paren, close + 2)) |end| {
                            if (end < limit) {
                                const bold = parts.emphasis == .bold;
                                parts.position = end + 1;
                                if (parts.emphasis != .none and
                                    parts.position == parts.emphasis_end)
                                {
                                    parts.close_emphasis();
                                }
                                return .{
                                    .kind = .link,
                                    .start = open + 1,
                                    .len = close - open - 1,
                                    .url_start = close + 2,
                                    .url_len = end - close - 2,
                                    .bold = bold,
                                };
                            }
                        }
                    }
                },
                else => {},
            }
            const kind: SpanKind = parts.emphasis.span_kind();
            // Fast-path: consume the entire plain-text run up to the next inline delimiter or
            // active emphasis end in one vectorized scan instead of emitting byte-by-byte.
            const next_mark: u32 = if (start + 1 < limit) blk: {
                const pos = std.mem.findAnyPos(u8, text[0..limit], start + 1, "`*_~[!");
                break :blk if (pos) |p| @intCast(p) else limit;
            } else limit;
            const end = @max(start + 1, next_mark);
            parts.position = end;
            if (parts.emphasis != .none and parts.position == parts.emphasis_end) {
                parts.close_emphasis();
            }
            return .{ .kind = kind, .start = start, .len = end - start };
        }
        return null;
    }
};

/// What stands between two drawn texts in plain text, from the source between them: its line
/// breaks (at most a blank line), a tab between table cells, a space, or nothing (`**`, a
/// link's url).
fn plain_gap(gap: []const u8) []const u8 {
    const breaks = std.mem.count(u8, gap, "\n");
    if (breaks > 0) return "\n\n"[0..@min(breaks, 2)];
    if (std.mem.findScalar(u8, gap, '|') != null) return "\t";
    if (std.mem.findAny(u8, gap, " \t") != null) return " ";
    return "";
}

/// The drawn texts of a source range in source order, each written once with the gap before it.
const Plain = struct {
    source: []const u8,
    lo: u32,
    hi: u32,
    out: *std.Io.Writer,
    /// The source end of the last text written; null: none yet.
    previous: ?u32 = null,
    /// The code block of the last text written; 0: not code.
    previous_code: u32 = 0,

    /// The drawn text source[start..end] of code block `code` (0: not code), cut to [lo, hi).
    fn text(plain: *Plain, start: u32, end: u32, code: u32) std.Io.Writer.Error!void {
        const from = @max(plain.lo, start);
        const to = @min(plain.hi, end);
        if (from >= to) return;
        if (plain.previous) |previous| {
            if (from > previous) {
                const gap = plain.source[previous..from];
                // The lines of one code block keep the source between them.
                const same_code = code != 0 and code == plain.previous_code;
                try plain.out.writeAll(if (same_code) gap else plain_gap(gap));
            }
        }
        try plain.out.writeAll(plain.source[from..to]);
        plain.previous = to;
        plain.previous_code = code;
    }

    /// The inline parts of `content`, a slice of the source, as drawn: without their marks.
    fn parts(plain: *Plain, content: []const u8) std.Io.Writer.Error!void {
        const offset: u32 = @intCast(content.ptr - plain.source.ptr);
        var inline_parts: Inline = .init(content);
        while (inline_parts.next()) |span| {
            try plain.text(offset + span.start, offset + span.start + span.len, 0);
        }
    }

    /// The inline parts of a table cell, with escaped pipes (`\|`) unescaped to `|`.
    fn table_cell(plain: *Plain, content: []const u8) std.Io.Writer.Error!void {
        var inline_parts: Inline = .init(content);
        while (inline_parts.next()) |span| {
            var pieces: UnescapedPipeSlices = .{ .text = content[span.start..][0..span.len] };
            while (pieces.next()) |piece| {
                const start: u32 = @intCast(piece.ptr - plain.source.ptr);
                try plain.text(start, start + @as(u32, @intCast(piece.len)), 0);
            }
        }
    }
};

/// The source bytes [lo, hi) of a reply as plain text: its drawn texts in order, joined by
/// `plain_gap`. The marks (`**`, `#`, a list marker, a fence, a link's url) do not show.
pub fn write_plain(
    source: []const u8,
    lo: u32,
    hi: u32,
    out: *std.Io.Writer,
) std.Io.Writer.Error!void {
    assert(lo <= hi and hi <= source.len);
    var plain: Plain = .{ .source = source, .lo = lo, .hi = hi, .out = out };
    var lines: Lines = .init(source, true);
    var code_block: u32 = 0;
    var table_cols: u8 = 0;
    while (lines.next()) |line| {
        if (line.start >= hi) break;
        const bytes = lines.bytes(line);
        switch (line.kind) {
            .fence => if (lines.in_code) {
                code_block += 1;
            },
            .code => try plain.text(line.start, line.start + line.len, code_block),
            .rule => {},
            .heading => try plain.parts((heading_of(bytes) orelse unreachable).content),
            .list => try plain.parts((list_item_of(bytes) orelse unreachable).content),
            .quote => try plain.parts(bytes["> ".len..]),
            .text => try plain.parts(std.mem.trimStart(u8, bytes, " \t")),
            .table_head => {
                const cells = table_cells(bytes);
                table_cols = cells.count;
                for (cells.values[0..cells.count]) |cell| try plain.table_cell(cell);
            },
            .table_body => {
                const cells = if (table_cols > 0)
                    table_cells_for(bytes, table_cols)
                else
                    table_cells(bytes);
                for (cells.values[0..cells.count]) |cell| try plain.table_cell(cell);
            },
        }
    }
}

/// The longest start of `text` that has at most `bytes_max` bytes and ends on a whole UTF-8
/// sequence.
pub fn clip_utf8(text: []const u8, bytes_max: usize) []const u8 {
    if (text.len <= bytes_max) return text;
    var end = bytes_max;
    // At most three continuation bytes follow a lead byte.
    var steps: u8 = 0;
    while (end > 0 and steps < 4 and text[end] & 0xc0 == 0x80) : (steps += 1) end -= 1;
    return text[0..end];
}

/// Logical px of a code block's header row (24 px buttons and 2 px around them).
pub const CODE_HDR: f32 = 28;
/// Logical px of horizontal padding inside a fenced code block.
pub const CODE_PAD_X: f32 = 14;
/// Logical px of vertical padding inside a fenced code block.
pub const CODE_PAD_Y: f32 = 12;
/// Spaces a tab expands to in a code block.
pub const TAB_COLUMNS: usize = 4;
/// Logical px of the sideways scrollbar track under an unwrapped code block.
pub const HBAR_H: f32 = 12;
/// Logical px of the sideways scrollbar thumb thickness.
pub const HBAR_THUMB: f32 = 6;
/// Logical px inside a block's side edges where a selection drag autoscrolls sideways.
pub const SEL_EDGE_ZONE: f32 = 24;
/// Logical px per second of sideways selection edge autoscroll at the zone boundary.
pub const SEL_EDGE_SPEED: f32 = 900;
/// Maximum frame delta (ms) applied in one selection edge-scroll step.
pub const SEL_EDGE_STEP_MS_MAX: u64 = 50;
/// Maximum byte length inspected for a single unwrapped code line.
pub const CODE_LINE_BYTES_MAX: usize = 64 * 1024;
/// Maximum byte length of a fence language token checked against `ShellLang`.
pub const SHELL_LANG_BYTES_MAX: usize = 16;
/// Maximum byte length of a shell fence body accepted by `shell_command`.
pub const SHELL_COMMAND_BYTES_MAX: usize = 64 * 1024;

/// A code block wraps when its per-block toggle says so; otherwise it follows `wrap_lines`
/// (which defaults to `false`, scrolling sideways instead of wrapping).
pub fn code_wraps(override: ?bool, wrap_lines: bool) bool {
    return override orelse wrap_lines;
}

/// Bounded horizontal scroll state for an unwrapped fenced code block.
pub const CodeScroll = struct {
    offset: f32 = 0,
    view_width: f32 = 0,
    content_width: f32 = 0,

    pub fn max_offset(scroll: CodeScroll) f32 {
        return @max(scroll.content_width - scroll.view_width, 0);
    }

    pub fn needs_scrollbar(scroll: CodeScroll) bool {
        return scroll.view_width > 0 and scroll.content_width > scroll.view_width + 1;
    }

    pub fn clamp_offset(scroll: *CodeScroll, next: f32) void {
        const room = scroll.max_offset();
        scroll.offset = std.math.clamp(next, 0, room);
    }

    /// Applies horizontal wheel delta (`wheel_x`) when content overflows `view_width`.
    pub fn wheel(scroll: *CodeScroll, wheel_x: f32) bool {
        if (scroll.content_width <= scroll.view_width or wheel_x == 0) return false;
        scroll.clamp_offset(scroll.offset + wheel_x);
        return true;
    }

    /// Steps sideways selection autoscroll near or past `[view_x, view_x + view_width]`.
    /// Returns `true` when animation should continue.
    pub fn edge_scroll(
        scroll: *CodeScroll,
        view_x: f32,
        mouse_x: f32,
        scale: f32,
        now_ms: u64,
        edge_ms: *u64,
    ) bool {
        const room = scroll.max_offset();
        if (room <= 0 or scale <= 0) {
            edge_ms.* = 0;
            return false;
        }
        const zone = SEL_EDGE_ZONE * scale;
        const right = std.math.clamp((mouse_x - (view_x + scroll.view_width - zone)) / zone, 0, 3);
        const left = std.math.clamp((view_x + zone - mouse_x) / zone, 0, 3);
        const depth = right - left;
        if (depth == 0 or (depth < 0 and scroll.offset <= 0) or
            (depth > 0 and scroll.offset >= room))
        {
            edge_ms.* = 0;
            return false;
        }
        if (edge_ms.* != 0) {
            const dt_ms = @min(now_ms -| edge_ms.*, SEL_EDGE_STEP_MS_MAX);
            const dt: f32 = @floatFromInt(dt_ms);
            const step = depth * SEL_EDGE_SPEED * scale * dt / 1000.0;
            scroll.clamp_offset(scroll.offset + step);
        }
        edge_ms.* = @max(now_ms, 1);
        return true;
    }
};

/// Visible byte range `[start, end)` of an unwrapped code line inside its horizontal clip.
pub const CodeVisibleRange = struct {
    start: usize,
    end: usize,

    pub fn slice(range: CodeVisibleRange, line: []const u8) []const u8 {
        return line[range.start..range.end];
    }
};

/// Computes the visible byte range of an unwrapped mono code line clipped to
/// `[scroll_x, scroll_x + view_width]`. Characters starting at or past `scroll_x + view_width`
/// are excluded so clipped text is never drawn outside the block bounds.
pub fn code_visible_range(
    line: []const u8,
    scroll_x: f32,
    view_width: f32,
    cell_width: f32,
) CodeVisibleRange {
    if (line.len == 0 or view_width <= 0 or cell_width <= 0) return .{ .start = 0, .end = 0 };
    const bounded = clip_utf8(line, CODE_LINE_BYTES_MAX);
    const left = @max(scroll_x, 0);
    const right = left + view_width;
    var start: ?usize = null;
    var end: usize = 0;
    var col_x: f32 = 0;
    var i: usize = 0;
    while (i < bounded.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bounded[i]) catch 1;
        const step = @min(seq_len, bounded.len - i);
        const adv = if (bounded[i] == '\t')
            cell_width * @as(f32, @floatFromInt(TAB_COLUMNS))
        else
            cell_width;
        const next_x = col_x + adv;
        if (col_x >= right) break;
        if (next_x > left) {
            if (start == null) start = i;
            if (next_x <= right) {
                end = i + step;
            } else {
                break;
            }
        }
        col_x = next_x;
        i += step;
    }
    const lo = start orelse return .{ .start = 0, .end = 0 };
    if (end < lo) return .{ .start = lo, .end = lo };
    return .{ .start = lo, .end = end };
}

/// Axis-aligned rectangle for clip intersection and hit clamping.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{
            .x = x0,
            .y = y0,
            .w = @max(x1 - x0, 0),
            .h = @max(y1 - y0, 0),
        };
    }
};

/// Clipped pointer hit result for a single text op inside a clipped code block.
pub const ClippedHit = struct {
    local_x: f32,
    score: f32,
};

/// Intersects `op_rect` with `clip_rect` and clamps `mouse_x` to the visible intersection so a
/// drag beyond the viewport edge cannot hit hidden clipped text.
pub fn clipped_hit_x(op_rect: Rect, clip_rect: Rect, mouse_x: f32, mouse_y: f32) ?ClippedHit {
    const visible = op_rect.intersect(clip_rect);
    if (visible.w <= 0 or visible.h <= 0) return null;
    const dy = @max(@max(visible.y - mouse_y, mouse_y - (visible.y + visible.h)), 0);
    const dx = @max(@max(visible.x - mouse_x, mouse_x - (visible.x + visible.w)), 0);
    const clamped_x = std.math.clamp(mouse_x, visible.x, visible.x + visible.w);
    return .{
        .local_x = clamped_x - op_rect.x,
        // In the gap between lines, use the nearest visible text in both axes.
        .score = dx * dx + dy * dy,
    };
}

/// Source byte index of `text` corresponding to expanded column/byte `shown` (tabs = 4 spaces).
pub fn tab_back(text: []const u8, shown: usize) usize {
    var w: usize = 0;
    for (text, 0..) |byte, j| {
        if (w >= shown) return j;
        w += if (byte == '\t') TAB_COLUMNS else 1;
    }
    return text.len;
}

/// Expanded column/byte index corresponding to source byte `at` of `text` (tabs = 4 spaces).
pub fn tab_fwd(text: []const u8, at: usize) usize {
    const i = @min(at, text.len);
    const tabs = std.mem.countScalar(u8, text[0..i], '\t');
    return i + (TAB_COLUMNS - 1) * tabs;
}

fn byte_at_local_x(line: []const u8, local_x: f32, cell_width: f32) usize {
    if (local_x <= 0 or cell_width <= 0) return 0;
    var x: f32 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const step = @min(seq_len, line.len - i);
        const adv = if (line[i] == '\t')
            cell_width * @as(f32, @floatFromInt(TAB_COLUMNS))
        else
            cell_width;
        if (local_x < x + adv * 0.5) return i;
        x += adv;
        i += step;
    }
    return line.len;
}

/// Selected source slice of an unwrapped code line for a horizontal drag from `anchor_x` to
/// `drag_x` in viewport coordinates `[0, view_width]`. Both ends are clamped to the visible
/// clip rectangle so dragging past the right edge never selects hidden text.
pub fn clipped_selection_slice(
    line: []const u8,
    scroll_x: f32,
    view_width: f32,
    cell_width: f32,
    anchor_x: f32,
    drag_x: f32,
) []const u8 {
    if (line.len == 0 or view_width <= 0 or cell_width <= 0) return "";
    const bounded = clip_utf8(line, CODE_LINE_BYTES_MAX);
    const left = @max(scroll_x, 0);
    const total_w = @as(f32, @floatFromInt(tab_fwd(bounded, bounded.len))) * cell_width;
    const op_rect: Rect = .{ .x = -left, .y = 0, .w = total_w, .h = 1 };
    const clip_rect: Rect = .{ .x = 0, .y = 0, .w = view_width, .h = 1 };
    const hit_a = clipped_hit_x(op_rect, clip_rect, anchor_x, 0) orelse return "";
    const hit_b = clipped_hit_x(op_rect, clip_rect, drag_x, 0) orelse return "";
    const a = byte_at_local_x(bounded, hit_a.local_x, cell_width);
    const b = byte_at_local_x(bounded, hit_b.local_x, cell_width);
    const lo = @min(a, b);
    const hi = @max(a, b);
    return bounded[lo..hi];
}

/// Fence languages that display a `<Play>` Run button to send commands to a terminal.
pub const ShellLang = enum {
    sh,
    bash,
    zsh,
    shell,
    console,
    shellsession,
    terminal,
};

/// Extracts the first language word from a fenced code block's opening line.
pub fn fence_language(fence_line: []const u8) []const u8 {
    const fence = Fence.of(fence_line) orelse return "";
    const rest = fence.info(fence_line);
    var end: usize = 0;
    while (end < rest.len and !is_space(rest[end])) end += 1;
    return rest[0..end];
}

/// Whether a fenced code block language gets the `<Play>` Run button.
pub fn is_shell_lang(lang: []const u8) bool {
    if (lang.len == 0 or lang.len > SHELL_LANG_BYTES_MAX) return false;
    var lower: [SHELL_LANG_BYTES_MAX]u8 = undefined;
    const folded = lower[0..lang.len];
    std.ascii.lowerString(folded, lang);
    return std.meta.stringToEnum(ShellLang, folded) != null;
}

pub const ShellCommandError = error{InputTooLong} || std.Io.Writer.Error;

/// Extracts the command to run from a shell code block: if any line starts with `$ ` or `% `
/// (after leading spaces/tabs), emits only those prompted lines without the prompt; otherwise
/// emits the trimmed block text.
pub fn shell_command(text: []const u8, out: *std.Io.Writer) ShellCommandError!void {
    if (text.len > SHELL_COMMAND_BYTES_MAX) return error.InputTooLong;
    var prompted = false;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |raw| {
        const line = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
        if (!std.mem.startsWith(u8, line, "$ ") and !std.mem.startsWith(u8, line, "% ")) continue;
        if (prompted) try out.writeByte('\n');
        try out.writeAll(line[2..]);
        prompted = true;
    }
    if (!prompted) {
        try out.writeAll(std.mem.trim(u8, text, " \t\r\n"));
    }
}

/// Visibility of the hover action buttons on a fenced code block header.
pub const CodeButtons = struct {
    show_wrap: bool,
    show_run: bool,
    show_copy: bool,
};

/// Computes which hover buttons a fenced code block shows (`<Text_Wrap>`, `<Play>`, `<Copy>`).
pub fn code_buttons(lang: []const u8, hovered: bool, copied: bool) CodeButtons {
    return .{
        .show_wrap = hovered,
        .show_run = hovered and is_shell_lang(lang),
        .show_copy = hovered or copied,
    };
}

/// Resolves the terminal command for a `<Play>` click on a fenced code block.
/// Returns `true` when `lang` is a shell fence and a non-empty command was written to `out`.
pub fn run_command_for_fence(
    lang: []const u8,
    body: []const u8,
    out: *std.Io.Writer,
) ShellCommandError!bool {
    if (!is_shell_lang(lang)) return false;
    const before = out.buffered().len;
    try shell_command(body, out);
    return out.buffered().len > before;
}

const testing = std.testing;

fn expect_lines(
    text: []const u8,
    markdown: bool,
    expected: []const struct { Kind, []const u8 },
) !void {
    var lines: Lines = .init(text, markdown);
    for (expected) |item| {
        const line = lines.next() orelse return error.TestExpectedLine;
        try testing.expectEqual(item[0], line.kind);
        try testing.expectEqualStrings(item[1], lines.bytes(line));
    }
    try testing.expectEqual(@as(?Line, null), lines.next());
}

test "markdown: plain lines; a last line end adds no line; CR LF ends a line" {
    try expect_lines("", true, &.{});
    try expect_lines("a\n", true, &.{.{ .text, "a" }});
    try expect_lines("a\r\n\nb", true, &.{ .{ .text, "a" }, .{ .text, "" }, .{ .text, "b" } });
}

test "markdown: the lines between two fences are code; a fence may have an info text" {
    try expect_lines("x\n```zig\nconst a = 1;\n```\ny", true, &.{
        .{ .text, "x" },
        .{ .fence, "```zig" },
        .{ .code, "const a = 1;" },
        .{ .fence, "```" },
        .{ .text, "y" },
    });
}

test "markdown: a block with no closing fence runs to the end" {
    try expect_lines("```\na\nb", true, &.{ .{ .fence, "```" }, .{ .code, "a" }, .{ .code, "b" } });
}

test "markdown: a fence takes at most three spaces before it and three backticks" {
    try expect_lines(
        "   ```\n    ```\n``",
        true,
        &.{ .{ .fence, "   ```" }, .{ .code, "    ```" }, .{ .code, "``" } },
    );
}

test "markdown: a fence closes with its own mark and count, and with no text after it" {
    try expect_lines("````md\n```zig\na\n```\n````\nb", true, &.{
        .{ .fence, "````md" }, .{ .code, "```zig" }, .{ .code, "a" },
        .{ .code, "```" },     .{ .fence, "````" },  .{ .text, "b" },
    });
    try expect_lines("```zig\na\n```zig\nb\n``` x\n``` \nc", true, &.{
        .{ .fence, "```zig" }, .{ .code, "a" },     .{ .code, "```zig" }, .{ .code, "b" },
        .{ .code, "``` x" },   .{ .fence, "``` " }, .{ .text, "c" },
    });
    try expect_lines("~~~ zig\n```\n~~~~\nb", true, &.{
        .{ .fence, "~~~ zig" }, .{ .code, "```" }, .{ .fence, "~~~~" }, .{ .text, "b" },
    });
    try testing.expectEqualStrings("zig", fence_language("~~~ zig"));

    // The probe for the end of a block has the same rule.
    var lines: Lines = .init("````\n```\n````\n", true);
    _ = lines.next();
    const closed = lines.closed_fence(8) orelse return error.TestExpectedEnd;
    try testing.expectEqualStrings("```", lines.text[lines.position..closed.end]);
}

test "markdown: with markdown off a fence is text" {
    try expect_lines("```\na", false, &.{ .{ .text, "```" }, .{ .text, "a" } });
}

test "markdown: a clip ends on a whole UTF-8 sequence" {
    try testing.expectEqualStrings("ab", clip_utf8("ab", 5));
    try testing.expectEqualStrings("a", clip_utf8("aé", 2));
    try testing.expectEqualStrings("aé", clip_utf8("aéb", 3));
    try testing.expectEqualStrings("", clip_utf8("✓", 2));
}

test "markdown: headings and list items; a mark with no space is text" {
    try expect_lines("# A\n### B ##\n####### C\n#D\n- a\n  * b\n12. c\n3) d\n-e\n1.5", true, &.{
        .{ .heading, "# A" },
        .{ .heading, "### B ##" },
        .{ .text, "####### C" },
        .{ .text, "#D" },
        .{ .list, "- a" },
        .{ .list, "  * b" },
        .{ .list, "12. c" },
        .{ .list, "3) d" },
        .{ .text, "-e" },
        .{ .text, "1.5" },
    });
    try testing.expectEqual(@as(u8, 3), heading_of("### B ##").?.level);
    try testing.expectEqualStrings("B", heading_of("### B ##").?.content);
    const item = list_item_of("  12. c d").?;
    try testing.expectEqualStrings("  ", item.indent);
    try testing.expectEqualStrings("12.", item.marker);
    try testing.expectEqualStrings("c d", item.content);
    try testing.expect(item.ordered());
    try testing.expect(!list_item_of("+ x").?.ordered());
    // A heading or a list inside a code block is code.
    try expect_lines("```\n# a\n- b\n```", true, &.{
        .{ .fence, "```" },
        .{ .code, "# a" },
        .{ .code, "- b" },
        .{ .fence, "```" },
    });
    // A number of more than 9 digits is not a list marker.
    try testing.expectEqual(@as(?ListItem, null), list_item_of("1234567890. x"));
    try testing.expect(list_item_of("123456789. x") != null);
    // Empty headings and list items must keep `content` pointing inside the input slice so
    // pointer-offset math (`content.ptr - line.ptr`) never leaves the buffer.
    for ([_][]const u8{ "#", "###", "#   ", "# ###" }) |raw| {
        const dup = try testing.allocator.dupe(u8, raw);
        defer testing.allocator.free(dup);
        const h = heading_of(dup).?;
        try testing.expectEqual(@as(usize, 0), h.content.len);
        try testing.expect(@intFromPtr(h.content.ptr) >= @intFromPtr(dup.ptr));
        try testing.expect(@intFromPtr(h.content.ptr) <= @intFromPtr(dup.ptr) + dup.len);
    }
    for ([_][]const u8{ "- ", "- [ ] " }) |raw| {
        const dup = try testing.allocator.dupe(u8, raw);
        defer testing.allocator.free(dup);
        const empty_item = list_item_of(dup).?;
        try testing.expectEqual(@as(usize, 0), empty_item.content.len);
        try testing.expect(@intFromPtr(empty_item.content.ptr) >= @intFromPtr(dup.ptr));
        try testing.expect(@intFromPtr(empty_item.content.ptr) <= @intFromPtr(dup.ptr) + dup.len);
    }
}

test "markdown web link: validate the authority, escaped bytes and length before use" {
    const valid = "HTTP://[::1]:8080/a%20b";
    try testing.expectEqualStrings(valid, WebUrl.parse(valid).?.bytes);
    for ([_][]const u8{
        "https://user@host/path",   "https://a:99999/", "https://a/%xy",
        "https://host\\local/path", "https://a/\x00",   "https://a/%7F",
        "https://a/\r\nInjected",   "https://a:/",      "data:text/plain,a",
    }) |invalid| try testing.expect(WebUrl.parse(invalid) == null);
    const prefix = "https://a/";
    var full: [WebUrl.BYTES_MAX + 1]u8 = @splat('p');
    @memcpy(full[0..prefix.len], prefix);
    try testing.expect(WebUrl.parse(full[0..WebUrl.BYTES_MAX]) != null);
    try testing.expect(WebUrl.parse(&full) == null);
}

const ExpectedSpan = struct { SpanKind, []const u8, []const u8 };

fn expect_spans(text: []const u8, expected: []const ExpectedSpan) !void {
    var parts: Inline = .init(text);
    for (expected) |item| {
        const span = parts.next() orelse return error.TestExpectedSpan;
        try testing.expectEqual(item[0], span.kind);
        try testing.expectEqualStrings(item[1], parts.bytes(span));
        try testing.expectEqualStrings(item[2], parts.url(span));
    }
    try testing.expectEqual(@as(?Span, null), parts.next());
}

test "markdown: inline code, bold and links; an open one is text" {
    try expect_spans("Run `zig build` **now**, see [the docs](https://x.y/z).", &.{
        .{ .text, "Run ", "" },
        .{ .code, "zig build", "" },
        .{ .text, " ", "" },
        .{ .bold, "now", "" },
        .{ .text, ", see ", "" },
        .{ .link, "the docs", "https://x.y/z" },
        .{ .text, ".", "" },
    });
    const open = "a `b and **c and [d] (e) and [f](g";
    try expect_spans(open, &.{.{ .text, open, "" }});
    try expect_spans("``, ****, []()", &.{.{ .text, "``, ****, []()", "" }});
}

fn expect_plain(expected: []const u8, source: []const u8, lo: u32, hi: u32) !void {
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try write_plain(source, lo, hi, &out);
    try testing.expectEqualStrings(expected, out.buffered());
}

// break stays a blank line, a code block keeps its lines and its tabs, the marks do not show)
test "markdown: the plain text of a range is its drawn text" {
    const source = "Some **bold** text\n\n\n\n```\na\n\tb\n```\n";
    try expect_plain("Some bold text\n\na\n\tb", source, 0, source.len);
    try expect_plain("me bo", source, 2, 9);
}

test "markdown: lists, chips, tables, quotes" {
    try expect_lines(
        "1. item\n> text\n| a | b |\n|---|:---:|\n| c | d |\n\n|not a table|",
        true,
        &.{
            .{ .list, "1. item" },
            .{ .quote, "> text" },
            .{ .table_head, "| a | b |" },
            .{ .table_body, "| c | d |" },
            .{ .text, "" },
            .{ .text, "|not a table|" },
        },
    );
    try expect_spans("*one* `src/main.zig` _two_", &.{
        .{ .italic, "one", "" }, .{ .text, " ", "" },     .{ .path, "src/main.zig", "" },
        .{ .text, " ", "" },     .{ .italic, "two", "" },
    });
}

test "markdown: escaped pipes in table cells keep the table intact" {
    const src =
        "| Field | Spec |\n" ++
        "|---|---|\n" ++
        "| range | `line=N\\|lines={a,b}` |\n" ++
        "| plain | a \\| b |\n" ++
        "| tail | ok |";
    try expect_lines(src, true, &.{
        .{ .table_head, "| Field | Spec |" },
        .{ .table_body, "| range | `line=N\\|lines={a,b}` |" },
        .{ .table_body, "| plain | a \\| b |" },
        .{ .table_body, "| tail | ok |" },
    });
    const cells = table_cells("| range | `line=N\\|lines={a,b}` |");
    try testing.expectEqual(@as(u8, 2), cells.count);
    try testing.expectEqualStrings("range", cells.values[0]);
    try testing.expectEqualStrings("`line=N\\|lines={a,b}`", cells.values[1]);
    try expect_plain(
        "Field\tSpec\n\nrange\tline=N|lines={a,b}\nplain\ta | b\ntail\tok",
        src,
        0,
        src.len,
    );
}

test "markdown: pipes inside inline code spans keep the table intact" {
    const src =
        "| Key | Values |\n" ++
        "|---|---|\n" ++
        "| mode | `replace|before|after` |\n" ++
        "| fence | ``a|`b`` |\n" ++
        "| next | ok |";
    try expect_lines(src, true, &.{
        .{ .table_head, "| Key | Values |" },
        .{ .table_body, "| mode | `replace|before|after` |" },
        .{ .table_body, "| fence | ``a|`b`` |" },
        .{ .table_body, "| next | ok |" },
    });
    const cells = table_cells("| mode | `replace|before|after` |");
    try testing.expectEqual(@as(u8, 2), cells.count);
    try testing.expectEqualStrings("mode", cells.values[0]);
    try testing.expectEqualStrings("`replace|before|after`", cells.values[1]);
    const fenced = table_cells("| fence | ``a|`b`` |");
    try testing.expectEqual(@as(u8, 2), fenced.count);
    try testing.expectEqualStrings("fence", fenced.values[0]);
    try testing.expectEqualStrings("``a|`b``", fenced.values[1]);
}

test "markdown: escaped backslash before pipe still splits table columns" {
    const even = table_cells("| a \\\\| b |");
    try testing.expectEqual(@as(u8, 2), even.count);
    try testing.expectEqualStrings("a \\\\", even.values[0]);
    try testing.expectEqualStrings("b", even.values[1]);

    const odd = table_cells("| a \\\\\\| b |");
    try testing.expectEqual(@as(u8, 1), odd.count);
    try testing.expectEqualStrings("a \\\\\\| b", odd.values[0]);

    const open_tail = table_cells("| a \\|");
    try testing.expectEqual(@as(u8, 1), open_tail.count);
    try testing.expectEqualStrings("a \\|", open_tail.values[0]);

    const only_escaped = table_cells("a \\| b");
    try testing.expectEqual(@as(u8, 0), only_escaped.count);
}

test "markdown: unclosed backtick in a table cell does not swallow separators" {
    const cells = table_cells("| `unclosed | col2 |");
    try testing.expectEqual(@as(u8, 2), cells.count);
    try testing.expectEqualStrings("`unclosed", cells.values[0]);
    try testing.expectEqualStrings("col2", cells.values[1]);

    const double_unclosed = table_cells("| ``unclosed | `a|b` |");
    try testing.expectEqual(@as(u8, 2), double_unclosed.count);
    try testing.expectEqualStrings("``unclosed", double_unclosed.values[0]);
    try testing.expectEqualStrings("`a|b`", double_unclosed.values[1]);
}

test "markdown: write_table_csv and table_source handle escaped and code-span pipes" {
    const src =
        "intro\n" ++
        "| Key | Spec |\n" ++
        "|---|---|\n" ++
        "| range | `line=N\\|lines={a,b}` |\n" ++
        "| mode | `replace|before|after` |\n" ++
        "| note | a \\| b |\n" ++
        "after";
    const expected_source =
        "| Key | Spec |\n" ++
        "|---|---|\n" ++
        "| range | `line=N\\|lines={a,b}` |\n" ++
        "| mode | `replace|before|after` |\n" ++
        "| note | a \\| b |";
    try testing.expectEqualStrings(expected_source, table_source(src, 6));

    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try write_table_csv(table_source(src, 6), &out);
    try testing.expectEqualStrings(
        "Key,Spec\r\n" ++
            "range,\"line=N|lines={a,b}\"\r\n" ++
            "mode,replace|before|after\r\n" ++
            "note,a | b",
        out.buffered(),
    );
}

test "markdown: pipe-optional GFM tables and column alignments" {
    const src =
        "Col A | Col B | Col C | Col D\n" ++
        ":--- | :---: | ---: | ---\n" ++
        "left | mid | 42 | def\n" ++
        "| lead | only | row | ok\n" ++
        "trail | only | row | ok |\n" ++
        "plain after";
    var iter = Lines.init(src, true);
    const head = iter.next().?;
    try testing.expectEqual(Kind.table_head, head.kind);
    try testing.expectEqualStrings("Col A | Col B | Col C | Col D", iter.bytes(head));
    try testing.expectEqual(@as(u8, 4), iter.table_columns);
    try testing.expectEqual(TableAlign.left, iter.table_aligns[0]);
    try testing.expectEqual(TableAlign.center, iter.table_aligns[1]);
    try testing.expectEqual(TableAlign.right, iter.table_aligns[2]);
    try testing.expectEqual(TableAlign.left, iter.table_aligns[3]);

    const r1 = iter.next().?;
    try testing.expectEqual(Kind.table_body, r1.kind);
    const c1 = table_cells_for(iter.bytes(r1), 4);
    try testing.expectEqualStrings("left", c1.values[0]);
    try testing.expectEqualStrings("mid", c1.values[1]);
    try testing.expectEqualStrings("42", c1.values[2]);
    try testing.expectEqualStrings("def", c1.values[3]);

    const r2 = iter.next().?;
    try testing.expectEqual(Kind.table_body, r2.kind);
    const c2 = table_cells_for(iter.bytes(r2), 4);
    try testing.expectEqualStrings("lead", c2.values[0]);
    try testing.expectEqualStrings("ok", c2.values[3]);

    const r3 = iter.next().?;
    try testing.expectEqual(Kind.table_body, r3.kind);
    const c3 = table_cells_for(iter.bytes(r3), 4);
    try testing.expectEqualStrings("trail", c3.values[0]);
    try testing.expectEqualStrings("ok", c3.values[3]);

    const after = iter.next().?;
    try testing.expectEqual(Kind.text, after.kind);
    try testing.expectEqualStrings("plain after", iter.bytes(after));
    try testing.expectEqual(@as(?Line, null), iter.next());

    const rule = parse_table_rule(" :--- | :-: | --: | - ");
    try testing.expectEqual(@as(u8, 4), rule.count);
    try testing.expectEqual(TableAlign.left, rule.aligns[0]);
    try testing.expectEqual(TableAlign.center, rule.aligns[1]);
    try testing.expectEqual(TableAlign.right, rule.aligns[2]);
    try testing.expectEqual(TableAlign.left, rule.aligns[3]);

    try testing.expectEqual(@as(u8, 0), parse_table_rule("---").count);
    try testing.expectEqual(@as(u8, 0), parse_table_rule("| : | --- |").count);
    try testing.expectEqual(@as(u8, 0), parse_table_rule("| ::--- | --- |").count);
    try testing.expectEqual(@as(u8, 0), table_cells("`a|b`").count);
    try testing.expectEqual(@as(u8, 0), table_cells("no pipes here").count);
}

test "markdown: ragged GFM table rows pad missing cells and drop excess cells" {
    const src =
        "A | B | C\n" ++
        "--- | --- | ---\n" ++
        "| short |\n" ++
        "| one | two | three | four | five |\n" ++
        "two | cols\n" ++
        "# Heading | Not a row\n" ++
        "| A | B |\n" ++
        "|---|---|\n" ++
        "- list | not a row\n" ++
        "| C | D |\n" ++
        "|---|---|\n" ++
        "> quote | not a row\n" ++
        "| E | F |\n" ++
        "|---|---|\n" ++
        "```zig\n" ++
        "const x = 1 | 2;\n" ++
        "```";
    try expect_lines(src, true, &.{
        .{ .table_head, "A | B | C" },
        .{ .table_body, "| short |" },
        .{ .table_body, "| one | two | three | four | five |" },
        .{ .table_body, "two | cols" },
        .{ .heading, "# Heading | Not a row" },
        .{ .table_head, "| A | B |" },
        .{ .list, "- list | not a row" },
        .{ .table_head, "| C | D |" },
        .{ .quote, "> quote | not a row" },
        .{ .table_head, "| E | F |" },
        .{ .fence, "```zig" },
        .{ .code, "const x = 1 | 2;" },
        .{ .fence, "```" },
    });

    const short = table_cells_for("| short |", 3);
    try testing.expectEqual(@as(u8, 3), short.count);
    try testing.expectEqualStrings("short", short.values[0]);
    try testing.expectEqualStrings("", short.values[1]);
    try testing.expectEqualStrings("", short.values[2]);

    const wide = table_cells_for("| one | two | three | four | five |", 3);
    try testing.expectEqual(@as(u8, 3), wide.count);
    try testing.expectEqualStrings("one", wide.values[0]);
    try testing.expectEqualStrings("two", wide.values[1]);
    try testing.expectEqualStrings("three", wide.values[2]);

    var csv_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&csv_buf);
    try write_table_csv("A | B | C\n---|---|---\n| short |\n| 1 | 2 | 3 | 4 |", &out);
    try testing.expectEqualStrings("A,B,C\r\nshort,,\r\n1,2,3", out.buffered());
}

test "markdown: escaped and inline-code pipes work in pipe-optional tables" {
    const src =
        "Expr | Meaning\n" ++
        "--- | ---\n" ++
        "a \\| b | `x|y` and `m\\|n`\n" ++
        "plain | `a|b|c`";
    try expect_lines(src, true, &.{
        .{ .table_head, "Expr | Meaning" },
        .{ .table_body, "a \\| b | `x|y` and `m\\|n`" },
        .{ .table_body, "plain | `a|b|c`" },
    });
    const row = table_cells("a \\| b | `x|y` and `m\\|n`");
    try testing.expectEqual(@as(u8, 2), row.count);
    try testing.expectEqualStrings("a \\| b", row.values[0]);
    try testing.expectEqualStrings("`x|y` and `m\\|n`", row.values[1]);
    try expect_plain("Expr\tMeaning\n\na | b\tx|y and m|n\nplain\ta|b|c", src, 0, src.len);
}

fn expect_link(text: []const u8, at: usize, expected: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const shown = if (link_at(text, at)) |link| try std.mem.print(&buffer, "{s} {s}", .{
        if (link.url) "url" else "path",
        text[link.start..link.end],
    }) else "-";
    try std.testing.expectEqualStrings(expected, shown);
}

test "markdown: the link of a word is a URL or a path with its line" {
    try expect_link("see https://a.b/c.", 6, "url https://a.b/c");
    try expect_link(
        "(https://en.wikipedia.org/wiki/A_(b)), x",
        3,
        "url https://en.wikipedia.org/wiki/A_(b)",
    );
    try expect_link("href=\"http://x.io/p\">go", 2, "url http://x.io/p");
    try expect_link("a https:// b", 3, "-");
    try expect_link("src/main.odin:12:3: error: x", 0, "path src/main.odin:12:3");
    try expect_link("src/a.odin:40:\tfoo :: proc", 5, "path src/a.odin:40");
    try expect_link("src/a.odin:40:foo", 5, "path src/a.odin:40");
    try expect_link("at (README.md).", 5, "path README.md");
    try expect_link("error: nothing here", 2, "-");
    try expect_link("x  y", 2, "-");
}

test "markdown: split_line parts a path from its line and column" {
    try std.testing.expectEqualStrings("a/b.odin", split_line("a/b.odin:12:3").path);
    try std.testing.expectEqualStrings("12:3", split_line("a/b.odin:12:3").line);
    try std.testing.expectEqualStrings("a.md", split_line("a.md").path);
    try std.testing.expectEqualStrings("", split_line("a.md").line);
    try std.testing.expectEqualStrings("", split_line(":12").path);
}

test "markdown: a bare file and line is a chip, not a time" {
    try expect_spans("`notes.txt:3` at `14:03`", &.{
        .{ .path, "notes.txt:3", "" },
        .{ .text, " at ", "" },
        .{ .code, "14:03", "" },
    });
}

test "markdown: a 64 KiB line of open parts parses in steps linear in its length" {
    const len = 64 * 1024;
    const line = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(line);
    const patterns = [_][]const u8{ "[", "**", "*", "`", "[a](", "[a]" };
    for (patterns) |pattern| {
        for (line, 0..) |*byte, i| byte.* = pattern[i % pattern.len];
        var parts: Inline = .init(line);
        // No part closes: the line is one plain part.
        const span = parts.next() orelse return error.TestExpectedSpan;
        try testing.expectEqual(SpanKind.text, span.kind);
        try testing.expectEqual(len, span.len);
        try testing.expectEqual(@as(?Span, null), parts.next());
        // Each closer kind reads each byte at most once.
        try testing.expect(parts.scanned <= 4 * len);
    }
}

test "markdown code block: unwrapped default, sideways scroll and horizontal clip" {
    try testing.expect(!code_wraps(null, false));
    try testing.expect(code_wraps(null, true));
    try testing.expect(code_wraps(true, false));
    try testing.expect(!code_wraps(false, true));

    const long_line =
        "this_is_a_very_long_line_of_code_that_does_not_fit = " ++
        "one + two + three + four + five + six + seven + eight + nine + ten + \"LASTWORD\"";
    const cell_w: f32 = 8;
    const view_w: f32 = 400;
    const content_w: f32 = @as(f32, @floatFromInt(long_line.len)) * cell_w;

    var scroll: CodeScroll = .{ .view_width = view_w, .content_width = content_w };
    try testing.expect(scroll.needs_scrollbar());

    // At scroll 0, clipped text beyond the viewport must not be drawn.
    const initial = code_visible_range(long_line, scroll.offset, view_w, cell_w).slice(long_line);
    try testing.expect(std.mem.indexOf(u8, initial, "this_is_a_very_long_line") != null);
    try testing.expect(std.mem.indexOf(u8, initial, "LASTWORD") == null);

    // Sideways wheel scrolls right to reveal LASTWORD, clamped to max_offset.
    try testing.expect(scroll.wheel(2000));
    try testing.expectEqual(scroll.max_offset(), scroll.offset);
    const scrolled = code_visible_range(long_line, scroll.offset, view_w, cell_w).slice(long_line);
    try testing.expect(std.mem.indexOf(u8, scrolled, "LASTWORD") != null);

    // Scrolling back left hides LASTWORD again and clamps at 0.
    try testing.expect(scroll.wheel(-2000));
    try testing.expectEqual(@as(f32, 0), scroll.offset);
    const back = code_visible_range(long_line, scroll.offset, view_w, cell_w).slice(long_line);
    try testing.expect(std.mem.indexOf(u8, back, "LASTWORD") == null);

    // Selection edge autoscroll advances within [0, max_offset] and caps step to 50 ms.
    var edge_ms: u64 = 0;
    try testing.expect(scroll.edge_scroll(100, 520, 1, 1000, &edge_ms));
    try testing.expectEqual(@as(u64, 1000), edge_ms);
    try testing.expectEqual(@as(f32, 0), scroll.offset);
    try testing.expect(scroll.edge_scroll(100, 520, 1, 1200, &edge_ms));
    try testing.expect(scroll.offset > 0 and scroll.offset <= scroll.max_offset());
}

test "markdown code block: clipped selection clamps to viewport and keeps tab mapping" {
    try testing.expectEqual(@as(usize, 1), tab_back("\tx", 4));
    try testing.expectEqual(@as(usize, 1), tab_back("\tx", 2));
    try testing.expectEqual(@as(usize, 9), tab_fwd("\tx\ty", 3));

    // Completely clipped-out op cannot be hit.
    const hidden = clipped_hit_x(
        .{ .x = 500, .y = 10, .w = 100, .h = 20 },
        .{ .x = 0, .y = 0, .w = 400, .h = 100 },
        520,
        15,
    );
    try testing.expectEqual(@as(?ClippedHit, null), hidden);

    // Dragging far past the viewport right edge clamps to the visible clip edge.
    const long_line =
        "this_is_a_very_long_line_of_code_that_does_not_fit = " ++
        "one + two + three + four + five + six + seven + eight + nine + ten + \"LASTWORD\"";
    const selected = clipped_selection_slice(long_line, 0, 520, 8, 0, 1700);
    try testing.expect(std.mem.indexOf(
        u8,
        selected,
        "this_is_a_very_long_line_of_code_that_does_not_fit = one",
    ) != null);
    try testing.expect(std.mem.indexOf(u8, selected, "LASTWORD") == null);
}

test "markdown code block: shell_command and Play run button match reference" {
    var buf: [256]u8 = undefined;

    var w1: std.Io.Writer = .fixed(&buf);
    try shell_command("git remote -v\n", &w1);
    try testing.expectEqualStrings("git remote -v", w1.buffered());

    var w2: std.Io.Writer = .fixed(&buf);
    try shell_command("$ ls -la\ntotal 8\n% echo hi\nhi\n", &w2);
    try testing.expectEqualStrings("ls -la\necho hi", w2.buffered());

    var w3: std.Io.Writer = .fixed(&buf);
    try shell_command("  \n", &w3);
    try testing.expectEqualStrings("", w3.buffered());

    try testing.expect(is_shell_lang("Bash"));
    try testing.expect(is_shell_lang("console"));
    try testing.expect(!is_shell_lang("python"));
    try testing.expectEqualStrings("sh", fence_language("```sh"));
    try testing.expectEqualStrings("console", fence_language("  ``` console extra"));

    // Hover button visibility: Play only for shell fences when hovered.
    const hidden_sh = code_buttons("sh", false, false);
    try testing.expect(!hidden_sh.show_run and !hidden_sh.show_copy);
    const hovered_sh = code_buttons("sh", true, false);
    try testing.expect(hovered_sh.show_run and hovered_sh.show_wrap and hovered_sh.show_copy);
    const hovered_py = code_buttons("python", true, false);
    try testing.expect(!hovered_py.show_run and hovered_py.show_wrap and hovered_py.show_copy);

    // Run action fixtures from ui/gui/testdata/headless/code_run.txt.
    var w4: std.Io.Writer = .fixed(&buf);
    try testing.expect(try run_command_for_fence("sh", "echo RUN_$((40+2))\n", &w4));
    try testing.expectEqualStrings("echo RUN_$((40+2))", w4.buffered());

    var w5: std.Io.Writer = .fixed(&buf);
    try testing.expect(try run_command_for_fence("console", "$ echo C''D\nC D output\n", &w5));
    try testing.expectEqualStrings("echo C''D", w5.buffered());

    var w6: std.Io.Writer = .fixed(&buf);
    try testing.expect(!try run_command_for_fence("python", "print(1)\n", &w6));
}

test "markdown: inline code inside bold and emphasis renders without literal backticks" {
    try expect_spans("**`18/18`**", &.{
        .{ .path, "18/18", "" },
    });
    try expect_spans("**Checks na integração (`m-195`, em `int-w2`):**", &.{
        .{ .bold, "Checks na integração (", "" },
        .{ .code, "m-195", "" },
        .{ .bold, ", em ", "" },
        .{ .code, "int-w2", "" },
        .{ .bold, "):", "" },
    });
    try expect_spans("*see `x` here* and ~~old `y`~~ and `plain`", &.{
        .{ .italic, "see ", "" },
        .{ .code, "x", "" },
        .{ .italic, " here", "" },
        .{ .text, " and ", "" },
        .{ .strike, "old ", "" },
        .{ .code, "y", "" },
        .{ .text, " and ", "" },
        .{ .code, "plain", "" },
    });
    try expect_spans("**a `b**", &.{
        .{ .bold, "a `b", "" },
    });
    try expect_spans("**`unclosed", &.{
        .{ .text, "**`unclosed", "" },
    });
    try expect_spans("a **unclosed `code`", &.{
        .{ .text, "a **unclosed ", "" },
        .{ .code, "code", "" },
    });
    try expect_plain("18/18", "**`18/18`**", 0, "**`18/18`**".len);
    const pt = "**Checks na integração (`m-195`, em `int-w2`):**";
    try expect_plain("Checks na integração (m-195, em int-w2):", pt, 0, pt.len);

    var bold_link: Inline = .init("**[agent.zig](file:///p/agent.zig#L10)**");
    const link_span = bold_link.next() orelse return error.TestExpectedSpan;
    try testing.expectEqual(SpanKind.link, link_span.kind);
    try testing.expect(link_span.bold);
    try testing.expectEqualStrings("agent.zig", bold_link.bytes(link_span));
    try testing.expectEqualStrings("file:///p/agent.zig#L10", bold_link.url(link_span));
    try testing.expectEqual(@as(?Span, null), bold_link.next());
}

test "markdown: SourceTarget parses file:// URLs with line ranges and percent-encoding" {
    var buf: [SourceTarget.PATH_BYTES_MAX]u8 = undefined;

    const range = SourceTarget.parse_into(
        &buf,
        "file:///Users/dev/ymir/server/agent.zig#L2299-L2370",
    ) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/Users/dev/ymir/server/agent.zig", range.path);
    try testing.expectEqual(@as(?u32, 2299), range.line);
    try testing.expectEqual(@as(?u32, 2370), range.end_line);

    const single = SourceTarget.parse("file:///Users/dev/ymir/server/agent.zig#L42") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/Users/dev/ymir/server/agent.zig", single.path);
    try testing.expectEqual(@as(?u32, 42), single.line);
    try testing.expectEqual(@as(?u32, null), single.end_line);

    const encoded = SourceTarget.parse_into(
        &buf,
        "file://localhost/tmp/my%20dir/my%20file.zig#L10-L20",
    ) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/tmp/my dir/my file.zig", encoded.path);
    try testing.expectEqual(@as(?u32, 10), encoded.line);
    try testing.expectEqual(@as(?u32, 20), encoded.end_line);

    const heading = SourceTarget.parse("file:///tmp/README.md#overview") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/tmp/README.md", heading.path);
    try testing.expectEqual(@as(?u32, null), heading.line);

    const with_col = SourceTarget.parse("src/a.zig:12:3") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("src/a.zig", with_col.path);
    try testing.expectEqual(@as(?u32, 12), with_col.line);

    try testing.expect(!SourceTarget.is_file_url("https://example.com/a.zig#L1"));
    try testing.expect(!SourceTarget.is_file_url("javascript:bad"));
    try testing.expect(!SourceTarget.is_file_url("file:///tmp/a%00b"));
    try testing.expect(!SourceTarget.is_file_url("file:///tmp/a#L0"));
    try testing.expect(!SourceTarget.is_file_url("file:///tmp/a#L20-L10"));
    try testing.expect(!SourceTarget.is_file_url("file://otherhost/a.zig"));
    try testing.expect(!SourceTarget.is_file_url("file:////bad"));
}

test "markdown: a link to a file names its path and line; web, mail and image links do not" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "[a.zig](src/a.zig:12)", "src/a.zig:12" },
        .{ "[a.zig](/w/src/a.zig#L7-L9)", "/w/src/a.zig#L7-L9" },
        .{ "[guide](docs/guide.md#start)", "docs/guide.md" },
        .{ "[a](file:///w/a%20b.zig)", "file:///w/a%20b.zig" },
        .{ "[web](https://example.com/a.zig)", null },
        .{ "[mail](mailto:a/b.zig)", null },
        .{ "![shot](img/a.png)", null },
        .{ "[top](#start)", null },
    };
    for (cases) |case| {
        var parts: Inline = .init(case[0]);
        const found: ?[]const u8 = while (parts.next()) |span| {
            if (span.kind == .link) break parts.file_link(span);
        } else null;
        if (case[1]) |want| {
            try std.testing.expectEqualStrings(want, found orelse return error.NoFileLink);
        } else try std.testing.expectEqual(null, found);
    }
    const source = SourceTarget.parse("/w/src/a.zig#L7-L9") orelse return error.NoSource;
    try std.testing.expectEqualStrings("/w/src/a.zig", source.path);
    try std.testing.expectEqual(7, source.line);
}
