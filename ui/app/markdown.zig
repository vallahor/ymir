//! Markdown blocks and inline spans in timeline replies. Block lines keep offsets into the
//! original source. Unclosed fences run to the end; unmatched inline marks stay visible.

const std = @import("std");

const assert = std.debug.assert;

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
    table_columns: u8 = 0,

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
                const cells = table_cells(line_bytes);
                if (cells.count > 0 and cells.count == lines.table_columns) {
                    return .{ .kind = .table_body, .start = start, .len = @intCast(len) };
                }
                lines.table_columns = 0;
                if (cells.count > 0) {
                    const tail = lines.text[lines.position..];
                    const sep_len = std.mem.findScalar(u8, tail, '\n') orelse tail.len;
                    const sep = table_cells(tail[0..sep_len]);
                    if (sep.count == cells.count and sep.is_rule()) {
                        lines.table_columns = cells.count;
                        lines.position += @intCast(@min(sep_len + 1, tail.len));
                        return .{ .kind = .table_head, .start = start, .len = @intCast(len) };
                    }
                }
            }
            if (is_fence(line_bytes)) {
                kind = .fence;
                lines.in_code = !lines.in_code;
            } else if (lines.in_code) {
                kind = .code;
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
            if (!scan.in_code) {
                const closing = std.mem.trim(u8, scan.bytes(line), " \t");
                if (std.mem.trim(u8, closing, "`").len != 0) return null;
                return .{ .end = end, .after = scan };
            }
            end = line.start + line.len;
        }
        return null;
    }

    pub const ClosedFence = struct { end: u32, after: Lines };

    pub fn bytes(lines: *const Lines, line: Line) []const u8 {
        return lines.text[line.start..][0..line.len];
    }
};

