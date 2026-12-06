//! Model-visible text and schema field-list change detection from git diffs.
const std = @import("std");
const Tag = std.zig.Token.Tag;

pub const TEXTS_MAX: usize = 200;
pub const LITERAL_BYTES_MAX: usize = 120;
pub const LITERAL_MIN_BYTES: usize = 8;
pub const TRUNC_MARKER = "...";
pub const DIFF_BYTES_MAX: usize = 64 * 1024 * 1024;
pub const SOURCE_BYTES_MAX: usize = 16 * 1024 * 1024;
pub const ENTRY_COUNT_MAX: usize = 200_000;
pub const GIT_SECONDS_MAX: u32 = 120;
pub const SCHEMA_PROPS_MAX: usize = 512;
pub const FIELD_LIST_MIN_MATCH: usize = 3;
pub const PREFIX_BYTES_MAX: usize = 40;
const SCAN_BYTES_MAX: usize = 4096;
const JSON_DEPTH_MAX: usize = 32;
const RUN_SEQ_MAX: usize = 128;

pub const GoldenStatus = enum {
    golden_updated,
    golden_not_updated,
    no_golden,

    pub fn label(status: GoldenStatus) []const u8 {
        return switch (status) {
            .golden_updated => "golden updated",
            .golden_not_updated => "golden not updated",
            .no_golden => "no golden",
        };
    }
};

pub const TextChange = struct {
    path: []const u8,
    line: u32,
    old: ?[]const u8,
    new: ?[]const u8,
    raw_old: ?[]const u8 = null,
    raw_new: ?[]const u8 = null,
    status: GoldenStatus,
};

pub const TextReport = struct {
    items: []const TextChange = &.{},
    truncated: bool = false,
};

pub const ExtraFilter = struct {
    filter: []const u8,
    reason: []const u8,
};

pub const TestBlock = struct {
    name: ?[]const u8,
    start_line: u32,
    end_line: u32,
    start_byte: usize,
    end_byte: usize,
};

const HunkHeader = struct {
    old_start: u32,
    new_start: u32,
};

const LocatedLit = struct {
    line: u32,
    text: []const u8,
};

const SchemaLiteral = struct {
    const_name: []const u8,
    start_line: u32,
    end_line: u32,
    json_bytes: []const u8,
};

const SchemaPropList = struct {
    const_name: []const u8,
    props: []const []const u8,
};

fn dupe_z(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

pub fn name_prefix(name: []const u8) ?[]const u8 {
    const at = std.mem.findScalar(u8, name, ':') orelse return null;
    if (at == 0 or at > PREFIX_BYTES_MAX) return null;
    return name[0..at];
}

pub fn run_git_in(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    argv: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const result = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = if (repo_dir) |d| .{ .path = d } else .inherit,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.log.err("git failed: {s}", .{std.mem.trimEnd(u8, result.stderr, "\r\n")});
        return error.GitFailed;
    }
    return result.stdout;
}

fn git_merge_base(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
    head: []const u8,
) ![]const u8 {
    const out = try run_git_in(gpa, io, repo_dir, &.{ "git", "merge-base", base, head }, 4096);
    defer gpa.free(out);
    const trimmed = std.mem.trimEnd(u8, out, "\r\n ");
    return arena.dupe(u8, trimmed);
}

fn git_show_optional(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    path: []const u8,
) !?[]u8 {
    const spec = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ rev, path });
    defer gpa.free(spec);
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "show", spec },
        .cwd = if (repo_dir) |d| .{ .path = d } else .inherit,
        .stdout_limit = .limited(SOURCE_BYTES_MAX),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer gpa.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        gpa.free(result.stdout);
        return null;
    }
    return result.stdout;
}

fn strip_rev_prefix(entry: []const u8, rev: []const u8) []const u8 {
    if (entry.len > rev.len and entry[rev.len] == ':' and
        std.mem.startsWith(u8, entry, rev))
    {
        return entry[rev.len + 1 ..];
    }
    return entry;
}

fn git_grep_files(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    needle: []const u8,
) ![]u8 {
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "grep", "-F", "-l", "-z", "-e", needle, rev, "--" },
        .cwd = if (repo_dir) |d| .{ .path = d } else .inherit,
        .stdout_limit = .limited(DIFF_BYTES_MAX),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| {
            if (code == 0) return result.stdout;
            if (code == 1) {
                gpa.free(result.stdout);
                return gpa.alloc(u8, 0);
            }
        },
        else => {},
    }
    gpa.free(result.stdout);
    return error.GitFailed;
}

fn git_diff_zig(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
    head: []const u8,
) ![]u8 {
    const range = try arena.print("{s}...{s}", .{ base, head });
    return run_git_in(gpa, io, repo_dir, &.{
        "git",             "diff",            "--no-renames", "--no-color", "--no-ext-diff",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0",          range,        "--",
        "*.zig",
    }, DIFF_BYTES_MAX);
}

