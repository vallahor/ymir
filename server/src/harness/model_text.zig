//! The text a model reads for a tool result ("fx2"): TOON 4.4 cells plus named conventions.
//! - sum: the first line is `summary: ...`, the totals of the whole result;
//! - shown: `shown: all`, or `shown: S of T UNIT (limit=T shows all)` when the result is cut;
//! - group: rows grouped per file under a quoted path key, `"path"[n]...:`;
//! - samehdr: only the first group header names the fields; later groups use the same ones;
//! - rawtail: a last field `name:raw` runs unquoted to the end of its line.
//! The structured result of a call keeps every field; scripts read that, not this text.
//!
//! `clean` turns a program's raw bytes into text for the model: valid UTF-8, no escape
//! sequences, no control characters but tab and newline.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const Role = @import("hit_role.zig").Role;

/// A primitive cell as TOON writes it with the comma delimiter: quoted when it is empty, has
/// outer blanks, holds a delimiter, a quote, a bracket or a control byte, starts with `-`, or
/// reads as a number, a boolean or null.
pub fn cell(w: *Writer, text: []const u8) Writer.Error!void {
    if (!needs_quotes(text)) return w.writeAll(text);
    try key(w, text);
}

fn needs_quotes(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text[0] == ' ' or text[text.len - 1] == ' ' or text[0] == '-') return true;
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return true;
        switch (c) {
            ',', ':', '"', '\\', '[', ']', '{', '}' => return true,
            else => {},
        }
    }
    for ([_][]const u8{ "true", "false", "null" }) |word| {
        if (std.mem.eql(u8, text, word)) return true;
    }
    _ = std.fmt.parseFloat(f64, text) catch return false;
    return true;
}

