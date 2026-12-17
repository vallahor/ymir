//! Compacts repetitive Zig build compiler failure output before it reaches the model.
//!
//! Multi-target `zig build` failures repeat identical compile error blocks across every failing
//! artifact (executable, unit tests, leaf test roots, UI targets) and emit multi-kilobyte
//! `failed command: /.../zig ...` lines per target. This module:
//! 1. Collapses duplicate compile blocks whose diagnostic body matches an earlier block into a
//!    single summary line naming the target (and `-Mroot=...` when present).
//! 2. Compacts long `failed command:` lines (> `FAILED_CMD_BYTES_MAX`) while preserving the
//!    compiler subcommand and `-Mroot=...` target.
//!
//! Non-Zig outputs and short `failed command:` lines are returned unchanged without allocating.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// `failed command:` lines at or below this length stay intact.
pub const FAILED_CMD_BYTES_MAX: usize = 240;
/// Maximum distinct compile diagnostic bodies tracked for deduplication in one output.
const BODIES_MAX: u32 = 256;
/// Maximum lines buffered inside one candidate compile block before flushing raw.
const BLOCK_LINES_MAX: u32 = 512;

const LineKind = enum {
    plain,
    compile_header,
    compile_end,
    failed_command,
    build_summary,
};

const PendingBlock = struct {
    /// Optional single step-name line right before `compile_line` (for example `check`).
    step_line: ?[]const u8 = null,
    compile_line: []const u8 = "",
    body_lines: std.ArrayList([]const u8) = .empty,
    end_line: []const u8 = "",
};

const BlockState = union(enum) {
    idle,
    /// Saw a candidate step-name line (for example `check`) that may precede `└─ compile ...`.
    maybe_step: []const u8,
    /// Buffering diagnostics inside a compile error block until `error: N compilation errors`.
    in_compile: PendingBlock,
    /// Immediately after a duplicate compile end, waiting to fold a following `failed command:`.
    after_compile_dup: DuplicateNotice,
};

const DuplicateNotice = struct {
    target: []const u8,
};

/// Returns `text` with duplicate Zig compile blocks collapsed and long `failed command:` lines
/// compacted. Returns `text` untouched (no allocation) when no Zig build failure markers appear.
pub fn compact(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0) return text;
    const has_failed_cmd = std.mem.find(u8, text, "failed command:") != null;
    const has_compile_errs = std.mem.find(u8, text, "compilation errors") != null;
    if (!has_failed_cmd and !has_compile_errs) return text;

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, @min(text.len, 8192));
    var seen_bodies: std.StringHashMapUnmanaged(void) = .empty;
    var state: BlockState = .idle;
    var in_summary = false;
    var changed = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    var first_line = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const kind = classify_line(line, in_summary);

        if (kind == .build_summary) {
            try flush_state(arena, &out, &state, &first_line);
            in_summary = true;
            try write_line(arena, &out, line, &first_line);
            continue;
        }

        switch (state) {
            .idle => {
                if (!in_summary and kind == .compile_header) {
                    state = .{ .in_compile = .{ .compile_line = line } };
                } else if (!in_summary and is_step_name_candidate(line)) {
                    state = .{ .maybe_step = line };
                } else if (kind == .failed_command) {
                    const compacted = try compact_failed_command(arena, line);
                    if (compacted.ptr != line.ptr) changed = true;
                    try write_line(arena, &out, compacted, &first_line);
                } else {
                    try write_line(arena, &out, line, &first_line);
                }
            },
            .maybe_step => |step_line| {
                if (kind == .compile_header) {
                    state = .{ .in_compile = .{
                        .step_line = step_line,
                        .compile_line = line,
                    } };
                } else {
                    try write_line(arena, &out, step_line, &first_line);
                    state = .idle;
                    if (is_step_name_candidate(line)) {
                        state = .{ .maybe_step = line };
                    } else if (kind == .failed_command) {
                        const compacted = try compact_failed_command(arena, line);
                        if (compacted.ptr != line.ptr) changed = true;
                        try write_line(arena, &out, compacted, &first_line);
                    } else {
                        try write_line(arena, &out, line, &first_line);
                    }
                }
            },
            .in_compile => |*block| {
                if (kind == .compile_end) {
                    block.end_line = line;
                    const body = try join_trimmed_body(arena, block.body_lines.items);
                    if (body.len > 0 and seen_bodies.contains(body)) {
                        changed = true;
                        state = .{ .after_compile_dup = .{
                            .target = compact_target_label(block.compile_line),
                        } };
                    } else {
                        if (body.len > 0 and seen_bodies.count() < BODIES_MAX) {
                            try seen_bodies.put(arena, body, {});
                        }
                        try emit_full_block(arena, &out, block.*, &first_line);
                        state = .idle;
                    }
                } else if (kind == .compile_header or
                    block.body_lines.items.len >= BLOCK_LINES_MAX)
                {
                    try emit_partial_block(arena, &out, block.*, &first_line);
                    state = if (kind == .compile_header)
                        .{ .in_compile = .{ .compile_line = line } }
                    else blk: {
                        try write_line(arena, &out, line, &first_line);
                        break :blk .idle;
                    };
                } else {
                    try block.body_lines.append(arena, line);
                }
            },
            .after_compile_dup => |notice| {
                if (std.mem.trim(u8, line, " \t").len == 0) continue;
                if (kind == .failed_command) {
                    const root = extract_root_arg(line);
                    try emit_dup_notice(arena, &out, notice.target, root, &first_line);
                    state = .idle;
                    continue;
                }
                try emit_dup_notice(arena, &out, notice.target, null, &first_line);
                state = .idle;
                if (kind == .compile_header) {
                    state = .{ .in_compile = .{ .compile_line = line } };
                } else if (is_step_name_candidate(line)) {
                    state = .{ .maybe_step = line };
                } else {
                    try write_line(arena, &out, line, &first_line);
                }
            },
        }
    }

    try flush_state(arena, &out, &state, &first_line);
    if (!changed) return text;
    return out.items;
}

