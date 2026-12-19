//! Failure-line extraction for `steps{}` lane rows and check reports.
//! Extracts the first compiler `error:` lines with their attached `note:` lines, followed by
//! failed test names, bounded at `FAILURE_LINES_MAX` lines.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Most failure lines extracted from a failed command's output.
pub const FAILURE_LINES_MAX: usize = 40;
/// Most input lines scanned when extracting failure lines.
pub const SCAN_LINES_MAX: usize = 100_000;
/// Context lines included before and after a failing source line (`±10` lines).
pub const SNIPPET_CONTEXT_LINES: u32 = 10;
/// Most unique source locations rendered with inline context per diagnostic report.
pub const SNIPPET_MAX: usize = 4;
/// Total byte cap across all attached source snippets so failure reports stay lean.
pub const SNIPPET_BYTES_MAX: usize = 4096;
pub const SNIPPET_FILE_BYTES_MAX: usize = 512 * 1024;
/// Longest rendered source line inside a snippet before UTF-8-safe clipping.
pub const SNIPPET_LINE_BYTES_MAX: usize = 240;

/// Extracted compiler errors (with attached notes) and failed test names.
pub const Block = struct {
    lines: []const []const u8,
    errors: u32,
    failed_tests: u32,
};

/// A `path:line` source location parsed from a compiler diagnostic or stack frame.
pub const FileLine = struct {
    path: []const u8,
    line: u32,
};

pub const RenderedWindow = struct {
    path: []const u8,
    from: u32,
    to: u32,
};

/// Returns `raw_path` relative to `clean_root`, or null if outside checkout or unsafe.
fn checkout_rel_path(clean_root: []const u8, raw_path: []const u8) ?[]const u8 {
    if (clean_root.len == 0 or raw_path.len == 0) return null;
    if (std.mem.findScalar(u8, raw_path, 0) != null) return null;
    if (std.mem.findScalar(u8, raw_path, '\\') != null) return null;
    var rel = raw_path;
    if (std.fs.path.isAbsolute(rel)) {
        if (!std.mem.startsWith(u8, rel, clean_root)) return null;
        if (rel.len <= clean_root.len or rel[clean_root.len] != '/') return null;
        rel = rel[clean_root.len + 1 ..];
    }
    while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
    if (rel.len == 0 or rel[0] == '/') return null;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return null;
    }
    return rel;
}

fn within_root(real_root: []const u8, real_file: []const u8) bool {
    if (!std.mem.startsWith(u8, real_file, real_root)) return false;
    if (real_file.len <= real_root.len) return false;
    if (std.mem.eql(u8, real_root, "/")) return true;
    return real_file[real_root.len] == '/';
}

fn clip_utf8(line: []const u8, max_bytes: usize) []const u8 {
    if (line.len <= max_bytes) return line;
    var k = max_bytes;
    while (k > 0 and (line[k] & 0xC0) == 0x80) k -= 1;
    return line[0..k];
}