/// A quoted key (used for paths): "..." with \\ \" \n \r \t escaped.
pub fn key(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

/// A rawtail value: one line, the outer blanks trimmed, line breaks as " / ".
pub fn raw(w: *Writer, text: []const u8) Writer.Error!void {
    try raw_untrimmed(w, std.mem.trim(u8, text, " \t\r\n"));
}

/// A rawtail value that keeps its outer blanks (a grep pattern), line breaks as " / ".
fn raw_untrimmed(w: *Writer, text: []const u8) Writer.Error!void {
    var rest = text;
    while (rest.len > 0) {
        const at = std.mem.findAny(u8, rest, "\r\n") orelse {
            try w.writeAll(rest);
            return;
        };
        try w.writeAll(rest[0..at]);
        var next = at + 1;
        if (rest[at] == '\r' and next < rest.len and rest[next] == '\n') next += 1;
        rest = rest[next..];
        if (rest.len > 0) try w.writeAll(" / ");
    }
}

fn plural(n: u64, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// Deterministic 2-char lowercase hex tag for one source line (trailing `\r` ignored).
/// Emitted in read pages as `<line>#<tag>\t<text>` so positional `edit{}` calls can anchor
/// start/end lines against off-by-1 or stale-range mistakes.
pub fn line_tag(line: []const u8) [2]u8 {
    const trimmed = if (line.len > 0 and line[line.len - 1] == '\r')
        line[0 .. line.len - 1]
    else
        line;
    const h = std.hash.Fnv1a_32.hash(trimmed);
    const b: u8 = @truncate(h ^ (h >> 8) ^ (h >> 16) ^ (h >> 24));
    const hex = "0123456789abcdef";
    return .{ hex[b >> 4], hex[b & 0x0f] };
}

/// read: `path`, `lines: A-B of T`, then `text[N\t]{line\ttext:raw}` rows, tab-delimited, each
/// line numbered with its 2-char content tag (`<line>#<tag>`) and bytes as they are.
/// No line shown: `lines: none of T`.
pub fn read(
    w: *Writer,
    path: []const u8,
    first: u32,
    total: u32,
    lines: []const []const u8,
) Writer.Error!void {
    return read_as_tagged(w, path, path, first, total, lines, null);
}

/// `read` with optional caller-supplied per-line tags (used when `lines` contains clipped display
/// text so each tag still hashes the full disk line).
pub fn read_tagged(
    w: *Writer,
    path: []const u8,
    first: u32,
    total: u32,
    lines: []const []const u8,
    tags: ?[]const [2]u8,
) Writer.Error!void {
    return read_as_tagged(w, path, path, first, total, lines, tags);
}

/// `read` with the quotes of the path line decided on `quote_by`: a path under a library root
/// shows as `NAME:REL` but is quoted only when its absolute form needs quotes.
pub fn read_as(
    w: *Writer,
    path: []const u8,
    quote_by: []const u8,
    first: u32,
    total: u32,
    lines: []const []const u8,
) Writer.Error!void {
    return read_as_tagged(w, path, quote_by, first, total, lines, null);
}

/// `read_as` with optional caller-supplied per-line tags (must match `lines.len` when non-null).
pub fn read_as_tagged(
    w: *Writer,
    path: []const u8,
    quote_by: []const u8,
    first: u32,
    total: u32,
    lines: []const []const u8,
    tags: ?[]const [2]u8,
) Writer.Error!void {
    if (tags) |t| assert(t.len == lines.len);
    try w.writeAll("path: ");
    if (needs_quotes(quote_by)) try key(w, path) else try w.writeAll(path);
    if (lines.len == 0) return w.print("\nlines: none of {d}\n", .{total});
    const last = first + @as(u32, @intCast(lines.len)) - 1;
    try w.print(
        "\nlines: {d}-{d} of {d}\ntext[{d}\t]{{line\ttext:raw}}:\n",
        .{ first, last, total, lines.len },
    );
    for (lines, 0..) |line, index| {
        const tag = if (tags) |t| t[index] else line_tag(line);
        try w.print("  {d}#{s}\t", .{ first + index, &tag });
        try w.writeAll(line);
        try w.writeByte('\n');
    }
}

/// One inclusive slice of lines rendered by `read_ranges`.
pub const ReadRange = struct {
    first: u32,
    lines: []const []const u8,
};

/// Multi-range read in fx2: `path`, `lines: A-B, C-D of T`, then one `text[N\t]{line\ttext:raw}`
/// table with every shown line numbered and tagged. Single range matches `read` byte for byte.
pub fn read_ranges(
    w: *Writer,
    path: []const u8,
    total: u32,
    ranges: []const ReadRange,
) Writer.Error!void {
    try w.writeAll("path: ");
    if (needs_quotes(path)) try key(w, path) else try w.writeAll(path);
    var shown_total: usize = 0;
    for (ranges) |r| shown_total += r.lines.len;
    if (shown_total == 0) return w.print("\nlines: none of {d}\n", .{total});
    try w.writeAll("\nlines: ");
    var wrote_range = false;
    for (ranges) |r| {
        if (r.lines.len == 0) continue;
        if (wrote_range) try w.writeAll(", ");
        const last = r.first + @as(u32, @intCast(r.lines.len)) - 1;
        try w.print("{d}-{d}", .{ r.first, last });
        wrote_range = true;
    }
    try w.print(" of {d}\ntext[{d}\t]{{line\ttext:raw}}:\n", .{ total, shown_total });
    for (ranges) |r| {
        for (r.lines, 0..) |line, index| {
            const tag = line_tag(line);
            try w.print("  {d}#{s}\t", .{ r.first + index, &tag });
            try w.writeAll(line);
            try w.writeByte('\n');
        }
    }
}

pub const Hit = struct {
    path: []const u8,
    line: u32,
    text: []const u8,
    /// How the match uses the name; null: unknown.
    role: ?Role = null,
    /// The name of the innermost definition that holds the line; "": none or unknown.
    enclosing: []const u8 = "",
    /// The match's column (1-based); null: not shown. Only the bench's control arm sets it
    /// (`YMIR_GREP_COL=1`).
    col: ?u32 = null,
    /// The line's content tag (`line_tag` of the whole line), shown as `<line>#<tag>`; null:
    /// not shown.
    tag: ?[2]u8 = null,
};

/// grep: summary, shown, then the hits grouped per file with `{line,role,enclosing,text:raw}`;
/// a column unknown in every row is left out. The rows carry no byte column by default: the
/// structured items keep it. A hit with a tag shows `<line>#<tag>` in its line cell, as a read
/// page does. `shown`: the matches within the limit.
pub fn grep(
    w: *Writer,
    pattern: []const u8,
    total: u64,
    files: u64,
    hits: []const Hit,
    shown: usize,
) Writer.Error!void {
    var has_col = false;
    var has_role = false;
    var has_enclosing = false;
    for (hits) |hit| {
        has_col = has_col or hit.col != null;
        has_role = has_role or hit.role != null;
        has_enclosing = has_enclosing or hit.enclosing.len > 0;
    }
    try w.print("summary: {d} {s} of ", .{ total, plural(total, "occurrence", "occurrences") });
    try raw_untrimmed(w, pattern);
    try w.print(" in {d} {s}\n", .{ files, plural(files, "file", "files") });
    if (shown < total) {
        try w.print("shown: {d} of {d} matches (limit={d} shows all)\n", .{ shown, total, total });
    } else try w.writeAll("shown: all\n");
    for (hits, 0..) |hit, index| {
        if (index == 0 or !std.mem.eql(u8, hits[index - 1].path, hit.path)) {
            var count: usize = 1;
            while (index + count < hits.len and std.mem.eql(u8, hits[index + count].path, hit.path))
                count += 1;
            assert(count <= hits.len - index);
            try key(w, hit.path);
            try w.print("[{d}]", .{count});
            if (index == 0) {
                try w.writeAll("{line");
                if (has_col) try w.writeAll(",col");
                if (has_role) try w.writeAll(",role");
                if (has_enclosing) try w.writeAll(",enclosing");
                try w.writeAll(",text:raw}");
            }
            try w.writeAll(":\n");
        }
        try w.print("  {d}", .{hit.line});
        if (hit.tag) |tag| try w.print("#{s}", .{&tag});
        try w.writeByte(',');
        if (has_col) {
            if (hit.col) |col| try w.print("{d}", .{col});
            try w.writeByte(',');
        }
        if (has_role) {
            if (hit.role) |role| try w.writeAll(@tagName(role));
            try w.writeByte(',');
        }
        if (has_enclosing) {
            try cell(w, hit.enclosing);
            try w.writeByte(',');
        }
        try raw(w, hit.text);
        try w.writeByte('\n');
    }
}

/// The matched lines of one file in a count of a grep.
pub const FileCount = struct { path: []const u8, count: u64 };

/// The text of a count with no match.
pub const COUNT_NONE = "No matches.";
/// One file of a count: its path and its matched lines.
pub const COUNT_ROW = "{s}: {d}\n";
/// The end of a count that does not show every file: the files shown, the files with a match
/// and the matched lines of all of them.
pub const COUNT_CUT = "[truncated: showing {d} of {d} files ({d} total matches)]\n" ++
    "Next step: narrow with path=, glob=, ext=, or raise max=.\n";

/// The count of a grep: a `path: N` line for each of `rows`, then the cut line when `files`,
/// the files with a match, are more than the rows. `total`: the matched lines of all the files.
pub fn grep_counts(
    w: *Writer,
    rows: []const FileCount,
    files: u64,
    total: u64,
) Writer.Error!void {
    assert(rows.len <= files);
    if (rows.len == 0) return w.writeAll(COUNT_NONE);
    for (rows) |row| try w.print(COUNT_ROW, .{ row.path, row.count });
    if (rows.len < files) try w.print(COUNT_CUT, .{ rows.len, files, total });
}

/// An inline TOON array: `KEY[N]: a,b,c`.
fn inline_array(w: *Writer, name: []const u8, items: []const []const u8) Writer.Error!void {
    try w.print("{s}[{d}]:", .{ name, items.len });
    for (items, 0..) |item, index| {
        try w.writeByte(if (index == 0) ' ' else ',');
        try cell(w, item);
    }
    try w.writeByte('\n');
}

/// find: `summary: T files in D folders`, `shown: S of T files (limit=T shows all)` when cut,
/// then the files per folder in order of first appearance, `"dir/"[n]: name,name`. `paths` are
/// sorted, as the caller reaches them; "./" holds the files of the working folder.
pub fn find(
    w: *Writer,
    scratch: std.mem.Allocator,
    paths: []const []const u8,
    total: u64,
    library_name_bytes: usize,
) (Writer.Error || error{OutOfMemory})!void {
    // A folder's group sits where its first file is; its later files join it.
    var groups: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty;
    defer {
        for (groups.values()) |*names| names.deinit(scratch);
        groups.deinit(scratch);
    }
    for (paths) |path| {
        const folder = folder_of(path, library_name_bytes);
        const entry = try groups.getOrPut(scratch, folder);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(scratch, path[folder.len..]);
    }
    const folders: u64 = groups.count();
    try w.print(
        "summary: {d} {s} in {d} {s}\n",
        .{ total, plural(total, "file", "files"), folders, plural(folders, "folder", "folders") },
    );
    if (total > paths.len)
        try w.print(
            "shown: {d} of {d} files (limit={d} shows all)\n",
            .{ paths.len, total, total },
        );
    for (groups.keys(), groups.values()) |folder, names| {
        assert(names.items.len > 0);
        var label: Writer.Allocating = .init(scratch);
        defer label.deinit();
        try key(&label.writer, if (folder.len == 0) "./" else folder);
        try inline_array(w, label.written(), names.items);
    }
}

/// The folder includes its last `/`, or the root name and `:` at the top of a library.
fn folder_of(path: []const u8, library_name_bytes: usize) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse
        return path[0..library_name_bytes];
    return path[0 .. slash + 1];
}

pub const Entry = struct {
    name: []const u8,
    folder: bool,
};

/// One line of a find or ls text back to its paths, for code that reads the paths: find's
/// `"dir/"[n]: a,b` adds dir+name ("./": the name alone), ls's `dirs[n]: a` adds `a/` and
/// `files[n]: b` adds `b`. A `shown: S of T ...` line gives T; another line gives null and
/// adds nothing unless it has one of the forms above.
pub fn list_line(
    arena: std.mem.Allocator,
    line: []const u8,
    out: *std.ArrayList([]const u8),
) error{OutOfMemory}!?u64 {
    if (std.mem.startsWith(u8, line, "shown: ")) {
        const of = std.mem.find(u8, line, " of ") orelse return null;
        const rest = line[of + " of ".len ..];
        const total = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len];
        return std.fmt.parseInt(u64, total, 10) catch null;
    }
    var folder: []const u8 = "";
    var suffix: []const u8 = "";
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, line, "dirs[")) {
        suffix = "/";
        rest = line["dirs".len..];
    } else if (std.mem.startsWith(u8, line, "files[")) {
        rest = line["files".len..];
    } else if (std.mem.startsWith(u8, line, "\"")) {
        const n = quoted_end(line) orelse return null;
        const name = try unquote(arena, line[0..n]) orelse return null;
        folder = if (std.mem.eql(u8, name, "./")) "" else name;
        rest = line[n..];
    } else return null;
    if (!std.mem.startsWith(u8, rest, "[")) return null;
    const head = std.mem.find(u8, rest, "]: ") orelse return null;
    var cells = rest[head + "]: ".len ..];
    while (cells.len > 0) {
        var cell_text = cells;
        const end = if (cells[0] == '"') quoted_end(cells) else std.mem.findScalar(u8, cells, ',');
        if (end) |n| {
            cell_text = cells[0..n];
            cells = cells[n..];
            cells = if (std.mem.startsWith(u8, cells, ",")) cells[1..] else "";
        } else cells = "";
        // A cut cell is kept as it is.
        const name = try unquote(arena, cell_text) orelse cell_text;
        try out.append(arena, try std.mem.concat(arena, u8, &.{ folder, name, suffix }));
    }
    return null;
}