fn unescape_zig_string(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            switch (raw[i]) {
                'n' => try out.append(allocator, '\n'),
                'r' => try out.append(allocator, '\r'),
                't' => try out.append(allocator, '\t'),
                '\\' => try out.append(allocator, '\\'),
                '"' => try out.append(allocator, '"'),
                '\'' => try out.append(allocator, '\''),
                'x' => {
                    if (i + 2 < raw.len) {
                        if (std.fmt.parseUnsigned(u8, raw[i + 1 .. i + 3], 16)) |byte| {
                            try out.append(allocator, byte);
                            i += 3;
                            continue;
                        } else |_| {}
                    }
                    try out.append(allocator, 'x');
                },
                else => |c| try out.append(allocator, c),
            }
            i += 1;
        } else {
            try out.append(allocator, raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn escape_for_zig_search(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        switch (c) {
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn format_literal_display(
    allocator: std.mem.Allocator,
    text: []const u8,
) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        switch (c) {
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
    if (out.items.len > LITERAL_BYTES_MAX) {
        const keep = LITERAL_BYTES_MAX - TRUNC_MARKER.len;
        out.shrinkRetainingCapacity(keep);
        try out.appendSlice(allocator, TRUNC_MARKER);
    }
    return out.toOwnedSlice(allocator);
}

pub fn is_format_only(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '{') {
            if (i + 1 < text.len and text[i + 1] == '{') {
                i += 2;
                continue;
            }
            i += 1;
            while (i < text.len and text[i] != '}') : (i += 1) {}
            if (i < text.len) i += 1;
            continue;
        }
        if (text[i] == '}') {
            if (i + 1 < text.len and text[i + 1] == '}') {
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (std.ascii.isAlphabetic(text[i])) return false;
        i += 1;
    }
    return true;
}

fn byte_in_blocks(blocks: []const TestBlock, pos: usize) bool {
    var lo: usize = 0;
    var hi: usize = blocks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const b = blocks[mid];
        if (pos < b.start_byte) {
            hi = mid;
        } else if (pos >= b.end_byte) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

const TopConst = struct {
    name: []const u8,
    start_line: u32,
    end_line: u32,
    start_byte: usize,
    end_byte: usize,
};

fn byte_in_consts(consts: []const TopConst, pos: usize) ?usize {
    var lo: usize = 0;
    var hi: usize = consts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const c = consts[mid];
        if (pos < c.start_byte) {
            hi = mid;
        } else if (pos >= c.end_byte) {
            lo = mid + 1;
        } else {
            return mid;
        }
    }
    return null;
}

fn find_test_blocks(allocator: std.mem.Allocator, source: []const u8) ![]TestBlock {
    const source_z = try dupe_z(allocator, source);
    defer allocator.free(source_z);
    var tokenizer: std.zig.Tokenizer = .init(source_z);
    var blocks: std.ArrayList(TestBlock) = .empty;
    errdefer blocks.deinit(allocator);
    var top_consts: std.ArrayList(TopConst) = .empty;
    defer top_consts.deinit(allocator);

    const Pending = struct {
        start_line: u32,
        start_byte: usize,
        name: ?[]const u8,
    };
    const Active = struct {
        start_line: u32,
        start_byte: usize,
        name: ?[]const u8,
        depth: u32,
    };
    const PendingConst = struct {
        start_line: u32,
        start_byte: usize,
        name: ?[]const u8,
    };

    var line: u32 = 1;
    var cursor: usize = 0;
    var depth: u32 = 0;
    var pending: ?Pending = null;
    var active: ?Active = null;
    var cur_const: ?PendingConst = null;
    var at_decl_start = true;
    var is_pub = false;

    while (true) {
        const token = tokenizer.next();
        if (token.loc.start > cursor) {
            line += @intCast(std.mem.count(u8, source_z[cursor..token.loc.start], "\n"));
            cursor = token.loc.start;
        }
        if (token.tag == .eof) break;

        if (active != null) {
            if (token.tag == .l_brace) {
                depth += 1;
            } else if (token.tag == .r_brace) {
                depth -|= 1;
                if (active) |a| {
                    if (depth == a.depth) {
                        try blocks.append(allocator, .{
                            .name = a.name,
                            .start_line = a.start_line,
                            .end_line = line,
                            .start_byte = a.start_byte,
                            .end_byte = token.loc.end,
                        });
                        active = null;
                        if (depth == 0) {
                            at_decl_start = true;
                            is_pub = false;
                        }
                    }
                }
            }
        } else if (cur_const) |*c| {
            if (depth == 0 and c.name == null and token.tag == .identifier) {
                c.name = source_z[token.loc.start..token.loc.end];
            } else if (token.tag == .l_brace) {
                depth += 1;
            } else if (token.tag == .r_brace) {
                depth -|= 1;
            } else if (depth == 0 and token.tag == .semicolon) {
                if (c.name) |name| {
                    try top_consts.append(allocator, .{
                        .name = name,
                        .start_line = c.start_line,
                        .end_line = line,
                        .start_byte = c.start_byte,
                        .end_byte = token.loc.end,
                    });
                }
                cur_const = null;
                at_decl_start = true;
                is_pub = false;
            }
        } else if (pending) |*p| {
            if (token.tag == .string_literal and p.name == null) {
                const tok_text = source_z[token.loc.start..token.loc.end];
                if (tok_text.len >= 2) {
                    const inner = tok_text[1 .. tok_text.len - 1];
                    p.name = try unescape_zig_string(allocator, inner);
                }
            } else if (token.tag == .l_brace) {
                active = .{
                    .start_line = p.start_line,
                    .start_byte = p.start_byte,
                    .name = p.name,
                    .depth = depth,
                };
                pending = null;
                depth += 1;
            } else if (token.tag == .semicolon) {
                pending = null;
                if (depth == 0) {
                    at_decl_start = true;
                    is_pub = false;
                }
            }
        } else if (depth == 0) {
            if (at_decl_start and (token.tag == .keyword_pub or token.tag == .keyword_export)) {
                is_pub = true;
            } else if (at_decl_start and token.tag == .keyword_test) {
                pending = .{ .start_line = line, .start_byte = token.loc.start, .name = null };
                at_decl_start = false;
                is_pub = false;
            } else if (at_decl_start and token.tag == .keyword_const) {
                if (!is_pub) {
                    cur_const = .{
                        .start_line = line,
                        .start_byte = token.loc.start,
                        .name = null,
                    };
                }
                at_decl_start = false;
                is_pub = false;
            } else if (token.tag == .l_brace) {
                depth += 1;
                at_decl_start = false;
                is_pub = false;
            } else if (token.tag == .semicolon) {
                at_decl_start = true;
                is_pub = false;
            } else {
                at_decl_start = false;
                is_pub = false;
            }
        } else {
            if (token.tag == .l_brace) {
                depth += 1;
            } else if (token.tag == .r_brace) {
                depth -|= 1;
                if (depth == 0) {
                    at_decl_start = true;
                    is_pub = false;
                }
            }
        }
    }

    if (blocks.items.len > 0 and top_consts.items.len > 0) {
        const n = top_consts.items.len;
        var const_index: std.StringHashMapUnmanaged(usize) = .empty;
        defer const_index.deinit(allocator);
        for (top_consts.items, 0..) |c, idx| {
            try const_index.put(allocator, c.name, idx);
        }
        const used_in_test = try allocator.alloc(bool, n);
        defer allocator.free(used_in_test);
        @memset(used_in_test, false);
        const used_in_prod = try allocator.alloc(bool, n);
        defer allocator.free(used_in_prod);
        @memset(used_in_prod, false);

        const Edge = struct { from: usize, to: usize };
        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(allocator);

        var scan: std.zig.Tokenizer = .init(source_z);
        while (true) {
            const tok = scan.next();
            if (tok.tag == .eof) break;
            if (tok.tag != .identifier) continue;
            const ident = source_z[tok.loc.start..tok.loc.end];
            const idx = const_index.get(ident) orelse continue;
            const own = top_consts.items[idx];
            if (tok.loc.start >= own.start_byte and tok.loc.start < own.end_byte) continue;
            if (byte_in_blocks(blocks.items, tok.loc.start)) {
                used_in_test[idx] = true;
            } else if (byte_in_consts(top_consts.items, tok.loc.start)) |other| {
                try edges.append(allocator, .{ .from = other, .to = idx });
            } else {
                used_in_prod[idx] = true;
            }
        }

        var iter: usize = 0;
        while (iter < n) : (iter += 1) {
            var changed = false;
            for (edges.items) |e| {
                if (used_in_prod[e.from] and !used_in_prod[e.to]) {
                    used_in_prod[e.to] = true;
                    changed = true;
                }
                if (used_in_test[e.from] and !used_in_test[e.to]) {
                    used_in_test[e.to] = true;
                    changed = true;
                }
            }
            if (!changed) break;
        }

        for (top_consts.items, 0..) |c, idx| {
            if (used_in_test[idx] and !used_in_prod[idx]) {
                try blocks.append(allocator, .{
                    .name = null,
                    .start_line = c.start_line,
                    .end_line = c.end_line,
                    .start_byte = c.start_byte,
                    .end_byte = c.end_byte,
                });
            }
        }
    }

    return blocks.toOwnedSlice(allocator);
}

fn in_test_block(blocks: []const TestBlock, line: u32) bool {
    for (blocks) |block| {
        if (line >= block.start_line and line <= block.end_line) return true;
    }
    return false;
}

fn extract_line_literals(
    allocator: std.mem.Allocator,
    line_num: u32,
    line: []const u8,
    out: *std.ArrayList(LocatedLit),
) !void {
    var stack_buf: [SCAN_BYTES_MAX + 1]u8 = undefined;
    var heap_buf: ?[:0]u8 = null;
    defer if (heap_buf) |b| allocator.free(b);

    const slice_z: [:0]const u8 = if (line.len <= SCAN_BYTES_MAX) blk: {
        @memcpy(stack_buf[0..line.len], line);
        stack_buf[line.len] = 0;
        break :blk stack_buf[0..line.len :0];
    } else blk: {
        const dup = try dupe_z(allocator, line);
        heap_buf = dup;
        break :blk dup;
    };

    var tokenizer: std.zig.Tokenizer = .init(slice_z);
    var saw_import = false;
    var import_depth: u32 = 0;
    var in_import = false;
    var paren_depth: u32 = 0;

    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        const tok = slice_z[token.loc.start..token.loc.end];
        switch (token.tag) {
            .builtin => {
                saw_import = std.mem.eql(u8, tok, "@import");
            },
            .l_paren => {
                if (saw_import and !in_import) {
                    in_import = true;
                    import_depth = paren_depth;
                }
                saw_import = false;
                paren_depth += 1;
            },
            .r_paren => {
                saw_import = false;
                paren_depth -|= 1;
                if (in_import and paren_depth == import_depth) in_import = false;
            },
            .string_literal => {
                saw_import = false;
                if (in_import or tok.len < 2) continue;
                const decoded = try unescape_zig_string(allocator, tok[1 .. tok.len - 1]);
                if (decoded.len < LITERAL_MIN_BYTES or is_format_only(decoded)) continue;
                try out.append(allocator, .{ .line = line_num, .text = decoded });
            },
            .multiline_string_literal_line => {
                saw_import = false;
                if (tok.len < 2) continue;
                const body = std.mem.trimEnd(u8, tok[2..], "\r");
                if (body.len < LITERAL_MIN_BYTES or is_format_only(body)) continue;
                try out.append(allocator, .{
                    .line = line_num,
                    .text = try allocator.dupe(u8, body),
                });
            },
            else => {
                saw_import = false;
            },
        }
    }
}

fn parse_hunk_header(line: []const u8) error{BadDiff}!HunkHeader {
    const old_at = std.mem.find(u8, line, " -") orelse return error.BadDiff;
    const old_rest = line[old_at + 2 ..];
    const old_end = std.mem.findAny(u8, old_rest, ", ") orelse return error.BadDiff;
    const old_start = std.fmt.parseUnsigned(u32, old_rest[0..old_end], 10) catch
        return error.BadDiff;

    const new_at = std.mem.find(u8, line, " +") orelse return error.BadDiff;
    const new_rest = line[new_at + 2 ..];
    const new_end = std.mem.findAny(u8, new_rest, ", ") orelse return error.BadDiff;
    const new_start = std.fmt.parseUnsigned(u32, new_rest[0..new_end], 10) catch
        return error.BadDiff;

    return .{ .old_start = old_start, .new_start = new_start };
}

fn is_server_src_zig(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "server/src/") and
        std.mem.endsWith(u8, path, ".zig") and
        !std.mem.endsWith(u8, path, "_test.zig");
}

fn is_testdata_path(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "testdata/") or
        std.mem.find(u8, path, "/testdata/") != null;
}

fn longest_nonempty_line(text: []const u8) []const u8 {
    var best: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |part| {
        const trimmed = std.mem.trimEnd(u8, part, "\r");
        if (trimmed.len > best.len) best = trimmed;
    }
    return best;
}

fn contains_literal(haystack: []const u8, needle: []const u8, escaped_needle: []const u8) bool {
    if (std.mem.find(u8, haystack, needle) != null) return true;
    if (!std.mem.eql(u8, needle, escaped_needle) and
        std.mem.find(u8, haystack, escaped_needle) != null) return true;
    return false;
}

fn find_placeholder_end(s: []const u8, open: usize) ?usize {
    var i = open + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '}') return i;
        if (s[i] == '{' or s[i] == '\n' or s[i] == '\r') return null;
    }
    return null;
}