/// Formats bounded `±SNIPPET_CONTEXT_LINES` source snippets for project-checkout `locations`.
/// Deduplicates overlapping windows and caps total emitted bytes at `SNIPPET_BYTES_MAX`.
pub fn format_snippets(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    locations: []const FileLine,
) Allocator.Error![]const u8 {
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0 or locations.len == 0) return "";
    var root_dir = std.Io.Dir.cwd().openDir(io, clean_root, .{}) catch return "";
    defer root_dir.close(io);
    const real_root_raw = root_dir.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    const real_root = if (real_root_raw.len > 1)
        std.mem.trimEnd(u8, real_root_raw, "/")
    else
        real_root_raw;

    var out: std.ArrayList(u8) = .empty;
    var windows: [SNIPPET_MAX]RenderedWindow = undefined;
    var window_count: usize = 0;

    for (locations) |loc| {
        if (window_count >= SNIPPET_MAX or out.items.len >= SNIPPET_BYTES_MAX) break;
        if (loc.line == 0) continue;
        const rel = checkout_rel_path(clean_root, loc.path) orelse
            checkout_rel_path(real_root, loc.path) orelse continue;

        var covered = false;
        for (windows[0..window_count]) |w| {
            if (std.mem.eql(u8, w.path, rel) and loc.line >= w.from and loc.line <= w.to) {
                covered = true;
                break;
            }
        }
        if (covered) continue;

        const real_file = root_dir.realPathFileAlloc(io, rel, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!within_root(real_root, real_file)) continue;

        const data = root_dir.readFileAlloc(
            io,
            rel,
            arena,
            .limited(SNIPPET_FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (data.len == 0) continue;
        // Skip binary files.
        const probe = data[0..@min(data.len, 1024)];
        if (std.mem.findScalar(u8, probe, 0) != null) continue;

        const from: u32 = if (loc.line > SNIPPET_CONTEXT_LINES)
            loc.line - SNIPPET_CONTEXT_LINES
        else
            1;
        const to: u32 = loc.line +| SNIPPET_CONTEXT_LINES;

        var block: std.ArrayList(u8) = .empty;
        var line_no: u32 = 0;
        var first_kept: u32 = 0;
        var last_kept: u32 = 0;
        const body = if (data.len > 0 and data[data.len - 1] == '\n')
            data[0 .. data.len - 1]
        else
            data;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |raw_line| {
            line_no += 1;
            if (line_no < from) continue;
            if (line_no > to) break;
            const trimmed_cr = std.mem.trimEnd(u8, raw_line, "\r");
            const shown = clip_utf8(trimmed_cr, SNIPPET_LINE_BYTES_MAX);
            const marker: u8 = if (line_no == loc.line) '>' else ' ';
            try block.print(arena, "\n{c}{d:>5} | {s}", .{ marker, line_no, shown });
            if (shown.len < trimmed_cr.len) try block.appendSlice(arena, "...");
            if (first_kept == 0) first_kept = line_no;
            last_kept = line_no;
        }
        if (first_kept == 0 or loc.line > last_kept) continue;

        const header = try arena.print(
            "{s}--- {s}:{d} (lines {d}-{d}) ---",
            .{ if (out.items.len > 0) "\n" else "", rel, loc.line, first_kept, last_kept },
        );
        if (out.items.len + header.len + block.items.len > SNIPPET_BYTES_MAX) {
            if (out.items.len > 0) break;
            // Even a single snippet exceeds the total cap: trim cleanly at a line break.
            const avail = SNIPPET_BYTES_MAX -| header.len;
            var cut = @min(block.items.len, avail);
            if (std.mem.findScalarLast(u8, block.items[0..cut], '\n')) |nl| cut = nl;
            if (cut == 0) break;
            const kept_count: u32 = @intCast(std.mem.count(u8, block.items[0..cut], "\n"));
            if (kept_count == 0) break;
            const actual_last: u32 = first_kept + kept_count - 1;
            const cut_header = try arena.print(
                "{s}--- {s}:{d} (lines {d}-{d}) ---",
                .{ if (out.items.len > 0) "\n" else "", rel, loc.line, first_kept, actual_last },
            );
            try out.appendSlice(arena, cut_header);
            try out.appendSlice(arena, block.items[0..cut]);
            windows[window_count] = .{ .path = rel, .from = first_kept, .to = actual_last };
            window_count += 1;
            break;
        }
        try out.appendSlice(arena, header);
        try out.appendSlice(arena, block.items);
        windows[window_count] = .{ .path = rel, .from = first_kept, .to = last_kept };
        window_count += 1;
    }
    return out.items;
}

/// Parses `--- <path>:<line> (lines <from>-<to>) ---` headers emitted by `format_snippets`
/// so callers (e.g. session read-state) can authorize the exact rendered source windows.
pub fn parse_rendered_windows(
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const RenderedWindow {
    if (text.len == 0) return &.{};
    var out: std.ArrayList(RenderedWindow) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    const max_windows = SNIPPET_MAX * 4;
    while (it.next()) |raw_line| {
        if (out.items.len >= max_windows) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "--- ")) continue;
        if (!std.mem.endsWith(u8, line, ") ---")) continue;
        const inner = line["--- ".len .. line.len - ") ---".len];
        const marker = " (lines ";
        const split_at = std.mem.findLast(u8, inner, marker) orelse continue;
        const loc_part = inner[0..split_at];
        const range_part = inner[split_at + marker.len ..];
        const colon = std.mem.findScalarLast(u8, loc_part, ':') orelse continue;
        const path = loc_part[0..colon];
        // Never accept absolute, Windows-separator, NUL, or parent-traversal paths.
        if (path.len == 0 or path[0] == '/' or std.mem.findScalar(u8, path, 0) != null or
            std.mem.findScalar(u8, path, '\\') != null) continue;
        var has_parent = false;
        var segs = std.mem.splitScalar(u8, path, '/');
        while (segs.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) {
                has_parent = true;
                break;
            }
        }
        if (has_parent) continue;
        _ = std.fmt.parseInt(u32, loc_part[colon + 1 ..], 10) catch continue;
        const dash = std.mem.findScalar(u8, range_part, '-') orelse continue;
        const from = std.fmt.parseInt(u32, range_part[0..dash], 10) catch continue;
        const to = std.fmt.parseInt(u32, range_part[dash + 1 ..], 10) catch continue;
        if (from == 0 or to < from) continue;
        try out.append(arena, .{ .path = path, .from = from, .to = to });
    }
    return out.items;
}