/// The length of the quoted string at the start of `text`, with its escapes; null: not closed.
fn quoted_end(text: []const u8) ?usize {
    assert(text.len > 0 and text[0] == '"');
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
        } else if (text[i] == '"') return i + 1;
    }
    return null;
}

/// A cell as `key` and `cell` wrote it: a quoted one unescaped, a bare one as it is; null: a
/// quoted cell with an escape `key` does not write.
fn unquote(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!std.mem.startsWith(u8, text, "\"")) return text;
    if (text.len < 2 or text[text.len - 1] != '"') return null;
    const body = text[1 .. text.len - 1];
    var out: std.ArrayList(u8) = try .initCapacity(arena, body.len);
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] != '\\') {
            out.appendAssumeCapacity(body[i]);
            continue;
        }
        i += 1;
        if (i == body.len) return null;
        out.appendAssumeCapacity(switch (body[i]) {
            '\\' => '\\',
            '"' => '"',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => return null,
        });
    }
    return out.items;
}

/// ls (no summary: the arrays' counts say it): `shown: S of T entries (limit=T shows all)` when
/// cut, then `dirs[D]: a,b` (left out when none) and `files[F]: x,y`, each in name order.
pub fn ls(
    w: *Writer,
    scratch: std.mem.Allocator,
    entries: []const Entry,
    total: u64,
) (Writer.Error || error{OutOfMemory})!void {
    if (total > entries.len) try w.print(
        "shown: {d} of {d} entries (limit={d} shows all)\n",
        .{ entries.len, total, total },
    );
    var folders: std.ArrayList([]const u8) = .empty;
    defer folders.deinit(scratch);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(scratch);
    for (entries) |entry| try (if (entry.folder) &folders else &files).append(scratch, entry.name);
    assert(folders.items.len + files.items.len == entries.len);
    if (folders.items.len > 0) try inline_array(w, "dirs", folders.items);
    if (files.items.len > 0) try inline_array(w, "files", files.items);
    if (entries.len == 0) try w.writeAll("(empty)");
}