fn extract_format_fixed_parts(
    allocator: std.mem.Allocator,
    needle: []const u8,
) ![]const []const u8 {
    var has_placeholder = false;
    var scan: usize = 0;
    while (scan < needle.len) {
        if (needle[scan] == '{') {
            if (scan + 1 < needle.len and needle[scan + 1] == '{') {
                scan += 2;
                continue;
            }
            if (find_placeholder_end(needle, scan)) |close| {
                has_placeholder = true;
                scan = close + 1;
                continue;
            }
        }
        scan += 1;
    }
    if (!has_placeholder) return &.{};

    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(allocator);
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);

    var i: usize = 0;
    while (i < needle.len) {
        const c = needle[i];
        if (c == '\n' or c == '\r') {
            if (cur.items.len >= LITERAL_MIN_BYTES) {
                try parts.append(allocator, try allocator.dupe(u8, cur.items));
            }
            cur.clearRetainingCapacity();
            i += 1;
        } else if (c == '{') {
            if (i + 1 < needle.len and needle[i + 1] == '{') {
                try cur.append(allocator, '{');
                i += 2;
            } else if (find_placeholder_end(needle, i)) |close| {
                if (cur.items.len >= LITERAL_MIN_BYTES) {
                    try parts.append(allocator, try allocator.dupe(u8, cur.items));
                }
                cur.clearRetainingCapacity();
                i = close + 1;
            } else {
                try cur.append(allocator, c);
                i += 1;
            }
        } else if (c == '}' and i + 1 < needle.len and needle[i + 1] == '}') {
            try cur.append(allocator, '}');
            i += 2;
        } else {
            try cur.append(allocator, c);
            i += 1;
        }
    }
    if (cur.items.len >= LITERAL_MIN_BYTES) {
        try parts.append(allocator, try allocator.dupe(u8, cur.items));
    }
    return parts.toOwnedSlice(allocator);
}