fn classify_line(line: []const u8, in_summary: bool) LineKind {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "Build Summary:")) return .build_summary;
    if (std.mem.startsWith(u8, trimmed, "failed command:")) return .failed_command;
    if (in_summary) return .plain;
    if (is_compile_end(trimmed)) return .compile_end;
    if (is_compile_header(trimmed)) return .compile_header;
    return .plain;
}

fn is_compile_header(trimmed: []const u8) bool {
    const marker = if (std.mem.find(u8, trimmed, "└─ compile ")) |pos|
        pos + "└─ ".len
    else if (std.mem.find(u8, trimmed, "├─ compile ")) |pos|
        pos + "├─ ".len
    else
        return false;
    const rest = trimmed[marker..];
    return std.mem.endsWith(u8, rest, " errors") or
        std.mem.endsWith(u8, rest, " error") or
        std.mem.endsWith(u8, rest, " failure");
}

fn is_compile_end(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "error: ")) return false;
    return std.mem.endsWith(u8, trimmed, " compilation errors") or
        std.mem.endsWith(u8, trimmed, " compilation error");
}

fn is_step_name_candidate(line: []const u8) bool {
    if (line.len == 0 or line.len > 64) return false;
    if (line[0] == ' ' or line[0] == '\t' or line[0] == '[') return false;
    if (std.mem.findAny(u8, line, ": \t/") != null) return false;
    return true;
}

fn compact_target_label(compile_line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, compile_line, " \t");
    if (std.mem.find(u8, trimmed, "compile ")) |pos| {
        const after = trimmed[pos..];
        if (std.mem.find(u8, after, " debug ")) |d| return after[0..d];
        if (std.mem.find(u8, after, " release")) |r| return after[0..r];
        return after;
    }
    return trimmed;
}

fn extract_root_arg(line: []const u8) ?[]const u8 {
    const marker = "-Mroot=";
    const start = std.mem.find(u8, line, marker) orelse return null;
    const tail = line[start + marker.len ..];
    const end = std.mem.findAny(u8, tail, " \t'\"") orelse tail.len;
    if (end == 0) return null;
    return tail[0..end];
}

fn compact_failed_command(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    if (line.len <= FAILED_CMD_BYTES_MAX) return line;
    const prefix = "failed command:";
    const pos = std.mem.find(u8, line, prefix) orelse return line;
    const indent = line[0..pos];
    const rest = std.mem.trim(u8, line[pos + prefix.len ..], " \t");
    var tokens = std.mem.tokenizeAny(u8, rest, " \t");
    const exe_raw = tokens.next() orelse return line;
    const exe = std.fs.path.basename(exe_raw);
    const subcmd = tokens.next() orelse "";
    const root = extract_root_arg(rest);
    const summary = if (root) |r|
        if (subcmd.len > 0)
            try arena.print("{s}failed command: {s} {s} -Mroot={s} ... ({d} B omitted)", .{
                indent, exe, subcmd, r, line.len,
            })
        else
            try arena.print("{s}failed command: {s} -Mroot={s} ... ({d} B omitted)", .{
                indent, exe, r, line.len,
            })
    else if (subcmd.len > 0)
        try arena.print("{s}failed command: {s} {s} ... ({d} B omitted)", .{
            indent, exe, subcmd, line.len,
        })
    else
        try arena.print("{s}failed command: {s} ... ({d} B omitted)", .{
            indent, exe, line.len,
        });
    assert(summary.len < line.len);
    return summary;
}

fn join_trimmed_body(arena: Allocator, body_lines: []const []const u8) Allocator.Error![]const u8 {
    var start: usize = 0;
    while (start < body_lines.len and std.mem.trim(u8, body_lines[start], " \t").len == 0) {
        start += 1;
    }
    var end: usize = body_lines.len;
    while (end > start and std.mem.trim(u8, body_lines[end - 1], " \t").len == 0) {
        end -= 1;
    }
    if (start >= end) return "";
    return std.mem.join(arena, "\n", body_lines[start..end]);
}