pub const Clean = struct {
    text: []const u8,
    /// The bytes look like binary data (a NUL, or more than a quarter of them invalid UTF-8 or
    /// control bytes): the caller shows a note instead.
    binary: bool,
};

/// A program's raw bytes as text for the model: valid UTF-8 (other bytes become U+FFFD), ANSI
/// escape sequences, control characters (C0, DEL, C1) and \r removed; \n and \t kept. Clean
/// bytes come back as they are (no copy).
pub fn clean(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Clean {
    if (is_clean(bytes)) return .{ .text = bytes, .binary = false };
    var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len);
    var scanner: CleanScanner = .{};
    var rest = bytes;
    while (scanner.next(&rest, true)) |part| try out.appendSlice(arena, part);
    return .{ .text = out.items, .binary = scanner.binary(bytes.len) };
}

fn is_clean(bytes: []const u8) bool {
    var index: usize = 0;
    while (index < bytes.len) {
        const b = bytes[index];
        if (b == '\n' or b == '\t' or (b >= 0x20 and b < 0x7f)) {
            index += 1;
            continue;
        }
        if (b < 0x80) return false;
        const length = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (index + length > bytes.len) return false;
        const point = std.unicode.utf8Decode(bytes[index..][0..length]) catch return false;
        if (dropped(point)) return false;
        index += length;
    }
    return true;
}