/// Returns true iff `rel_path` resolves canonically inside `root` (blocks symlinks & traversal).
pub fn is_within_checkout(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    rel_path: []const u8,
) Allocator.Error!bool {
    const clean_root = std.mem.trimEnd(u8, root, "/");
    if (clean_root.len == 0 or rel_path.len == 0) return false;
    const rel = checkout_rel_path(clean_root, rel_path) orelse return false;
    var root_dir = std.Io.Dir.cwd().openDir(io, clean_root, .{}) catch return false;
    defer root_dir.close(io);
    const real_root_raw = root_dir.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const real_root = if (real_root_raw.len > 1)
        std.mem.trimEnd(u8, real_root_raw, "/")
    else
        real_root_raw;
    const real_file = root_dir.realPathFileAlloc(io, rel, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return within_root(real_root, real_file);
}

/// Extracts `path:line` locations from failure text and formats bounded checkout snippets.
pub fn snippets_of_text(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    text: []const u8,
) Allocator.Error![]const u8 {
    const lines = try failure_lines_of_text(arena, text);
    var locs: [FAILURE_LINES_MAX]FileLine = undefined;
    var count: usize = 0;
    for (lines) |line| {
        if (count >= FAILURE_LINES_MAX) break;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (parse_file_line(trimmed)) |loc| {
            locs[count] = loc;
            count += 1;
        }
    }
    return format_snippets(arena, io, root, locs[0..count]);
}

const LocKind = enum { err, note };

const LocMatch = struct {
    kind: LocKind,
    loc: []const u8,
    msg: []const u8,
};

/// Parses compiler `error:` lines with their `note:` lines, then failed test names, from clean
/// output text. Returns an empty block when the output holds neither.
pub fn parse_block(arena: Allocator, text: []const u8) Allocator.Error!Block {
    var err_lines: std.ArrayList([]const u8) = .empty;
    var test_lines: std.ArrayList([]const u8) = .empty;
    var errors: u32 = 0;
    var failed_tests: u32 = 0;
    var in_error = false;
    var in_test_fail = false;
    var last_error_loc: []const u8 = "";

    var it = std.mem.splitScalar(u8, text, '\n');
    var scanned: usize = 0;
    while (it.next()) |raw| {
        if (scanned >= SCAN_LINES_MAX) break;
        scanned += 1;
        const trimmed = std.mem.trim(u8, raw, "\r \t");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, "[stderr]")) continue;

        // Skip Zig build summary wrapper lines; they repeat the build step failure.
        if (std.mem.startsWith(u8, trimmed, "Build Summary:") or
            std.mem.startsWith(u8, trimmed, "error: the following "))
        {
            in_error = false;
            in_test_fail = false;
            last_error_loc = "";
            continue;
        }

        if (try failed_test_line(arena, trimmed)) |fail_line| {
            in_error = false;
            in_test_fail = true;
            last_error_loc = "";
            failed_tests += 1;
            if (test_lines.items.len < FAILURE_LINES_MAX) {
                try test_lines.append(arena, fail_line);
            }
            continue;
        }

        if (in_error) {
            if (std.mem.startsWith(u8, trimmed, "note: ")) {
                if (err_lines.items.len < FAILURE_LINES_MAX) {
                    try err_lines.append(arena, try arena.print("  {s}", .{trimmed}));
                }
                continue;
            }
            if (parse_loc_kind(trimmed)) |matched| {
                if (matched.kind == .note) {
                    if (err_lines.items.len < FAILURE_LINES_MAX) {
                        const line = if (last_error_loc.len > 0 and
                            std.mem.eql(u8, matched.loc, last_error_loc))
                            try arena.print("  note: {s}", .{matched.msg})
                        else
                            try arena.print("  {s}", .{trimmed});
                        try err_lines.append(arena, line);
                    }
                    continue;
                }
            }
        }

        const indented = raw.len > 0 and (raw[0] == ' ' or raw[0] == '\t');
        if (!(in_test_fail and indented)) {
            if (parse_loc_kind(trimmed)) |matched| {
                if (matched.kind == .err) {
                    in_error = true;
                    in_test_fail = false;
                    last_error_loc = matched.loc;
                    errors += 1;
                    if (err_lines.items.len < FAILURE_LINES_MAX) {
                        try err_lines.append(arena, trimmed);
                    }
                    continue;
                }
            }
        }

        if (std.mem.startsWith(u8, trimmed, "error[") and
            std.mem.find(u8, trimmed, "]: ") != null)
        {
            in_error = true;
            in_test_fail = false;
            last_error_loc = "";
            errors += 1;
            if (err_lines.items.len < FAILURE_LINES_MAX) {
                try err_lines.append(arena, trimmed);
            }
            continue;
        }

        if (!indented and !in_test_fail and std.mem.startsWith(u8, trimmed, "error: ")) {
            in_error = true;
            in_test_fail = false;
            last_error_loc = "";
            errors += 1;
            if (err_lines.items.len < FAILURE_LINES_MAX) {
                try err_lines.append(arena, trimmed);
            }
            continue;
        }
    }

    if (err_lines.items.len == 0 and test_lines.items.len == 0) {
        return .{ .lines = &.{}, .errors = 0, .failed_tests = 0 };
    }

    var combined: std.ArrayList([]const u8) = .empty;
    for (err_lines.items) |line| {
        if (combined.items.len >= FAILURE_LINES_MAX) break;
        try combined.append(arena, line);
    }
    for (test_lines.items) |line| {
        if (combined.items.len >= FAILURE_LINES_MAX) break;
        try combined.append(arena, line);
    }
    return .{
        .lines = combined.items,
        .errors = errors,
        .failed_tests = failed_tests,
    };
}