/// Three or more backticks after at most three spaces; an info text may follow.
pub fn is_fence(line: []const u8) bool {
    var index: usize = 0;
    while (index < line.len and index < 3 and line[index] == ' ') index += 1;
    const ticks = line[index..];
    return ticks.len >= 3 and std.mem.startsWith(u8, ticks, "```");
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
    if (index == line.len) return .{ .level = @intCast(level), .content = "" };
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
pub const TableCells = struct {
    values: [TABLE_COLUMNS_MAX][]const u8 = undefined,
    count: u8 = 0,

    fn is_rule(cells: *const TableCells) bool {
        for (cells.values[0..cells.count]) |cell| {
            const marks = std.mem.trim(u8, cell, ":");
            if (marks.len < 3 or std.mem.trim(u8, marks, "-").len != 0) return false;
        }
        return cells.count > 0;
    }
};

/// A row with more columns than the display limit stays ordinary text.
pub fn table_cells(bytes: []const u8) TableCells {
    const row = std.mem.trim(u8, bytes, " \t\r");
    if (row.len < 2 or row[0] != '|' or row[row.len - 1] != '|') return .{};
    var cells: TableCells = .{};
    var it = std.mem.splitScalar(u8, row[1 .. row.len - 1], '|');
    while (it.next()) |part| {
        if (cells.count == TABLE_COLUMNS_MAX) return .{};
        cells.values[cells.count] = std.mem.trim(u8, part, " \t");
        cells.count += 1;
    }
    return cells;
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

/// A project path from a chat chip. A numeric suffix names a one-based source line.
pub const SourceTarget = struct {
    pub const PATH_BYTES_MAX = 1024;
    path: []const u8,
    line: ?u32 = null,

    pub fn parse(text: []const u8) ?SourceTarget {
        if (text.len == 0 or text.len > PATH_BYTES_MAX) return null;
        for (text) |byte| if (std.ascii.isControl(byte)) return null;
        var target: SourceTarget = .{ .path = text };
        if (std.mem.findScalarLast(u8, text, ':')) |colon| {
            if (colon > 0 and colon + 1 < text.len) {
                const suffix = text[colon + 1 ..];
                for (suffix) |byte| if (!std.ascii.isDigit(byte)) return target;
                target.line = std.fmt.parseInt(u32, suffix, 10) catch return null;
                if (target.line.? == 0) return null;
                target.path = text[0..colon];
            }
        }
        return target;
    }
};

/// The file extensions that make a word without a `/` a path.
/// reference: src/md/paths.odin:7-12 (EXTENSIONS)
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
/// business. reference: src/md/paths.odin:40-75 (`link_at`)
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
/// reference: src/gui/app_markdown.odin:1119-1125 (`md_click`: `split_line`, then the line)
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
/// reference: src/md/paths.odin:78-90 (`looks_like_path`)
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

/// reference: src/md/paths.odin:93-103 (`split_line`)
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
/// unbalanced `)`. reference: src/md/inline.odin:215-228 (`trim_url_end`)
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

fn path_chip(text: []const u8) bool {
    if (std.mem.findAny(u8, text, " \t") != null) return false;
    const target = SourceTarget.parse(text) orelse return false;
    const base = std.fs.path.basenamePosix(target.path);
    if (base.len == 0) return false;
    if (base.len < target.path.len) return true;
    // A bare file name with a line, but not a time such as `14:03`.
    return target.line != null and std.mem.findScalar(u8, base, '.') != null;
}

pub const SpanKind = enum(u8) { text, code, path, bold, italic, strike, link };

/// A part of a line's text: its shown bytes and, for a link, its target.
pub const Span = struct {
    kind: SpanKind,
    start: u32,
    len: u32,
    url_start: u32 = 0,
    url_len: u32 = 0,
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
    found: std.enums.EnumArray(Closer, Found) = .initFill(.{}),
    /// The bytes the closer searches read (saturated): at most one pass per closer kind.
    scanned: u32 = 0,

    pub fn init(text: []const u8) Inline {
        assert(text.len <= std.math.maxInt(u32));
        return .{ .text = text };
    }

    pub fn next(parts: *Inline) ?Span {
        var span = parts.raw() orelse return null;
        if (span.kind != .text) return span;
        while (parts.position < parts.text.len) {
            const saved = parts.position;
            const following = parts.raw() orelse break;
            if (following.kind != .text) {
                parts.position = saved;
                break;
            }
            span.len += following.len;
        }
        return span;
    }

    pub fn bytes(parts: *const Inline, span: Span) []const u8 {
        return parts.text[span.start..][0..span.len];
    }

    pub fn url(parts: *const Inline, span: Span) []const u8 {
        return parts.text[span.url_start..][0..span.url_len];
    }

    /// The first `closer` at or after `from`; null: none.
    fn find(parts: *Inline, closer: Closer, from_wanted: u32) ?u32 {
        const text = parts.text;
        const from: u32 = @min(from_wanted, @as(u32, @intCast(text.len)));
        const found = parts.found.getPtr(closer);
        if (found.from <= from and from <= found.at) {
            return if (found.at < text.len) found.at else null;
        }
        var at = from;
        while (at < text.len) : (at += 1) {
            parts.scanned +|= 1;
            const hit = switch (closer) {
                .backtick => text[at] == '`',
                .stars => text[at] == '*' and at + 1 < text.len and text[at + 1] == '*',
                .tildes => std.mem.startsWith(u8, text[at..], "~~"),
                .star => text[at] == '*',
                .underscore => text[at] == '_',
                .bracket => text[at] == ']',
                .paren => text[at] == ')',
            };
            if (hit) break;
        }
        found.* = .{ .from = from, .at = at };
        return if (at < text.len) at else null;
    }

    fn raw(parts: *Inline) ?Span {
        const text = parts.text;
        const start: u32 = parts.position;
        if (start >= text.len) return null;
        switch (text[start]) {
            '`' => if (parts.find(.backtick, start + 1)) |end| {
                if (end > start + 1) {
                    parts.position = @intCast(end + 1);
                    const value = text[start + 1 .. end];
                    const path = path_chip(value);
                    return .{
                        .kind = if (path) .path else .code,
                        .start = start + 1,
                        .len = @intCast(value.len),
                    };
                }
            },
            '*', '_' => if (std.mem.startsWith(u8, text[start..], "**")) {
                if (parts.find(.stars, start + 2)) |end| {
                    if (end > start + 2) {
                        parts.position = end + 2;
                        const len: u32 = end - start - 2;
                        return .{ .kind = .bold, .start = start + 2, .len = len };
                    }
                }
            } else if (start == 0 or !std.ascii.isAlphanumeric(text[start - 1])) {
                const closer: Closer = if (text[start] == '*') .star else .underscore;
                if (parts.find(closer, start + 1)) |end| {
                    if (end > start + 1 and !std.ascii.isWhitespace(text[start + 1]) and
                        !std.ascii.isWhitespace(text[end - 1]) and
                        (end + 1 == text.len or !std.ascii.isAlphanumeric(text[end + 1])))
                    {
                        parts.position = end + 1;
                        return .{ .kind = .italic, .start = start + 1, .len = end - start - 1 };
                    }
                }
            },
            '~' => if (std.mem.startsWith(u8, text[start..], "~~")) {
                if (parts.find(.tildes, start + 2)) |end| {
                    if (end > start + 2 and !std.ascii.isWhitespace(text[start + 2]) and
                        !std.ascii.isWhitespace(text[end - 1]))
                    {
                        parts.position = end + 2;
                        return .{ .kind = .strike, .start = start + 2, .len = end - start - 2 };
                    }
                }
            },
            '[' => if (parts.find(.bracket, start + 1)) |close| {
                const has_url = close + 1 < text.len and text[close + 1] == '(';
                if (has_url and close > start + 1) {
                    if (parts.find(.paren, close + 2)) |end| {
                        parts.position = @intCast(end + 1);
                        return .{
                            .kind = .link,
                            .start = start + 1,
                            .len = @intCast(close - start - 1),
                            .url_start = @intCast(close + 2),
                            .url_len = @intCast(end - close - 2),
                        };
                    }
                }
            },
            else => {},
        }
        parts.position = start + 1;
        return .{ .kind = .text, .start = start, .len = 1 };
    }
};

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

const testing = std.testing;

fn expect_lines(text: []const u8, markdown: bool, expected: []const struct { Kind, []const u8 }) !void {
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
    try expect_lines("   ```\n    ```\n``", true, &.{ .{ .fence, "   ```" }, .{ .code, "    ```" }, .{ .code, "``" } });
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

test "markdown: lists, chips, tables, quotes" {
    try expect_lines("1. item\n> text\n| a | b |\n|---|:---:|\n| c | d |\n|not a table|", true, &.{
        .{ .list, "1. item" },
        .{ .quote, "> text" },
        .{ .table_head, "| a | b |" },
        .{ .table_body, "| c | d |" },
        .{ .text, "|not a table|" },
    });
    try expect_spans("*one* `src/main.zig` _two_", &.{
        .{ .italic, "one", "" }, .{ .text, " ", "" },     .{ .path, "src/main.zig", "" },
        .{ .text, " ", "" },     .{ .italic, "two", "" },
    });
}

fn expect_link(text: []const u8, at: usize, expected: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const shown = if (link_at(text, at)) |link| try std.mem.print(&buffer, "{s} {s}", .{
        if (link.url) "url" else "path",
        text[link.start..link.end],
    }) else "-";
    try std.testing.expectEqualStrings(expected, shown);
}

// reference: src/md/md_test.odin:211-228 (test_link_at)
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

// reference: src/md/md_test.odin:230-240 (test_split_line)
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