/// Incremental cleaner. Even an unbounded OSC needs only its terminator state.
pub const CleanScanner = struct {
    state: enum { text, escape, designate_g0, intermediate, csi, osc, osc_escape } = .text,
    dec_graphics: bool = false,
    rune: [4]u8 = undefined,
    used: u8 = 0,
    need: u8 = 0,
    bad: u64 = 0,
    nul: bool = false,

    pub fn binary(scan: CleanScanner, raw_bytes: u64) bool {
        return scan.nul or scan.bad > raw_bytes / 4;
    }

    fn invalid(scan: *CleanScanner) []const u8 {
        const n = scan.used;
        scan.bad += n;
        scan.used = 0;
        return "����"[0 .. @as(usize, n) * 3];
    }

    /// The next clean piece, valid until the next call. `final` ends a partial character.
    pub fn next(scan: *CleanScanner, input: *[]const u8, final: bool) ?[]const u8 {
        while (input.*.len > 0) {
            const b = input.*[0];
            if (scan.used != 0) {
                if (b & 0xc0 != 0x80) return scan.invalid();
                input.* = input.*[1..];
                scan.rune[scan.used] = b;
                scan.used += 1;
                if (scan.used < scan.need) continue;
                const rune = scan.rune[0..scan.used];
                const point = std.unicode.utf8Decode(rune) catch return scan.invalid();
                scan.used = 0;
                if (!dropped(point)) return rune;
                scan.bad += 1;
                continue;
            }
            switch (scan.state) {
                .text => {
                    if (scan.dec_graphics) {
                        if (dec_graphics_box(b)) |glyph| {
                            input.* = input.*[1..];
                            return glyph;
                        }
                    } else {
                        var n: usize = 0;
                        for (input.*) |byte| {
                            if (byte != '\n' and byte != '\t' and (byte < 0x20 or byte >= 0x7f)) {
                                break;
                            }
                            n += 1;
                        }
                        if (n > 0) {
                            const part = input.*[0..n];
                            input.* = input.*[n..];
                            return part;
                        }
                    }
                    if (b == 0x1b) {
                        scan.state = .escape;
                    } else if (b == '\n' or b == '\t' or (b >= 0x20 and b < 0x7f)) {
                        const part = input.*[0..1];
                        input.* = input.*[1..];
                        return part;
                    } else if (b >= 0x80) {
                        input.* = input.*[1..];
                        scan.used = 1;
                        scan.rune[0] = b;
                        scan.need = std.unicode.utf8ByteSequenceLength(b) catch
                            return scan.invalid();
                        continue;
                    } else {
                        if (b != '\r') scan.bad += 1;
                        if (b == 0) scan.nul = true;
                    }
                },
                .escape => switch (b) {
                    '[' => scan.state = .csi,
                    ']' => scan.state = .osc,
                    '(' => scan.state = .designate_g0,
                    else => {
                        scan.state = .intermediate;
                        continue;
                    },
                },
                .designate_g0 => if (b >= 0x30 and b < 0x7f) {
                    scan.dec_graphics = (b == '0');
                    scan.state = .text;
                } else {
                    scan.state = .text;
                    continue;
                },
                .intermediate => if (b < 0x20 or b > 0x2f) {
                    scan.state = .text;
                    if (b < 0x30 or b >= 0x7f) continue;
                },
                .csi => if (b < 0x20 or (b >= 0x40 and b <= 0x7e)) {
                    scan.state = .text;
                    if (b < 0x20) continue;
                },
                .osc, .osc_escape => scan.state = if (b == 7 or
                    (scan.state == .osc_escape and b == '\\')) .text else if (b == 0x1b)
                    .osc_escape
                else
                    .osc,
            }
            input.* = input.*[1..];
        }
        if (final and scan.used > 0) return scan.invalid();
        return null;
    }
};