fn longest_slice(parts: []const []const u8) []const u8 {
    var best: []const u8 = "";
    for (parts) |p| {
        if (p.len > best.len) best = p;
    }
    return best;
}

fn line_matches_parts(line: []const u8, parts: []const []const u8) bool {
    var pos: usize = 0;
    for (parts) |part| {
        const rel = std.mem.find(u8, line[pos..], part) orelse return false;
        pos += rel + part.len;
    }
    return true;
}

fn haystack_matches_parts(
    haystack: []const u8,
    raw_parts: []const []const u8,
    esc_parts: []const []const u8,
) bool {
    var lines = std.mem.splitScalar(u8, haystack, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line_matches_parts(line, raw_parts)) return true;
        if (line_matches_parts(line, esc_parts)) return true;
    }
    return false;
}

fn matches_needle(
    haystack: []const u8,
    needle: []const u8,
    escaped_needle: []const u8,
    raw_parts: []const []const u8,
    esc_parts: []const []const u8,
) bool {
    if (contains_literal(haystack, needle, escaped_needle)) return true;
    if (raw_parts.len > 0 and haystack_matches_parts(haystack, raw_parts, esc_parts)) return true;
    return false;
}

fn add_testdata_ref_filters(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    testdata_path: []const u8,
    filters_out: *std.ArrayList([]const u8),
) !void {
    const marker = if (std.mem.find(u8, testdata_path, "testdata/")) |idx|
        testdata_path[idx..]
    else
        testdata_path;
    const raw_files = try git_grep_files(gpa, io, repo_dir, rev, marker);
    defer gpa.free(raw_files);
    var it = std.mem.tokenizeScalar(u8, raw_files, 0);
    while (it.next()) |entry| {
        const path = strip_rev_prefix(entry, rev);
        if (!std.mem.endsWith(u8, path, ".zig")) continue;
        const src = try git_show_optional(gpa, io, repo_dir, rev, path) orelse continue;
        defer gpa.free(src);
        const blocks = try find_test_blocks(arena, src);
        for (blocks) |block| {
            if (std.mem.find(u8, src[block.start_byte..block.end_byte], marker) != null) {
                if (block.name) |name| {
                    if (name_prefix(name)) |prefix| {
                        try filters_out.append(arena, try arena.dupe(u8, prefix));
                    }
                }
            }
        }
    }
}

fn add_grep_candidates(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    pattern: []const u8,
    candidate_paths: *std.StringHashMapUnmanaged(void),
) !void {
    if (pattern.len == 0) return;
    const files = try git_grep_files(gpa, io, repo_dir, rev, pattern);
    defer gpa.free(files);
    var it = std.mem.tokenizeScalar(u8, files, 0);
    while (it.next()) |entry| {
        const p = strip_rev_prefix(entry, rev);
        try candidate_paths.put(arena, try arena.dupe(u8, p), {});
    }
}

fn find_literal_in_tests(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    needle: []const u8,
    filters_out: ?*std.ArrayList([]const u8),
) !bool {
    const escaped = try escape_for_zig_search(arena, needle);
    const search_raw = longest_nonempty_line(needle);
    const search_esc = longest_nonempty_line(escaped);

    const raw_parts = try extract_format_fixed_parts(arena, needle);
    var esc_parts_list: std.ArrayList([]const u8) = .empty;
    for (raw_parts) |p| {
        try esc_parts_list.append(arena, try escape_for_zig_search(arena, p));
    }
    const esc_parts = esc_parts_list.items;
    const part_raw = longest_slice(raw_parts);
    const part_esc = longest_slice(esc_parts);

    var candidate_paths: std.StringHashMapUnmanaged(void) = .empty;
    try add_grep_candidates(arena, gpa, io, repo_dir, rev, search_raw, &candidate_paths);
    if (!std.mem.eql(u8, search_raw, search_esc)) {
        try add_grep_candidates(arena, gpa, io, repo_dir, rev, search_esc, &candidate_paths);
    }
    if (part_raw.len > 0 and !std.mem.eql(u8, part_raw, search_raw) and
        !std.mem.eql(u8, part_raw, search_esc))
    {
        try add_grep_candidates(arena, gpa, io, repo_dir, rev, part_raw, &candidate_paths);
    }
    if (part_esc.len > 0 and !std.mem.eql(u8, part_esc, part_raw) and
        !std.mem.eql(u8, part_esc, search_raw) and !std.mem.eql(u8, part_esc, search_esc))
    {
        try add_grep_candidates(arena, gpa, io, repo_dir, rev, part_esc, &candidate_paths);
    }

    var found = false;
    var it = candidate_paths.keyIterator();
    while (it.next()) |path_ptr| {
        const path = path_ptr.*;
        if (is_testdata_path(path)) {
            const src = try git_show_optional(gpa, io, repo_dir, rev, path) orelse continue;
            defer gpa.free(src);
            if (!matches_needle(src, needle, escaped, raw_parts, esc_parts)) continue;
            found = true;
            if (filters_out) |out| {
                try add_testdata_ref_filters(arena, gpa, io, repo_dir, rev, path, out);
            } else return true;
        } else if (std.mem.endsWith(u8, path, "_test.zig")) {
            const src = try git_show_optional(gpa, io, repo_dir, rev, path) orelse continue;
            defer gpa.free(src);
            if (!matches_needle(src, needle, escaped, raw_parts, esc_parts)) continue;
            found = true;
            if (filters_out) |out| {
                const blocks = try find_test_blocks(arena, src);
                for (blocks) |block| {
                    const slice = src[block.start_byte..block.end_byte];
                    if (matches_needle(slice, needle, escaped, raw_parts, esc_parts)) {
                        if (block.name) |name| {
                            if (name_prefix(name)) |prefix| {
                                try out.append(arena, try arena.dupe(u8, prefix));
                            }
                        }
                    }
                }
            } else return true;
        } else if (std.mem.endsWith(u8, path, ".zig")) {
            const src = try git_show_optional(gpa, io, repo_dir, rev, path) orelse continue;
            defer gpa.free(src);
            const blocks = try find_test_blocks(arena, src);
            for (blocks) |block| {
                const slice = src[block.start_byte..block.end_byte];
                if (matches_needle(slice, needle, escaped, raw_parts, esc_parts)) {
                    found = true;
                    if (filters_out) |out| {
                        if (block.name) |name| {
                            if (name_prefix(name)) |prefix| {
                                try out.append(arena, try arena.dupe(u8, prefix));
                            }
                        }
                    } else return true;
                }
            }
        }
    }
    return found;
}