/// Failure lines from a failed step's output, capped at `FAILURE_LINES_MAX`.
/// Uses the structured compiler/test parser when it finds errors or failed tests, and falls
/// back to non-empty output lines otherwise (for example `zig fmt --check` or a refusal).
pub fn failure_lines_of_text(
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const []const u8 {
    const block = try parse_block(arena, text);
    if (block.lines.len > 0) return block.lines;

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var scanned: usize = 0;
    while (it.next()) |raw| {
        if (scanned >= SCAN_LINES_MAX or lines.items.len >= FAILURE_LINES_MAX) break;
        scanned += 1;
        const trimmed = std.mem.trim(u8, raw, "\r \t");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, "[stderr]")) continue;
        try lines.append(arena, trimmed);
    }
    return lines.items;
}

fn failed_test_line(arena: Allocator, trimmed: []const u8) Allocator.Error!?[]const u8 {
    // Zig build test: `error: 'MODULE.test.NAME' failed:`
    if (std.mem.startsWith(u8, trimmed, "error: '") and
        std.mem.endsWith(u8, trimmed, "' failed:"))
    {
        const full = trimmed["error: '".len .. trimmed.len - "' failed:".len];
        if (full.len == 0) return null;
        return try arena.print("FAIL {s}", .{short_test_name(full)});
    }
    // Direct zig test: `1/2 MODULE.test.NAME...FAIL (TestExpectedEqual)`
    if (std.mem.find(u8, trimmed, "...FAIL")) |fail_at| {
        const prefix = trimmed[0..fail_at];
        if (std.mem.cutScalar(u8, prefix, ' ')) |parts| {
            if (is_ratio(parts[0]) and parts[1].len > 0) {
                return try arena.print("FAIL {s}", .{short_test_name(parts[1])});
            }
        }
    }
    // Generic / custom runner: `FAIL <name>`
    if (std.mem.startsWith(u8, trimmed, "FAIL ") and trimmed.len > "FAIL ".len) {
        return trimmed;
    }
    // Go test: `--- FAIL: TestName (0.00s)`
    if (std.mem.startsWith(u8, trimmed, "--- FAIL: ") and trimmed.len > "--- FAIL: ".len) {
        return try arena.print("FAIL {s}", .{trimmed["--- FAIL: ".len..]});
    }
    return null;
}