/// VT100 DEC Special Graphics (`\x1b(0` ... `\x1b(B`) box-drawing bytes as UTF-8.
fn dec_graphics_box(byte: u8) ?[]const u8 {
    return switch (byte) {
        'j' => "┘",
        'k' => "┐",
        'l' => "┌",
        'm' => "└",
        'n' => "┼",
        'q' => "─",
        't' => "├",
        'u' => "┤",
        'v' => "┴",
        'w' => "┬",
        'x' => "│",
        else => null,
    };
}

/// C1 controls and the interlinear annotation characters (they break string width).
fn dropped(point: u21) bool {
    return (point >= 0x80 and point <= 0x9f) or (point >= 0xfff9 and point <= 0xfffb);
}

/// Shared predicate bounds for grep auto-bodies and the guide Body hint: at most 3 distinct
/// definitions in at most 2 files, with no hit outside a definition.
pub const BODY_DEFS_MAX: usize = 3;
pub const BODY_FILES_MAX: usize = 2;

/// Tracks whether a grep's hits lie in 1..BODY_DEFS_MAX definitions across at most
/// BODY_FILES_MAX files, with every hit inside a definition.
pub const BodyTargets = struct {
    files: [BODY_FILES_MAX][]const u8 = undefined,
    names: [BODY_FILES_MAX][BODY_DEFS_MAX][]const u8 = undefined,
    name_counts: [BODY_FILES_MAX]usize = @splat(0),
    file_count: usize = 0,
    total: usize = 0,
    rejected: bool = false,

    pub fn add(self: *BodyTargets, path: []const u8, name: []const u8) bool {
        if (self.rejected) return false;
        if (path.len == 0) return true;
        if (name.len == 0) {
            self.rejected = true;
            return false;
        }
        var file_index: ?usize = null;
        for (self.files[0..self.file_count], 0..) |known, index| {
            if (std.mem.eql(u8, known, path)) {
                file_index = index;
                break;
            }
        }
        if (file_index == null) {
            if (self.file_count == BODY_FILES_MAX) {
                self.rejected = true;
                return false;
            }
            self.files[self.file_count] = path;
            file_index = self.file_count;
            self.file_count += 1;
        }
        const fi = file_index.?;
        for (self.names[fi][0..self.name_counts[fi]]) |known| {
            if (std.mem.eql(u8, known, name)) return true;
        }
        if (self.total >= BODY_DEFS_MAX) {
            self.rejected = true;
            return false;
        }
        self.names[fi][self.name_counts[fi]] = name;
        self.name_counts[fi] += 1;
        self.total += 1;
        return true;
    }

    pub fn ok(self: *const BodyTargets) bool {
        return !self.rejected and self.total > 0;
    }
};

/// True when `text` starts with a definition body header (`Name · path:first-last · N line(s)`).
pub fn is_body_report(text: []const u8) bool {
    const first_line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    const sep = " \xc2\xb7 ";
    const first_sep = std.mem.find(u8, first_line, sep) orelse return false;
    if (first_sep == 0) return false;
    const after_name = first_line[first_sep + sep.len ..];
    const second_sep = std.mem.find(u8, after_name, sep) orelse return false;
    const loc = after_name[0..second_sep];
    const colon = std.mem.findScalarLast(u8, loc, ':') orelse return false;
    const range = loc[colon + 1 ..];
    const dash = std.mem.findScalar(u8, range, '-') orelse return false;
    if (dash == 0 or dash + 1 >= range.len) return false;
    for (range[0..dash]) |c| if (!std.ascii.isDigit(c)) return false;
    for (range[dash + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
    const rest = after_name[second_sep + sep.len ..];
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
    if (i == 0) return false;
    return std.mem.startsWith(u8, rest[i..], " line");
}

const testing = std.testing;

const RenderKind = enum { read, grep };

fn RenderArgs(comptime kind: RenderKind) type {
    return switch (kind) {
        .read => @Tuple(&.{ []const u8, u32, u32, []const []const u8 }),
        .grep => @Tuple(&.{ []const u8, u64, u64, []const Hit, usize }),
    };
}

fn render(comptime kind: RenderKind, args: RenderArgs(kind)) ![]u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    switch (kind) {
        .read => try @call(.auto, read, .{&out.writer} ++ args),
        .grep => try @call(.auto, grep, .{&out.writer} ++ args),
    }
    return out.toOwnedSlice();
}

test "harness model text: read numbers every line" {
    const text = try render(.read, .{ "src/a.zig", 9, 40, &.{ "const a = 1;", "", "\tb" } });
    defer testing.allocator.free(text);
    const t9 = line_tag("const a = 1;");
    const t10 = line_tag("");
    const t11 = line_tag("\tb");
    const want = try std.fmt.allocPrint(
        testing.allocator,
        "path: src/a.zig\nlines: 9-11 of 40\ntext[3\t]{{line\ttext:raw}}:\n" ++
            "  9#{s}\tconst a = 1;\n  10#{s}\t\n  11#{s}\t\tb\n",
        .{ &t9, &t10, &t11 },
    );
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, text);
    const none = try render(.read, .{ "a b.txt", 1, 0, &.{} });
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("path: a b.txt\nlines: none of 0\n", none);
}