const RawCandidate = struct {
    path: []const u8,
    line: u32,
    old: ?[]const u8,
    new: ?[]const u8,
};

fn flush_hunk(
    arena: std.mem.Allocator,
    path: []const u8,
    rem: *std.ArrayList(LocatedLit),
    add: *std.ArrayList(LocatedLit),
    out: *std.ArrayList(RawCandidate),
    truncated: *bool,
) !void {
    defer rem.clearRetainingCapacity();
    defer add.clearRetainingCapacity();
    if (rem.items.len == 0 and add.items.len == 0) return;

    const rem_used = try arena.alloc(bool, rem.items.len);
    @memset(rem_used, false);
    const add_used = try arena.alloc(bool, add.items.len);
    @memset(add_used, false);

    // Cancel identical literals moved/reformatted within the same hunk.
    for (rem.items, 0..) |r, ri| {
        for (add.items, 0..) |a, ai| {
            if (!add_used[ai] and std.mem.eql(u8, r.text, a.text)) {
                rem_used[ri] = true;
                add_used[ai] = true;
                break;
            }
        }
    }

    var rem_left: std.ArrayList(LocatedLit) = .empty;
    var add_left: std.ArrayList(LocatedLit) = .empty;
    for (rem.items, 0..) |r, ri| {
        if (!rem_used[ri]) try rem_left.append(arena, r);
    }
    for (add.items, 0..) |a, ai| {
        if (!add_used[ai]) try add_left.append(arena, a);
    }

    const pairs = @min(rem_left.items.len, add_left.items.len);
    for (0..pairs) |i| {
        if (out.items.len >= TEXTS_MAX) {
            truncated.* = true;
            return;
        }
        try out.append(arena, .{
            .path = path,
            .line = add_left.items[i].line,
            .old = rem_left.items[i].text,
            .new = add_left.items[i].text,
        });
    }
    for (pairs..rem_left.items.len) |i| {
        if (out.items.len >= TEXTS_MAX) {
            truncated.* = true;
            return;
        }
        try out.append(arena, .{
            .path = path,
            .line = rem_left.items[i].line,
            .old = rem_left.items[i].text,
            .new = null,
        });
    }
    for (pairs..add_left.items.len) |i| {
        if (out.items.len >= TEXTS_MAX) {
            truncated.* = true;
            return;
        }
        try out.append(arena, .{
            .path = path,
            .line = add_left.items[i].line,
            .old = null,
            .new = add_left.items[i].text,
        });
    }
}

fn load_blocks_cached(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    path: []const u8,
    cache: *std.StringHashMapUnmanaged([]const TestBlock),
) ![]const TestBlock {
    if (cache.get(path)) |cached| return cached;
    const src = try git_show_optional(gpa, io, repo_dir, rev, path);
    defer if (src) |s| gpa.free(s);
    const blocks: []const TestBlock = if (src) |s|
        try find_test_blocks(arena, s)
    else
        &.{};
    try cache.put(arena, path, blocks);
    return blocks;
}

pub fn detect_text_changes(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
    diff: []const u8,
) !TextReport {
    return detect_text_changes_range(arena, gpa, io, repo_dir, base, "HEAD", diff);
}

pub fn detect_text_changes_range(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
    head: []const u8,
    diff: []const u8,
) !TextReport {
    const base_rev = try git_merge_base(arena, gpa, io, repo_dir, base, head);

    var base_blocks_cache: std.StringHashMapUnmanaged([]const TestBlock) = .empty;
    var head_blocks_cache: std.StringHashMapUnmanaged([]const TestBlock) = .empty;

    var candidates: std.ArrayList(RawCandidate) = .empty;
    var truncated = false;

    var cur_path: ?[]const u8 = null;
    var old_path_hdr: ?[]const u8 = null;
    var old_line: u32 = 0;
    var new_line: u32 = 0;
    var rem: std.ArrayList(LocatedLit) = .empty;
    var add: std.ArrayList(LocatedLit) = .empty;

    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "--- ")) {
            if (cur_path) |p| {
                try flush_hunk(arena, p, &rem, &add, &candidates, &truncated);
            }
            const prefix = "--- a/";
            old_path_hdr = if (std.mem.startsWith(u8, line, prefix))
                try arena.dupe(u8, line[prefix.len..])
            else
                null;
            cur_path = null;
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            const prefix = "+++ b/";
            const new_p: ?[]const u8 = if (std.mem.startsWith(u8, line, prefix))
                try arena.dupe(u8, line[prefix.len..])
            else
                null;
            cur_path = new_p orelse old_path_hdr;
            old_path_hdr = null;
            old_line = 0;
            new_line = 0;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            if (cur_path) |p| {
                try flush_hunk(arena, p, &rem, &add, &candidates, &truncated);
            }
            const hdr = try parse_hunk_header(line);
            old_line = hdr.old_start;
            new_line = hdr.new_start;
        } else if (line.len != 0 and (line[0] == '-' or line[0] == '+')) {
            const path = cur_path orelse continue;
            if (!is_server_src_zig(path)) continue;
            if (line[0] == '-') {
                const blocks = try load_blocks_cached(
                    arena,
                    gpa,
                    io,
                    repo_dir,
                    base_rev,
                    path,
                    &base_blocks_cache,
                );
                if (!in_test_block(blocks, old_line)) {
                    try extract_line_literals(arena, old_line, line[1..], &rem);
                }
                old_line += 1;
            } else {
                const blocks = try load_blocks_cached(
                    arena,
                    gpa,
                    io,
                    repo_dir,
                    head,
                    path,
                    &head_blocks_cache,
                );
                if (!in_test_block(blocks, new_line)) {
                    try extract_line_literals(arena, new_line, line[1..], &add);
                }
                new_line += 1;
            }
        }
    }
    if (cur_path) |p| {
        try flush_hunk(arena, p, &rem, &add, &candidates, &truncated);
    }

    var results: std.ArrayList(TextChange) = .empty;
    for (candidates.items) |cand| {
        const status: GoldenStatus = blk: {
            if (cand.old) |old_s| {
                const in_base = try find_literal_in_tests(
                    arena,
                    gpa,
                    io,
                    repo_dir,
                    base_rev,
                    old_s,
                    null,
                );
                if (!in_base) {
                    if (cand.new) |new_s| {
                        const new_in_head = try find_literal_in_tests(
                            arena,
                            gpa,
                            io,
                            repo_dir,
                            head,
                            new_s,
                            null,
                        );
                        if (new_in_head) break :blk .golden_updated;
                    }
                    break :blk .no_golden;
                }
                const old_in_head = try find_literal_in_tests(
                    arena,
                    gpa,
                    io,
                    repo_dir,
                    head,
                    old_s,
                    null,
                );
                if (cand.new) |new_s| {
                    const new_in_head = try find_literal_in_tests(
                        arena,
                        gpa,
                        io,
                        repo_dir,
                        head,
                        new_s,
                        null,
                    );
                    if (old_in_head or !new_in_head) break :blk .golden_not_updated;
                    break :blk .golden_updated;
                } else {
                    if (old_in_head) break :blk .golden_not_updated;
                    break :blk .golden_updated;
                }
            } else if (cand.new) |new_s| {
                const new_in_head = try find_literal_in_tests(
                    arena,
                    gpa,
                    io,
                    repo_dir,
                    head,
                    new_s,
                    null,
                );
                if (new_in_head) break :blk .golden_updated;
            }
            break :blk .no_golden;
        };
        try results.append(arena, .{
            .path = cand.path,
            .line = cand.line,
            .old = if (cand.old) |s| try format_literal_display(arena, s) else null,
            .new = if (cand.new) |s| try format_literal_display(arena, s) else null,
            .raw_old = cand.old,
            .raw_new = cand.new,
            .status = status,
        });
    }

    return .{
        .items = results.items,
        .truncated = truncated,
    };
}