fn short_test_name(full: []const u8) []const u8 {
    if (std.mem.find(u8, full, ".test.")) |cut| {
        const after = full[cut + ".test.".len ..];
        if (after.len > 0) return after;
    }
    if (std.mem.startsWith(u8, full, "test.") and full.len > "test.".len) {
        return full["test.".len..];
    }
    return full;
}

fn is_ratio(token: []const u8) bool {
    const left, const right = std.mem.cutScalar(u8, token, '/') orelse return false;
    return is_digits(left) and is_digits(right);
}

fn is_digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn pathish(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c == ' ' or c == '\t') return false;
    }
    return std.mem.findAny(u8, s, "./\\") != null;
}

fn leading_digits(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    return i;
}

/// Extracts a leading `path:line[:col]: ...` or Odin `path(line:col) ...` location.
pub fn parse_file_line(trimmed: []const u8) ?FileLine {
    if (std.mem.findScalar(u8, trimmed, '(')) |paren| {
        if (paren > 0 and pathish(trimmed[0..paren])) {
            const after_open = trimmed[paren + 1 ..];
            const line_len = leading_digits(after_open);
            if (line_len > 0 and line_len < after_open.len and after_open[line_len] == ':') {
                const after_colon = after_open[line_len + 1 ..];
                const col_len = leading_digits(after_colon);
                const rest = after_colon[col_len..];
                if (col_len > 0 and std.mem.startsWith(u8, rest, ") ")) {
                    const line_num = std.fmt.parseInt(u32, after_open[0..line_len], 10) catch
                        return null;
                    if (line_num == 0) return null;
                    return .{ .path = trimmed[0..paren], .line = line_num };
                }
            }
        }
    }

    const search_from: usize = if (trimmed.len >= 2 and
        std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':') 2 else 0;
    const c1 = std.mem.findScalarPos(u8, trimmed, search_from, ':') orelse return null;
    if (c1 == 0 or !pathish(trimmed[0..c1])) return null;
    const after_c1 = trimmed[c1 + 1 ..];
    const line_len = leading_digits(after_c1);
    if (line_len == 0) return null;
    var pos = c1 + 1 + line_len;
    if (pos < trimmed.len and trimmed[pos] == ':') {
        const col_len = leading_digits(trimmed[pos + 1 ..]);
        if (col_len > 0) pos += 1 + col_len;
    }
    if (pos < trimmed.len and !std.mem.startsWith(u8, trimmed[pos..], ": ")) return null;
    const line_num = std.fmt.parseInt(u32, after_c1[0..line_len], 10) catch return null;
    if (line_num == 0) return null;
    return .{ .path = trimmed[0..c1], .line = line_num };
}