test "harness model text: grep rows have no column" {
    const hits = [_]Hit{
        .{ .path = "a.zig", .line = 3, .text = "  fn main() void {" },
        .{ .path = "a.zig", .line = 7, .text = "main();" },
        .{ .path = "b/c.zig", .line = 1, .text = "// main" },
    };
    const known = [_]Hit{
        .{
            .path = "a.zig",
            .line = 3,
            .text = "fn main() void {",
            .role = .def,
            .enclosing = "main",
        },
        .{ .path = "a.zig", .line = 9, .text = "// main", .role = .comment },
    };
    const both = try render(.grep, .{ "main", 2, 1, &known, known.len });
    defer testing.allocator.free(both);
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of main in 1 file
        \\shown: all
        \\"a.zig"[2]{line,role,enclosing,text:raw}:
        \\  3,def,main,fn main() void {
        \\  9,comment,"",// main
        \\
    , both);
    // The bench's control arm: the column comes back after the line.
    const columns = [_]Hit{
        .{
            .path = "a.zig",
            .line = 3,
            .text = "fn main() void {",
            .role = .def,
            .enclosing = "main",
            .col = 4,
        },
        .{ .path = "a.zig", .line = 9, .text = "// main", .role = .comment, .col = 4 },
    };
    const with_col = try render(.grep, .{ "main", 2, 1, &columns, columns.len });
    defer testing.allocator.free(with_col);
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of main in 1 file
        \\shown: all
        \\"a.zig"[2]{line,col,role,enclosing,text:raw}:
        \\  3,4,def,main,fn main() void {
        \\  9,4,comment,"",// main
        \\
    , with_col);
    const text = try render(.grep, .{ "main", 4, 2, &hits, hits.len });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\summary: 4 occurrences of main in 2 files
        \\shown: 3 of 4 matches (limit=4 shows all)
        \\"a.zig"[2]{line,text:raw}:
        \\  3,fn main() void {
        \\  7,main();
        \\"b/c.zig"[1]:
        \\  1,// main
        \\
    , text);
}

test "harness model text: find groups per folder, ls splits folders and files" {
    // A folder's files after another folder's join the group of its first file.
    const paths = [_][]const u8{ "a.zig", "src/c.zig", "src/x,y.zig", "z.zig" };
    var found: Writer.Allocating = .init(testing.allocator);
    defer found.deinit();
    try find(&found.writer, testing.allocator, &paths, 5, 0);
    try testing.expectEqualStrings(
        \\summary: 5 files in 2 folders
        \\shown: 4 of 5 files (limit=5 shows all)
        \\"./"[2]: a.zig,z.zig
        \\"src/"[2]: c.zig,"x,y.zig"
        \\
    , found.written());
    const entries = [_]Entry{
        .{ .name = "src", .folder = true },
        .{ .name = "README.md", .folder = false },
        .{ .name = "1", .folder = false },
    };
    var listed: Writer.Allocating = .init(testing.allocator);
    defer listed.deinit();
    try ls(&listed.writer, testing.allocator, &entries, 3);
    try testing.expectEqualStrings("dirs[1]: src\nfiles[2]: README.md,\"1\"\n", listed.written());
}

test "harness model text: list_line reads the paths of find and ls text back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    const lines = [_][]const u8{
        "summary: 5 files in 2 folders",
        "\"./\"[2]: a.zig,b.zig",
        "\"src/\"[2]: c.zig,\"x,y.zig\"",
        "dirs[1]: src",
        "files[2]: README.md,\"1\"",
        "a note",
    };
    for (lines) |line| try testing.expectEqual(null, try list_line(arena, line, &paths));
    const want = [_][]const u8{
        "a.zig", "b.zig", "src/c.zig", "src/x,y.zig", "src/", "README.md", "1",
    };
    try testing.expectEqual(want.len, paths.items.len);
    for (want, paths.items) |w, got| try testing.expectEqualStrings(w, got);
    const shown = "shown: 4 of 5 files (limit=5 shows all)";
    try testing.expectEqual(5, try list_line(arena, shown, &paths));
    try testing.expectEqual(null, try list_line(arena, "shown: all", &paths));
    try testing.expectEqual(want.len, paths.items.len);
}