pub fn write_texts_section(out: *std.Io.Writer, report: TextReport) std.Io.Writer.Error!void {
    if (report.items.len == 0) {
        try out.writeAll("texts: none\n");
        return;
    }
    try out.writeAll("texts:\n");
    for (report.items) |item| {
        try out.print("{s}:{d} ", .{ item.path, item.line });
        if (item.old) |old_s| {
            if (item.new) |new_s| {
                try out.print("\"{s}\" -> \"{s}\"", .{ old_s, new_s });
            } else {
                try out.print("-\"{s}\"", .{old_s});
            }
        } else if (item.new) |new_s| {
            try out.print("+\"{s}\"", .{new_s});
        }
        try out.print(" ({s})\n", .{item.status.label()});
    }
    if (report.truncated) {
        try out.print("texts: truncated at TEXTS_MAX ({d})\n", .{TEXTS_MAX});
    }
}

// --- Part 2: Schema JSON literals & field-list matching ---

fn find_schema_literals(allocator: std.mem.Allocator, source: []const u8) ![]SchemaLiteral {
    const source_z = try dupe_z(allocator, source);
    defer allocator.free(source_z);
    var tokenizer: std.zig.Tokenizer = .init(source_z);

    const Tok = struct {
        tag: Tag,
        line: u32,
        text: []const u8,
    };
    var toks: std.ArrayList(Tok) = .empty;
    var line: u32 = 1;
    var cursor: usize = 0;
    while (true) {
        const token = tokenizer.next();
        if (token.loc.start > cursor) {
            line += @intCast(std.mem.count(u8, source_z[cursor..token.loc.start], "\n"));
            cursor = token.loc.start;
        }
        if (token.tag == .eof) break;
        try toks.append(allocator, .{
            .tag = token.tag,
            .line = line,
            .text = source_z[token.loc.start..token.loc.end],
        });
    }

    var schemas: std.ArrayList(SchemaLiteral) = .empty;
    var i: usize = 0;
    while (i < toks.items.len) {
        // Match `const NAME [: type] = <string expr>`
        var const_name: ?[]const u8 = null;
        var expr_start = i;
        if (toks.items[i].tag == .keyword_const and i + 2 < toks.items.len and
            toks.items[i + 1].tag == .identifier)
        {
            const cand_name = toks.items[i + 1].text;
            var j = i + 2;
            while (j < toks.items.len and toks.items[j].tag != .equal and
                toks.items[j].tag != .semicolon and toks.items[j].tag != .l_brace) : (j += 1)
            {}
            if (j < toks.items.len and toks.items[j].tag == .equal and j + 1 < toks.items.len) {
                const next_tag = toks.items[j + 1].tag;
                if (next_tag == .string_literal or next_tag == .multiline_string_literal_line) {
                    const_name = cand_name;
                    expr_start = j + 1;
                }
            }
        }

        const start_tag = toks.items[expr_start].tag;
        if (start_tag != .string_literal and start_tag != .multiline_string_literal_line) {
            i += 1;
            continue;
        }

        const start_line = toks.items[expr_start].line;
        var end_line = start_line;
        var buf: std.ArrayList(u8) = .empty;
        var k = expr_start;
        while (k < toks.items.len) {
            const t = toks.items[k];
            if (t.tag == .string_literal and t.text.len >= 2) {
                const part = try unescape_zig_string(allocator, t.text[1 .. t.text.len - 1]);
                try buf.appendSlice(allocator, part);
                end_line = t.line;
                k += 1;
                if (k < toks.items.len and toks.items[k].tag == .plus_plus) {
                    k += 1;
                    continue;
                }
                break;
            } else if (t.tag == .multiline_string_literal_line and t.text.len >= 2) {
                if (buf.items.len > 0) try buf.append(allocator, '\n');
                try buf.appendSlice(allocator, std.mem.trimEnd(u8, t.text[2..], "\r"));
                end_line = t.line;
                k += 1;
                continue;
            } else {
                break;
            }
        }

        const is_named_schema = if (const_name) |n|
            std.mem.endsWith(u8, n, "_SCHEMA")
        else
            false;
        const has_properties = std.mem.find(u8, buf.items, "\"properties\"") != null;
        if (is_named_schema or has_properties) {
            try schemas.append(allocator, .{
                .const_name = try allocator.dupe(u8, const_name orelse "schema"),
                .start_line = start_line,
                .end_line = end_line,
                .json_bytes = try buf.toOwnedSlice(allocator),
            });
        }
        i = @max(k, i + 1);
    }
    return schemas.toOwnedSlice(allocator);
}