fn emit_full_block(
    arena: Allocator,
    out: *std.ArrayList(u8),
    block: PendingBlock,
    first_line: *bool,
) Allocator.Error!void {
    if (block.step_line) |step| try write_line(arena, out, step, first_line);
    try write_line(arena, out, block.compile_line, first_line);
    for (block.body_lines.items) |l| try write_line(arena, out, l, first_line);
    try write_line(arena, out, block.end_line, first_line);
}

fn emit_partial_block(
    arena: Allocator,
    out: *std.ArrayList(u8),
    block: PendingBlock,
    first_line: *bool,
) Allocator.Error!void {
    if (block.step_line) |step| try write_line(arena, out, step, first_line);
    try write_line(arena, out, block.compile_line, first_line);
    for (block.body_lines.items) |l| try write_line(arena, out, l, first_line);
}

fn emit_dup_notice(
    arena: Allocator,
    out: *std.ArrayList(u8),
    target: []const u8,
    root: ?[]const u8,
    first_line: *bool,
) Allocator.Error!void {
    const line = if (root) |r|
        try arena.print("└─ {s} ({s}): same diagnostics as above", .{ target, r })
    else
        try arena.print("└─ {s}: same diagnostics as above", .{target});
    try write_line(arena, out, line, first_line);
}

fn flush_state(
    arena: Allocator,
    out: *std.ArrayList(u8),
    state: *BlockState,
    first_line: *bool,
) Allocator.Error!void {
    switch (state.*) {
        .idle => {},
        .maybe_step => |step| try write_line(arena, out, step, first_line),
        .in_compile => |block| try emit_partial_block(arena, out, block, first_line),
        .after_compile_dup => |notice| try emit_dup_notice(
            arena,
            out,
            notice.target,
            null,
            first_line,
        ),
    }
    state.* = .idle;
}

fn write_line(
    arena: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    first_line: *bool,
) Allocator.Error!void {
    if (!first_line.*) try out.append(arena, '\n');
    first_line.* = false;
    try out.appendSlice(arena, line);
}

test "zig_build_noise: collapses duplicate compile blocks and compacts long failed commands" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var long_flags: std.ArrayList(u8) = .empty;
    for (0..30) |i| try long_flags.print(arena, " -I/very/long/path/tree-sitter/lang_{d}", .{i});
    const cmd1 = try arena.print(
        "failed command: /opt/zig/zig build-exe{s} -Mroot=server/src/main.zig",
        .{long_flags.items},
    );
    const cmd2 = try arena.print(
        "failed command: /opt/zig/zig test{s} -Mroot=server/src/root.zig",
        .{long_flags.items},
    );
    const input = try arena.print(
        \\check
        \\└─ compile exe ymir-server debug native 1 errors
        \\server/src/a.zig:10:5: error: use of undeclared identifier 'raw'
        \\        if (raw.len == 0) return;
        \\            ^~~
        \\error: 1 compilation errors
        \\{s}
        \\
        \\check
        \\└─ compile test debug native 1 errors
        \\server/src/a.zig:10:5: error: use of undeclared identifier 'raw'
        \\        if (raw.len == 0) return;
        \\            ^~~
        \\error: 1 compilation errors
        \\{s}
        \\
        \\Build Summary: 10/12 steps succeeded (2 failed)
        \\check transitive failure
        \\├─ compile exe ymir-server debug native 1 errors
        \\└─ compile test debug native 1 errors
    , .{ cmd1, cmd2 });

    const compacted = try compact(arena, input);
    try testing.expect(compacted.len < input.len / 2);
    // Error line appears only once in compacted stderr.
    const err_line = "server/src/a.zig:10:5: error: use of undeclared identifier 'raw'";
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, compacted, err_line));
    // Duplicate block collapses to one summary line naming the root.
    const dup_line = "└─ compile test (server/src/root.zig): same diagnostics as above";
    try testing.expect(std.mem.find(u8, compacted, dup_line) != null);
    // First block keeps a compacted failed command line with exe, subcommand, and root.
    const cmd_prefix = "failed command: zig build-exe -Mroot=server/src/main.zig ...";
    try testing.expect(std.mem.find(u8, compacted, cmd_prefix) != null);
    // Build Summary stays intact.
    const summary = "Build Summary: 10/12 steps succeeded (2 failed)";
    try testing.expect(std.mem.find(u8, compacted, summary) != null);
}

test "zig_build_noise: keeps distinct compile errors and leaves non-zig output untouched" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const non_zig = "src/a.c:1:1: error: boom\n";
    const same = try compact(arena, non_zig);
    try testing.expectEqual(non_zig.ptr, same.ptr);

    const distinct =
        \\check
        \\└─ compile exe a debug native 1 errors
        \\src/a.zig:1:1: error: first
        \\error: 1 compilation errors
        \\
        \\check
        \\└─ compile test debug native 1 errors
        \\src/b.zig:2:2: error: second
        \\error: 1 compilation errors
    ;
    const kept = try compact(arena, distinct);
    try testing.expect(std.mem.find(u8, kept, "src/a.zig:1:1: error: first") != null);
    try testing.expect(std.mem.find(u8, kept, "src/b.zig:2:2: error: second") != null);
}