test "harness model text: split reads keep escape and UTF-8 state" {
    const input_bytes = "日\x1b[31m本\x1b]hide\nthis\x1b\\語\x1b(BA\r\n\xe2\x82!\xf0\x9f";
    const expected = "日本語A\n��!��";
    for (0..input_bytes.len + 1) |split| {
        var scan: CleanScanner = .{};
        var buffer: [expected.len]u8 = undefined;
        var writer: Writer = .fixed(&buffer);
        const halves = [_][]const u8{ input_bytes[0..split], input_bytes[split..] };
        for (halves, [_]bool{ false, true }) |part, final| {
            var input = part;
            while (scan.next(&input, final)) |cleaned| try writer.writeAll(cleaned);
        }
        try testing.expectEqualStrings(expected, writer.buffered());
        try testing.expect(!scan.binary(input_bytes.len));
        try testing.expect(!scan.binary(input_bytes.len));
    }
}

test "harness model text: DEC special graphics sequences decode to UTF-8 box drawing" {
    const seq = "test_server\n\x1b(0mq\x1b(B run exe\n\x1b(0tq\x1b(B step\n\x1b(0x\x1b(B ok\n";
    const want = "test_server\n└─ run exe\n├─ step\n│ ok\n";
    for (0..seq.len + 1) |split| {
        var scan: CleanScanner = .{};
        var buffer: [want.len]u8 = undefined;
        var writer: Writer = .fixed(&buffer);
        const halves = [_][]const u8{ seq[0..split], seq[split..] };
        for (halves, [_]bool{ false, true }) |part, final| {
            var input = part;
            while (scan.next(&input, final)) |cleaned| try writer.writeAll(cleaned);
        }
        try testing.expectEqualStrings(want, writer.buffered());
        try testing.expect(!scan.binary(seq.len));
    }
}

// reference: src/harness/model_text_test.odin:13
test "reference test_model_text_sanitized: cleaner" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = "ok\ttab\nnext é\n";
    const same = try clean(arena, plain);
    try testing.expectEqual(plain.ptr, same.text.ptr);
    const colored = try clean(arena, "\x1b[31mred\x1b[0m\r\n\x1b]0;title\x07x\xffy");
    try testing.expectEqualStrings("red\nx\u{FFFD}y", colored.text);
    try testing.expect(!colored.binary);
    try testing.expect((try clean(arena, "a\x00b")).binary);
    const clean_text = "ok é 日本\ttab\nline\n";
    const unchanged = try clean(arena, clean_text);
    try testing.expect(!unchanged.binary);
    try testing.expectEqual(clean_text.ptr, unchanged.text.ptr);
    const controls = try clean(arena, "\x1b[31mred\x1b[0m \x1b]0;title\x07vi\x1b(B\r\n" ++
        "x\x7f\u{0085}y\u{FFFA}z");
    try testing.expectEqualStrings("red vi\nxyz", controls.text);
    try testing.expect(!controls.binary);
    const malformed = try clean(arena, "caf\xe9 na\xefve\n");
    try testing.expectEqualStrings("caf\u{FFFD} na\u{FFFD}ve\n", malformed.text);
    try testing.expect(!malformed.binary);
    try testing.expect(std.unicode.utf8ValidateSlice(malformed.text));
    try testing.expect((try clean(arena, "ELF\x00\x01\x02")).binary);
}

test "harness model text: read_tagged and read_as_tagged emit caller tags on clipped lines" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const xs: [64]u8 = @splat('x');
    const full_line = "prefix-" ++ xs ++ "-suffix";
    const clipped_line = "prefix-xxx...";
    const tags = [_][2]u8{ line_tag("short"), line_tag(full_line) };
    try read_tagged(&out.writer, "a.txt", 1, 2, &.{ "short", clipped_line }, &tags);
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "path: a.txt\nlines: 1-2 of 2\ntext[2\t]{{line\ttext:raw}}:\n" ++
            "  1#{s}\tshort\n  2#{s}\t{s}\n",
        .{ &tags[0], &tags[1], clipped_line },
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, out.written());
    try testing.expect(!std.mem.eql(u8, &tags[1], &line_tag(clipped_line)));
}