/// Parses `path:line[:col]: (error|fatal error|note): msg` and Odin `path(line:col) Error: msg`.
fn parse_loc_kind(trimmed: []const u8) ?LocMatch {
    // Odin: `path(line:col) Error: msg`
    if (std.mem.findScalar(u8, trimmed, '(')) |paren| {
        if (paren > 0 and pathish(trimmed[0..paren])) {
            const after_open = trimmed[paren + 1 ..];
            const line_len = leading_digits(after_open);
            if (line_len > 0 and line_len < after_open.len and after_open[line_len] == ':') {
                const after_colon = after_open[line_len + 1 ..];
                const col_len = leading_digits(after_colon);
                const rest = after_colon[col_len..];
                if (col_len > 0 and std.mem.startsWith(u8, rest, ") Error: ")) {
                    const loc_end = paren + 1 + line_len + 1 + col_len + 1;
                    return .{
                        .kind = .err,
                        .loc = trimmed[0..loc_end],
                        .msg = rest[") Error: ".len..],
                    };
                }
            }
        }
    }

    const search_from: usize = if (trimmed.len >= 2 and
        std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':') 2 else 0;
    const c1 = std.mem.findScalarPos(u8, trimmed, search_from, ':') orelse return null;
    if (c1 == 0 or !pathish(trimmed[0..c1])) return null;
    const after_c1 = trimmed[c1 + 1 ..];
    const line_len = leading_digits(after_c1);
    if (line_len == 0) return null;
    var pos = c1 + 1 + line_len;
    if (pos < trimmed.len and trimmed[pos] == ':') {
        const col_len = leading_digits(trimmed[pos + 1 ..]);
        if (col_len > 0) pos += 1 + col_len;
    }
    const loc = trimmed[0..pos];
    const rest = trimmed[pos..];
    if (!std.mem.startsWith(u8, rest, ": ")) return null;
    const msg = rest[2..];
    if (std.mem.startsWith(u8, msg, "error: ")) {
        return .{ .kind = .err, .loc = loc, .msg = msg["error: ".len..] };
    }
    if (std.mem.startsWith(u8, msg, "fatal error: ")) {
        return .{ .kind = .err, .loc = loc, .msg = msg["fatal error: ".len..] };
    }
    if (std.mem.startsWith(u8, msg, "note: ")) {
        return .{ .kind = .note, .loc = loc, .msg = msg["note: ".len..] };
    }
    return null;
}

const testing = std.testing;

test "failure_lines: compiler errors with notes and failed tests in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sample =
        "ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'\n" ++
        "    const x: u32 = len;\n" ++
        "                   ^~~\n" ++
        "ui/ymui/kit/menu.zig:412:17: note: unsigned 64-bit int cannot represent " ++
        "all possible unsigned 32-bit values\n" ++
        "error: 'kit.test.kit: Menu type-ahead' failed:\n" ++
        "  /tmp/testing.zig:10:5: error: TestExpectedEqual\n" ++
        "ui/ymui/kit/menu.zig:455:9: error: unused local constant\n" ++
        "server/src/other.zig:12:3: note: declared here\n" ++
        "error: the following command failed with 2 compilation errors:\n" ++
        "Build Summary: 0/2 steps succeeded; 1 failed\n";

    const block = try parse_block(arena, sample);
    try testing.expectEqual(@as(u32, 2), block.errors);
    try testing.expectEqual(@as(u32, 1), block.failed_tests);
    try testing.expectEqual(@as(usize, 5), block.lines.len);
    try testing.expectEqualStrings(
        "ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'",
        block.lines[0],
    );
    try testing.expectEqualStrings(
        "  note: unsigned 64-bit int cannot represent all possible unsigned 32-bit values",
        block.lines[1],
    );
    try testing.expectEqualStrings(
        "ui/ymui/kit/menu.zig:455:9: error: unused local constant",
        block.lines[2],
    );
    try testing.expectEqualStrings(
        "  server/src/other.zig:12:3: note: declared here",
        block.lines[3],
    );
    try testing.expectEqualStrings("FAIL kit: Menu type-ahead", block.lines[4]);
}

test "failure_lines: non-compiler text returns empty block and falls back for steps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = "[stderr]\nsrc/lib.zig\n";
    const block = try parse_block(arena, plain);
    try testing.expectEqual(@as(usize, 0), block.lines.len);

    const step_lines = try failure_lines_of_text(arena, plain);
    try testing.expectEqual(@as(usize, 1), step_lines.len);
    try testing.expectEqualStrings("src/lib.zig", step_lines[0]);
}