fn extract_schema_prop_lists(
    allocator: std.mem.Allocator,
    const_name: []const u8,
    json_bytes: []const u8,
    out: *std.ArrayList(SchemaPropList),
) !void {
    var scanner = std.json.Scanner.initCompleteInput(allocator, json_bytes);
    defer scanner.deinit();

    const FrameKind = enum { object_key, object_val, array };
    const Frame = struct {
        kind: FrameKind,
        props_idx: ?usize,
    };

    var stack: [JSON_DEPTH_MAX]Frame = undefined;
    var depth: usize = 0;
    var pending_props = false;
    var lists: std.ArrayList(std.ArrayList([]const u8)) = .empty;

    while (true) {
        const tok = scanner.nextAlloc(allocator, .alloc_if_needed) catch return;
        switch (tok) {
            .end_of_document => break,
            .object_begin => {
                var p_idx: ?usize = null;
                if (pending_props) {
                    p_idx = lists.items.len;
                    try lists.append(allocator, .empty);
                    pending_props = false;
                }
                if (depth < JSON_DEPTH_MAX) {
                    stack[depth] = .{ .kind = .object_key, .props_idx = p_idx };
                }
                depth += 1;
            },
            .array_begin => {
                pending_props = false;
                if (depth < JSON_DEPTH_MAX) {
                    stack[depth] = .{ .kind = .array, .props_idx = null };
                }
                depth += 1;
            },
            .object_end, .array_end => {
                pending_props = false;
                if (depth > 0) depth -= 1;
                if (depth > 0 and depth <= JSON_DEPTH_MAX and
                    stack[depth - 1].kind == .object_val)
                {
                    stack[depth - 1].kind = .object_key;
                }
            },
            .string, .allocated_string => |s| {
                if (depth > 0 and depth <= JSON_DEPTH_MAX and
                    stack[depth - 1].kind == .object_key)
                {
                    if (stack[depth - 1].props_idx) |p_idx| {
                        if (lists.items[p_idx].items.len < SCHEMA_PROPS_MAX) {
                            try lists.items[p_idx].append(allocator, try allocator.dupe(u8, s));
                        }
                    }
                    pending_props = std.mem.eql(u8, s, "properties");
                    stack[depth - 1].kind = .object_val;
                } else {
                    pending_props = false;
                    if (depth > 0 and depth <= JSON_DEPTH_MAX and
                        stack[depth - 1].kind == .object_val)
                    {
                        stack[depth - 1].kind = .object_key;
                    }
                }
            },
            else => {
                pending_props = false;
                if (depth > 0 and depth <= JSON_DEPTH_MAX and
                    stack[depth - 1].kind == .object_val)
                {
                    stack[depth - 1].kind = .object_key;
                }
            },
        }
    }

    for (lists.items) |list| {
        if (list.items.len >= FIELD_LIST_MIN_MATCH) {
            try out.append(allocator, .{
                .const_name = const_name,
                .props = list.items,
            });
        }
    }
}

fn is_ident_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn lis_length(seq: []const usize) usize {
    if (seq.len == 0) return 0;
    var dp: [RUN_SEQ_MAX]usize = undefined;
    var best: usize = 1;
    for (seq, 0..) |val, i| {
        var cur: usize = 1;
        for (0..i) |j| {
            if (seq[j] < val and dp[j] + 1 > cur) {
                cur = dp[j] + 1;
            }
        }
        dp[i] = cur;
        if (cur > best) best = cur;
    }
    return best;
}

pub fn line_holds_field_list(
    line: []const u8,
    prop_index: *const std.StringHashMapUnmanaged(usize),
) bool {
    if (std.mem.find(u8, line, ", ") == null) return false;
    var seq: [RUN_SEQ_MAX]usize = undefined;
    var seq_len: usize = 0;

    var i: usize = 0;
    while (i < line.len) {
        if (!is_ident_char(line[i])) {
            seq_len = 0;
            i += 1;
            continue;
        }
        const start = i;
        while (i < line.len and is_ident_char(line[i])) : (i += 1) {}
        const word = line[start..i];
        if (prop_index.get(word)) |idx| {
            if (seq_len < RUN_SEQ_MAX) {
                seq[seq_len] = idx;
                seq_len += 1;
            }
            if (seq_len >= FIELD_LIST_MIN_MATCH and
                lis_length(seq[0..seq_len]) >= FIELD_LIST_MIN_MATCH)
            {
                return true;
            }
        }
        if (i + 2 <= line.len and line[i] == ',' and line[i + 1] == ' ') {
            i += 2;
        } else {
            seq_len = 0;
        }
    }
    return false;
}

fn block_holds_field_list(
    allocator: std.mem.Allocator,
    block_src: []const u8,
    prop_index: *const std.StringHashMapUnmanaged(usize),
) !bool {
    if (std.mem.find(u8, block_src, ", ") == null) return false;
    const src_z = try dupe_z(allocator, block_src);
    defer allocator.free(src_z);
    var tokenizer: std.zig.Tokenizer = .init(src_z);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        const tok = src_z[token.loc.start..token.loc.end];
        if (token.tag == .string_literal and tok.len >= 2) {
            if (std.mem.find(u8, tok, ", ") == null) continue;
            const decoded = try unescape_zig_string(allocator, tok[1 .. tok.len - 1]);
            defer allocator.free(decoded);
            if (line_holds_field_list(decoded, prop_index)) return true;
        } else if (token.tag == .multiline_string_literal_line and tok.len >= 2) {
            const body = std.mem.trimEnd(u8, tok[2..], "\r");
            if (line_holds_field_list(body, prop_index)) return true;
        }
    }
    return false;
}

const ChangedLines = struct {
    old_lines: std.ArrayList(u32) = .empty,
    new_lines: std.ArrayList(u32) = .empty,
};

fn collect_changed_lines(
    arena: std.mem.Allocator,
    diff: []const u8,
) !std.StringHashMapUnmanaged(ChangedLines) {
    var map: std.StringHashMapUnmanaged(ChangedLines) = .empty;
    var cur_path: ?[]const u8 = null;
    var old_path_hdr: ?[]const u8 = null;
    var old_line: u32 = 0;
    var new_line: u32 = 0;

    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "--- ")) {
            const prefix = "--- a/";
            old_path_hdr = if (std.mem.startsWith(u8, line, prefix))
                try arena.dupe(u8, line[prefix.len..])
            else
                null;
            cur_path = null;
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            const prefix = "+++ b/";
            const new_p: ?[]const u8 = if (std.mem.startsWith(u8, line, prefix))
                try arena.dupe(u8, line[prefix.len..])
            else
                null;
            cur_path = new_p orelse old_path_hdr;
            old_path_hdr = null;
            old_line = 0;
            new_line = 0;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            const hdr = try parse_hunk_header(line);
            old_line = hdr.old_start;
            new_line = hdr.new_start;
        } else if (line.len != 0 and (line[0] == '-' or line[0] == '+')) {
            const path = cur_path orelse continue;
            if (!std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, "_test.zig")) {
                if (line[0] == '-') old_line += 1 else new_line += 1;
                continue;
            }
            const gop = try map.getOrPut(arena, path);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            if (line[0] == '-') {
                try gop.value_ptr.old_lines.append(arena, old_line);
                old_line += 1;
            } else {
                try gop.value_ptr.new_lines.append(arena, new_line);
                new_line += 1;
            }
        }
    }
    return map;
}

fn collect_changed_schemas_in_rev(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    rev: []const u8,
    path: []const u8,
    changed: []const u32,
    seen_const: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(SchemaPropList),
) !void {
    if (changed.len == 0) return;
    const src = try git_show_optional(gpa, io, repo_dir, rev, path) orelse return;
    defer gpa.free(src);
    const blocks = try find_test_blocks(arena, src);
    const schemas = try find_schema_literals(arena, src);
    for (schemas) |schema| {
        var hit = false;
        for (changed) |ln| {
            if (ln >= schema.start_line and ln <= schema.end_line and !in_test_block(blocks, ln)) {
                hit = true;
                break;
            }
        }
        if (!hit) continue;
        const key = try arena.print("{s}:{s}:{d}", .{ path, schema.const_name, schema.start_line });
        const gop = try seen_const.getOrPut(arena, key);
        if (gop.found_existing) continue;
        try extract_schema_prop_lists(arena, schema.const_name, schema.json_bytes, out);
    }
}

fn append_extra_unique(
    arena: std.mem.Allocator,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(ExtraFilter),
    filter: []const u8,
    reason: []const u8,
) !void {
    const key = try arena.print("{s}\x00{s}", .{ filter, reason });
    const gop = try seen.getOrPut(arena, key);
    if (!gop.found_existing) {
        try out.append(arena, .{
            .filter = try arena.dupe(u8, filter),
            .reason = try arena.dupe(u8, reason),
        });
    }
}

pub fn detect_extra_filters(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
) ![]const ExtraFilter {
    return detect_extra_filters_range(arena, gpa, io, repo_dir, base, "HEAD");
}

pub fn detect_extra_filters_range(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_dir: ?[]const u8,
    base: []const u8,
    head: []const u8,
) ![]const ExtraFilter {
    const base_rev = try git_merge_base(arena, gpa, io, repo_dir, base, head);
    const diff = try git_diff_zig(arena, gpa, io, repo_dir, base, head);
    defer gpa.free(diff);

    var extras: std.ArrayList(ExtraFilter) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    // 1. Changed schema JSON literals -> tests printing their field list.
    const changed_map = try collect_changed_lines(arena, diff);
    var prop_lists: std.ArrayList(SchemaPropList) = .empty;
    var seen_schema: std.StringHashMapUnmanaged(void) = .empty;
    var cm_it = changed_map.iterator();
    while (cm_it.next()) |entry| {
        const path = entry.key_ptr.*;
        try collect_changed_schemas_in_rev(
            arena,
            gpa,
            io,
            repo_dir,
            head,
            path,
            entry.value_ptr.new_lines.items,
            &seen_schema,
            &prop_lists,
        );
        try collect_changed_schemas_in_rev(
            arena,
            gpa,
            io,
            repo_dir,
            base_rev,
            path,
            entry.value_ptr.old_lines.items,
            &seen_schema,
            &prop_lists,
        );
    }

    if (prop_lists.items.len > 0) {
        const maps = try arena.alloc(std.StringHashMapUnmanaged(usize), prop_lists.items.len);
        for (prop_lists.items, maps) |pl, *m| {
            m.* = .empty;
            for (pl.props, 0..) |prop, idx| {
                try m.put(arena, prop, idx);
            }
        }

        const ls_out = try run_git_in(
            gpa,
            io,
            repo_dir,
            &.{ "git", "ls-tree", "-r", "--name-only", "-z", head },
            DIFF_BYTES_MAX,
        );
        defer gpa.free(ls_out);
        var path_it = std.mem.tokenizeScalar(u8, ls_out, 0);
        while (path_it.next()) |path| {
            if (std.mem.startsWith(u8, path, "zig-pkg/")) continue;
            const is_zig = std.mem.endsWith(u8, path, ".zig");
            const is_td = is_testdata_path(path);
            if (!is_zig and !is_td) continue;

            const src = try git_show_optional(gpa, io, repo_dir, head, path) orelse continue;
            defer gpa.free(src);
            if (std.mem.find(u8, src, ", ") == null) continue;

            if (is_td) {
                var td_lines = std.mem.splitScalar(u8, src, '\n');
                while (td_lines.next()) |raw_line| {
                    const ln = std.mem.trimEnd(u8, raw_line, "\r");
                    for (prop_lists.items, maps) |pl, *m| {
                        if (!line_holds_field_list(ln, m)) continue;
                        var td_filters: std.ArrayList([]const u8) = .empty;
                        try add_testdata_ref_filters(
                            arena,
                            gpa,
                            io,
                            repo_dir,
                            head,
                            path,
                            &td_filters,
                        );
                        const reason = try arena.print(
                            "prints the field list of {s}",
                            .{pl.const_name},
                        );
                        for (td_filters.items) |f| {
                            try append_extra_unique(arena, &seen, &extras, f, reason);
                        }
                    }
                }
            } else {
                if (std.mem.find(u8, src, "test ") == null) continue;
                const blocks = try find_test_blocks(arena, src);
                for (blocks) |block| {
                    const name = block.name orelse continue;
                    const prefix = name_prefix(name) orelse continue;
                    const slice = src[block.start_byte..block.end_byte];
                    for (prop_lists.items, maps) |pl, *m| {
                        if (try block_holds_field_list(gpa, slice, m)) {
                            const reason = try arena.print(
                                "prints the field list of {s}",
                                .{pl.const_name},
                            );
                            try append_extra_unique(arena, &seen, &extras, prefix, reason);
                        }
                    }
                }
            }
        }
    }

    // 2. Removed or changed text literals (from Part 1) -> tests holding them.
    const text_report = try detect_text_changes_range(
        arena,
        gpa,
        io,
        repo_dir,
        base,
        head,
        diff,
    );
    for (text_report.items) |item| {
        const old_lit = item.raw_old orelse continue;
        const reason = if (item.raw_new != null)
            "holds changed text literal"
        else
            "holds removed text literal";
        var matched_filters: std.ArrayList([]const u8) = .empty;
        _ = try find_literal_in_tests(
            arena,
            gpa,
            io,
            repo_dir,
            base_rev,
            old_lit,
            &matched_filters,
        );
        _ = try find_literal_in_tests(
            arena,
            gpa,
            io,
            repo_dir,
            head,
            old_lit,
            &matched_filters,
        );
        if (item.raw_new) |new_lit| {
            _ = try find_literal_in_tests(
                arena,
                gpa,
                io,
                repo_dir,
                head,
                new_lit,
                &matched_filters,
            );
        }
        for (matched_filters.items) |f| {
            try append_extra_unique(arena, &seen, &extras, f, reason);
        }
    }

    return extras.items;
}