test "failure_lines: caps output at FAILURE_LINES_MAX" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..60) |i| {
        try buf.print(arena, "src/a.zig:{d}:1: error: e{d}\n", .{ i + 1, i });
    }
    const block = try parse_block(arena, buf.items);
    try testing.expectEqual(@as(u32, 60), block.errors);
    try testing.expectEqual(FAILURE_LINES_MAX, block.lines.len);
}

test "failure_lines: parse_file_line extracts compiler and stack trace locations" {
    const comp = parse_file_line("server/src/a.zig:42:17: error: bad type").?;
    try testing.expectEqualStrings("server/src/a.zig", comp.path);
    try testing.expectEqual(@as(u32, 42), comp.line);

    const trace = parse_file_line("src/foo.zig:10:5: 0x1004 in test.bar (test)").?;
    try testing.expectEqualStrings("src/foo.zig", trace.path);
    try testing.expectEqual(@as(u32, 10), trace.line);

    const plain = parse_file_line("src/foo.zig:7").?;
    try testing.expectEqualStrings("src/foo.zig", plain.path);
    try testing.expectEqual(@as(u32, 7), plain.line);

    try testing.expectEqual(@as(?FileLine, null), parse_file_line("Build Summary: 0/1"));
    try testing.expectEqual(@as(?FileLine, null), parse_file_line("src/foo.zig:0: error: x"));
}

test "failure_lines: format_snippets attaches bounded context and rejects outside paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..31) |i| {
        try content.print(arena, "const line_{d} = {d};\n", .{ i, i });
    }
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = content.items });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // Renders ±10 lines around line 15, deduplicates line 17 inside the same window, and
    // ignores paths escaping the project checkout.
    const rendered = try format_snippets(arena, testing.io, root, &.{
        .{ .path = "../outside.zig", .line = 1 },
        .{ .path = "/etc/passwd", .line = 1 },
        .{ .path = "src/a.zig", .line = 15 },
        .{ .path = "src/a.zig", .line = 17 },
    });
    try testing.expect(std.mem.find(u8, rendered, "--- src/a.zig:15 (lines 5-25) ---") != null);
    try testing.expect(std.mem.find(u8, rendered, ">   15 | const line_15 = 15;") != null);
    try testing.expect(std.mem.find(u8, rendered, "     5 | const line_5 = 5;") != null);
    try testing.expect(std.mem.find(u8, rendered, "    25 | const line_25 = 25;") != null);
    try testing.expect(std.mem.find(u8, rendered, "     4 | const line_4 = 4;") == null);
    try testing.expect(std.mem.find(u8, rendered, "    26 | const line_26 = 26;") == null);
    try testing.expect(std.mem.find(u8, rendered, "src/a.zig:17") == null);
    try testing.expect(std.mem.find(u8, rendered, "passwd") == null);
    try testing.expect(rendered.len <= SNIPPET_BYTES_MAX);
}

test "failure_lines: parse_rendered_windows extracts rendered path and line ranges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\failed: 1 of 2
        \\--- /etc/passwd:1 (lines 1-5) ---
        \\--- ../escape.zig:1 (lines 1-5) ---
        \\--- src/agent/api_events_test.odin:294 (lines 284-296) ---
        \\>  294 | expect(x)
        \\--- src/runner/runner.zig:12 (lines 2-22) ---
        \\>   12 | try ok();
        \\--- invalid header ---
    ;
    const wins = try parse_rendered_windows(arena, text);
    try testing.expectEqual(@as(usize, 2), wins.len);
    try testing.expectEqualStrings("src/agent/api_events_test.odin", wins[0].path);
    try testing.expectEqual(@as(u32, 284), wins[0].from);
    try testing.expectEqual(@as(u32, 296), wins[0].to);
    try testing.expectEqualStrings("src/runner/runner.zig", wins[1].path);
    try testing.expectEqual(@as(u32, 2), wins[1].from);
    try testing.expectEqual(@as(u32, 22), wins[1].to);
}
