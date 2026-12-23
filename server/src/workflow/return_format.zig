//! Compact `<= 4 KiB` workflow completion payload formatter using TOON 4.4 conventions.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const model_text = @import("../harness/model_text.zig");
const journal = @import("journal.zig");

/// Strict upper bound in bytes for formatted workflow completion payloads.
pub const RETURN_CAP_BYTES: usize = 4096;
/// Maximum number of phase rows rendered in the phases table before summarizing.
pub const PHASES_SHOWN_MAX: usize = 24;
/// Maximum bytes spent on phase rows when a result or error payload follows.
pub const PHASES_BUDGET_WITH_PAYLOAD: usize = 1536;
/// Maximum bytes spent on phase rows when no result or error payload follows.
pub const PHASES_BUDGET_ALONE: usize = 2816;
/// Maximum characters kept for a commit hash prefix in the revision line.
pub const SHORT_COMMIT_MAX: usize = 12;
/// Maximum recursion depth when converting structured JSON results to TOON.
pub const JSON_DEPTH_MAX: u32 = 16;
/// Maximum bytes rendered before handing off to truncation.
pub const RENDER_SOFT_CAP: usize = 256 * 1024;
/// Maximum bytes of `run_id` embedded inside `query{}` pointers.
pub const RUN_ID_DISPLAY_MAX: usize = 128;
/// Maximum number of `check` notes rendered; the newest stay.
pub const CHECK_NOTES_MAX: usize = 4;

/// Closed terminal status set for formatted workflow completion payloads.
pub const ReturnStatus = enum {
    done,
    failed,
    blocked,
    cancelled,
};

/// Closed output format selector for workflow returns.
pub const ReturnFormat = enum {
    raw,
    compact_toon,
};

/// Input fields for formatting a workflow completion payload.
pub const FormatInput = struct {
    run_id: []const u8,
    name: []const u8 = "",
    status: ReturnStatus,
    cause: []const u8 = "",
    source_revision: []const u8 = "",
    enqueued_commit: []const u8 = "",
    steps: []const journal.Step = &.{},
    result: []const u8 = "",
    err: []const u8 = "",
};

/// Formats a workflow completion summary, phase table, and compact TOON payload.
/// Guarantees `out.len <= RETURN_CAP_BYTES` and valid UTF-8 truncation boundaries.
pub fn format_completion(gpa: Allocator, input: FormatInput) Allocator.Error![]u8 {
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try write_summary_line(w, input);
    try write_revision_line(w, input.source_revision, input.enqueued_commit);
    try write_check_notes(gpa, w, input.steps);
    try write_phases_section(gpa, w, input);

    if (input.err.len > 0) {
        write_all(w, "\nerror: ") catch return error.OutOfMemory;
        model_text.raw(w, input.err) catch return error.OutOfMemory;
    } else if (input.result.len > 0) {
        try write_result_section(gpa, w, input.result);
    }

    const out = try cap_payload(gpa, input.run_id, aw.written());
    assert(out.len <= RETURN_CAP_BYTES);
    return out;
}

/// Caps `text` to `RETURN_CAP_BYTES` on a valid UTF-8 codepoint boundary.
/// When truncated, appends an explicit truncation marker naming omitted bytes and `query{}`.
pub fn cap_payload(gpa: Allocator, run_id: []const u8, text: []const u8) Allocator.Error![]u8 {
    if (text.len <= RETURN_CAP_BYTES) {
        const copy = try gpa.dupe(u8, text);
        assert(copy.len <= RETURN_CAP_BYTES);
        return copy;
    }

    var id_buf: [RUN_ID_DISPLAY_MAX]u8 = undefined;
    const safe_id = sanitize_query_id(run_id, &id_buf);

    var trial_buf: [320]u8 = undefined;
    const trial_suffix = format_truncation_suffix(&trial_buf, text.len, safe_id);
    assert(trial_suffix.len < RETURN_CAP_BYTES);

    const max_prefix = RETURN_CAP_BYTES - trial_suffix.len;
    const keep_len = utf8_floor_boundary(text, @min(text.len, max_prefix));
    const omitted = text.len - keep_len;

    var final_buf: [320]u8 = undefined;
    const final_suffix = format_truncation_suffix(&final_buf, omitted, safe_id);
    assert(keep_len + final_suffix.len <= RETURN_CAP_BYTES);

    const out = try gpa.alloc(u8, keep_len + final_suffix.len);
    @memcpy(out[0..keep_len], text[0..keep_len]);
    @memcpy(out[keep_len..], final_suffix);
    assert(out.len <= RETURN_CAP_BYTES);
    return out;
}

fn status_name(status: ReturnStatus) []const u8 {
    return switch (status) {
        .done => "done",
        .failed => "failed",
        .blocked => "blocked",
        .cancelled => "cancelled",
    };
}

fn write_summary_line(w: *Writer, input: FormatInput) Allocator.Error!void {
    var done_count: usize = 0;
    for (input.steps) |step| {
        switch (step.state) {
            .done => done_count += 1,
            .pending, .running, .failed => {},
        }
    }

    write_all(w, "summary: workflow ") catch return error.OutOfMemory;
    if (input.name.len > 0) {
        model_text.raw(w, input.name) catch return error.OutOfMemory;
        write_all(w, " (") catch return error.OutOfMemory;
        model_text.raw(w, input.run_id) catch return error.OutOfMemory;
        write_all(w, ") ") catch return error.OutOfMemory;
    } else {
        model_text.raw(w, input.run_id) catch return error.OutOfMemory;
        write_all(w, " ") catch return error.OutOfMemory;
    }

    w.print(
        "{s} ({d}/{d} phases",
        .{ status_name(input.status), done_count, input.steps.len },
    ) catch return error.OutOfMemory;

    if (input.cause.len > 0) {
        write_all(w, ", cause ") catch return error.OutOfMemory;
        model_text.raw(w, input.cause) catch return error.OutOfMemory;
    }
    write_all(w, ")") catch return error.OutOfMemory;
}

fn write_revision_line(
    w: *Writer,
    source_revision: []const u8,
    enqueued_commit: []const u8,
) Allocator.Error!void {
    const src = std.mem.trim(u8, source_revision, " \t\r\n");
    const com = std.mem.trim(u8, enqueued_commit, " \t\r\n");
    if (src.len == 0 and com.len == 0) return;

    write_all(w, "\nrevision: ") catch return error.OutOfMemory;
    if (src.len > 0) {
        model_text.raw(w, short_if_sha(src)) catch return error.OutOfMemory;
    }
    if (com.len > 0) {
        if (src.len > 0) write_all(w, " ") catch return error.OutOfMemory;
        const short_com = com[0..utf8_floor_boundary(com, @min(com.len, SHORT_COMMIT_MAX))];
        model_text.raw(w, short_com) catch return error.OutOfMemory;
    }
}

/// One line per `check` step that failed or was skipped, so the parent sees it without a query.
fn write_check_notes(gpa: Allocator, w: *Writer, steps: []const journal.Step) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var notes: std.ArrayList([]const u8) = .empty;
    for (steps) |step| {
        if (step.verb != .check or step.state != .done) continue;
        const note = try journal.check_note(arena_state.allocator(), step.n, step.result orelse "");
        if (note.len > 0) try notes.append(arena_state.allocator(), note);
    }
    for (notes.items[notes.items.len -| CHECK_NOTES_MAX..]) |note| {
        write_all(w, "\n") catch return error.OutOfMemory;
        model_text.raw(w, note) catch return error.OutOfMemory;
    }
}

fn write_phases_section(
    gpa: Allocator,
    w: *Writer,
    input: FormatInput,
) Allocator.Error!void {
    if (input.steps.len == 0) return;

    const has_payload = input.err.len > 0 or input.result.len > 0;
    const budget: usize = if (has_payload) PHASES_BUDGET_WITH_PAYLOAD else PHASES_BUDGET_ALONE;
    const max_rows = @min(input.steps.len, PHASES_SHOWN_MAX);

    var rows_aw: Writer.Allocating = .init(gpa);
    defer rows_aw.deinit();
    var row_tmp: Writer.Allocating = .init(gpa);
    defer row_tmp.deinit();

    var shown: usize = 0;
    for (input.steps[0..max_rows]) |step| {
        row_tmp.clearRetainingCapacity();
        try write_phase_row(&row_tmp.writer, step);
        const row_bytes = row_tmp.written();
        if (shown > 0 and rows_aw.written().len + row_bytes.len > budget) break;
        rows_aw.writer.writeAll(row_bytes) catch return error.OutOfMemory;
        shown += 1;
    }

    w.print(
        "\nphases[{d}]{{n,verb,state,cause,attempt,child}}:",
        .{shown},
    ) catch return error.OutOfMemory;
    write_all(w, rows_aw.written()) catch return error.OutOfMemory;

    if (shown < input.steps.len) {
        var id_buf: [RUN_ID_DISPLAY_MAX]u8 = undefined;
        const safe_id = sanitize_query_id(input.run_id, &id_buf);
        w.print(
            "\nshown: {d} of {d} phases (use db{{from=\"runs\",where={{id=\"{s}\"}}}} " ++
                "for full details)",
            .{ shown, input.steps.len, safe_id },
        ) catch return error.OutOfMemory;
    }
}

fn write_phase_row(w: *Writer, step: journal.Step) Allocator.Error!void {
    w.print("\n  {d},", .{step.n}) catch return error.OutOfMemory;
    model_text.cell(w, @tagName(step.verb)) catch return error.OutOfMemory;
    write_all(w, ",") catch return error.OutOfMemory;
    model_text.cell(w, @tagName(step.state)) catch return error.OutOfMemory;
    write_all(w, ",") catch return error.OutOfMemory;
    switch (step.cause) {
        .none => write_all(w, "-") catch return error.OutOfMemory,
        .host_restart,
        .child_failed,
        .refused,
        .failed_after_side_effect,
        .source_revision_changed,
        .@"error",
        => {
            model_text.cell(w, @tagName(step.cause)) catch return error.OutOfMemory;
        },
    }
    w.print(",{d},", .{step.attempt}) catch return error.OutOfMemory;
    if (step.child.len == 0) {
        write_all(w, "-") catch return error.OutOfMemory;
    } else {
        model_text.cell(w, step.child) catch return error.OutOfMemory;
    }
}

fn write_result_section(
    gpa: Allocator,
    w: *Writer,
    raw_result: []const u8,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, raw_result, " \t\r\n");
    if (trimmed.len == 0) return;

    if (trimmed.len <= RENDER_SOFT_CAP and (trimmed[0] == '{' or trimmed[0] == '[')) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        if (std.json.parseFromSlice(std.json.Value, arena, trimmed, .{})) |parsed| {
            var toon_aw: Writer.Allocating = .init(gpa);
            defer toon_aw.deinit();
            try write_json_root(arena, &toon_aw.writer, parsed.value);
            write_all(w, "\n") catch return error.OutOfMemory;
            write_all(w, toon_aw.written()) catch return error.OutOfMemory;
            return;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }

    write_all(w, "\nresult: ") catch return error.OutOfMemory;
    model_text.raw(w, trimmed) catch return error.OutOfMemory;
}

fn write_json_root(
    arena: Allocator,
    w: *Writer,
    val: std.json.Value,
) Allocator.Error!void {
    switch (val) {
        .object => |obj| {
            if (obj.count() == 0) {
                write_all(w, "result: {}") catch return error.OutOfMemory;
                return;
            }
            write_all(w, "result:") catch return error.OutOfMemory;
            try write_json_object(arena, w, obj, 1);
        },
        .array => |arr| {
            write_all(w, "result") catch return error.OutOfMemory;
            try write_json_array(arena, w, arr.items, 1);
        },
        else => {
            write_all(w, "result: ") catch return error.OutOfMemory;
            try write_json_primitive(w, val);
        },
    }
}

fn write_json_object(
    arena: Allocator,
    w: *Writer,
    obj: std.json.ObjectMap,
    depth: u32,
) Allocator.Error!void {
    if (depth > JSON_DEPTH_MAX) {
        try write_indent_line(w, depth);
        write_all(w, "truncated: nested_limit") catch return error.OutOfMemory;
        return;
    }

    const keys = try sorted_object_keys(arena, obj);
    for (keys) |k| {
        const v = obj.get(k).?;
        try write_indent_line(w, depth);
        try write_toon_key(w, k);
        switch (v) {
            .object => |child_obj| {
                if (child_obj.count() == 0) {
                    write_all(w, ": {}") catch return error.OutOfMemory;
                } else {
                    write_all(w, ":") catch return error.OutOfMemory;
                    try write_json_object(arena, w, child_obj, depth + 1);
                }
            },
            .array => |child_arr| {
                try write_json_array(arena, w, child_arr.items, depth + 1);
            },
            else => {
                write_all(w, ": ") catch return error.OutOfMemory;
                try write_json_primitive(w, v);
            },
        }
    }
}

fn write_json_array(
    arena: Allocator,
    w: *Writer,
    items: []const std.json.Value,
    depth: u32,
) Allocator.Error!void {
    if (items.len == 0) {
        write_all(w, ": []") catch return error.OutOfMemory;
        return;
    }
    if (depth > JSON_DEPTH_MAX) {
        w.print("[{d}]: nested_limit", .{items.len}) catch return error.OutOfMemory;
        return;
    }

    if (all_primitives(items)) {
        w.print("[{d}]: ", .{items.len}) catch return error.OutOfMemory;
        for (items, 0..) |item, idx| {
            if (idx > 0) write_all(w, ",") catch return error.OutOfMemory;
            try write_json_primitive(w, item);
        }
        return;
    }

    if (try uniform_object_columns(arena, items)) |cols| {
        w.print("[{d}]{{", .{items.len}) catch return error.OutOfMemory;
        for (cols, 0..) |col, idx| {
            if (idx > 0) write_all(w, ",") catch return error.OutOfMemory;
            try write_toon_key(w, col);
        }
        write_all(w, "}:") catch return error.OutOfMemory;
        for (items) |item| {
            try write_indent_line(w, depth);
            const row = item.object;
            for (cols, 0..) |col, idx| {
                if (idx > 0) write_all(w, ",") catch return error.OutOfMemory;
                try write_json_primitive(w, row.get(col).?);
            }
        }
        return;
    }

    w.print("[{d}]:", .{items.len}) catch return error.OutOfMemory;
    for (items) |item| {
        try write_indent_line(w, depth);
        switch (item) {
            .object => |child_obj| {
                if (child_obj.count() == 0) {
                    write_all(w, "- {}") catch return error.OutOfMemory;
                } else {
                    write_all(w, "-") catch return error.OutOfMemory;
                    try write_json_object(arena, w, child_obj, depth + 1);
                }
            },
            .array => |child_arr| {
                if (child_arr.items.len == 0) {
                    write_all(w, "- []") catch return error.OutOfMemory;
                } else {
                    write_all(w, "- ") catch return error.OutOfMemory;
                    try write_json_array(arena, w, child_arr.items, depth + 1);
                }
            },
            else => {
                write_all(w, "- ") catch return error.OutOfMemory;
                try write_json_primitive(w, item);
            },
        }
    }
}

fn write_json_primitive(w: *Writer, val: std.json.Value) Allocator.Error!void {
    switch (val) {
        .null => write_all(w, "null") catch return error.OutOfMemory,
        .bool => |b| write_all(w, if (b) "true" else "false") catch return error.OutOfMemory,
        .integer => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| {
            if (!std.math.isFinite(f)) {
                write_all(w, "null") catch return error.OutOfMemory;
            } else if (f == 0) {
                write_all(w, "0") catch return error.OutOfMemory;
            } else {
                w.print("{d}", .{f}) catch return error.OutOfMemory;
            }
        },
        .number_string => |s| write_all(w, s) catch return error.OutOfMemory,
        .string => |s| model_text.cell(w, s) catch return error.OutOfMemory,
        .array, .object => unreachable,
    }
}

fn is_json_primitive(val: std.json.Value) bool {
    return switch (val) {
        .null, .bool, .integer, .float, .number_string, .string => true,
        .array, .object => false,
    };
}

fn all_primitives(items: []const std.json.Value) bool {
    for (items) |item| {
        if (!is_json_primitive(item)) return false;
    }
    return true;
}

fn uniform_object_columns(
    arena: Allocator,
    items: []const std.json.Value,
) Allocator.Error!?[][]const u8 {
    if (items.len == 0) return null;
    const first_obj = switch (items[0]) {
        .object => |obj| obj,
        else => return null,
    };
    const field_count = first_obj.count();
    if (field_count == 0) return null;

    const cols = try sorted_object_keys(arena, first_obj);
    for (cols) |col| {
        if (!is_json_primitive(first_obj.get(col).?)) return null;
    }

    for (items[1..]) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => return null,
        };
        if (obj.count() != field_count) return null;
        for (cols) |col| {
            const v = obj.get(col) orelse return null;
            if (!is_json_primitive(v)) return null;
        }
    }
    return cols;
}

fn sorted_object_keys(
    arena: Allocator,
    obj: std.json.ObjectMap,
) Allocator.Error![][]const u8 {
    const keys = try arena.alloc([]const u8, obj.count());
    var it = obj.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| {
        keys[idx] = entry.key_ptr.*;
        idx += 1;
    }
    std.mem.sort([]const u8, keys, {}, less_than_const_bytes);
    return keys;
}

fn write_toon_key(w: *Writer, k: []const u8) Allocator.Error!void {
    if (is_plain_toon_key(k)) {
        write_all(w, k) catch return error.OutOfMemory;
    } else {
        model_text.key(w, k) catch return error.OutOfMemory;
    }
}

fn is_plain_toon_key(k: []const u8) bool {
    if (k.len == 0) return false;
    const c0 = k[0];
    if (!std.ascii.isAlphabetic(c0) and c0 != '_') return false;
    for (k[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    }
    return true;
}

fn write_indent_line(w: *Writer, depth: u32) Allocator.Error!void {
    write_all(w, "\n") catch return error.OutOfMemory;
    var i: u32 = 0;
    while (i < depth) : (i += 1) {
        write_all(w, "  ") catch return error.OutOfMemory;
    }
}

fn short_if_sha(text: []const u8) []const u8 {
    if (text.len <= SHORT_COMMIT_MAX) return text;
    if (text.len >= 16 and is_hex_string(text)) {
        return text[0..SHORT_COMMIT_MAX];
    }
    return text;
}

fn is_hex_string(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return s.len > 0;
}

fn format_truncation_suffix(buf: []u8, omitted: usize, safe_id: []const u8) []const u8 {
    return std.mem.print(
        buf,
        "\n...[truncated: omitted {d} bytes; inspect full details via " ++
            "db{{from=\"runs\",where={{id=\"{s}\"}}}}]",
        .{ omitted, safe_id },
    ) catch unreachable;
}

fn sanitize_query_id(run_id: []const u8, buf: *[RUN_ID_DISPLAY_MAX]u8) []const u8 {
    const cap = utf8_floor_boundary(run_id, @min(run_id.len, RUN_ID_DISPLAY_MAX));
    var out_len: usize = 0;
    for (run_id[0..cap]) |c| {
        if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') {
            buf[out_len] = '_';
        } else {
            buf[out_len] = c;
        }
        out_len += 1;
    }
    return buf[0..out_len];
}

/// Returns the largest index `<= limit` that does not split a UTF-8 codepoint.
fn utf8_floor_boundary(bytes: []const u8, limit: usize) usize {
    if (limit >= bytes.len) return bytes.len;
    var i = limit;
    while (i > 0 and (bytes[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn write_all(w: *Writer, bytes: []const u8) Writer.Error!void {
    return w.writeAll(bytes);
}

fn less_than_const_bytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const testing = std.testing;

fn make_step(
    n: u32,
    verb: journal.Verb,
    state: journal.State,
    cause: journal.Cause,
    attempt: u32,
    child: []const u8,
) journal.Step {
    return .{
        .run = "yw_test",
        .n = n,
        .verb = verb,
        .args_hash = "0000000000000000",
        .input = "{}",
        .state = state,
        .child = child,
        .result = null,
        .cause = cause,
        .log = "",
        .attempt = attempt,
        .created = 0,
        .ended = 0,
    };
}

test "return_format: basic completion with summary, revision, phases, and JSON TOON result" {
    const gpa = testing.allocator;
    const steps = [_]journal.Step{
        make_step(1, .start, .done, .none, 1, "yw_child1"),
        make_step(2, .review, .done, .none, 1, "yw_child2"),
    };

    const out = try format_completion(gpa, .{
        .run_id = "yw_run123",
        .name = "lane",
        .status = .done,
        .source_revision = "main",
        .enqueued_commit = "0123456789abcdef0123456789abcdef01234567",
        .steps = &steps,
        .result = "{\"ok\":true,\"files\":[\"a.zig\",\"b.zig\"]," ++
            "\"checks\":[{\"name\":\"build\",\"exit\":0},{\"name\":\"test\",\"exit\":0}]}",
    });
    defer gpa.free(out);

    try testing.expect(out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    try testing.expect(std.mem.startsWith(
        u8,
        out,
        "summary: workflow lane (yw_run123) done (2/2 phases)\n",
    ));
    try testing.expect(std.mem.find(u8, out, "\nrevision: main 0123456789ab\n") != null);
    try testing.expect(
        std.mem.find(u8, out, "phases[2]{n,verb,state,cause,attempt,child}:") != null,
    );
    try testing.expect(std.mem.find(u8, out, "\n  1,start,done,-,1,yw_child1") != null);
    try testing.expect(std.mem.find(u8, out, "\n  2,review,done,-,1,yw_child2") != null);
    try testing.expect(std.mem.find(u8, out, "\nresult:\n") != null);
    try testing.expect(std.mem.find(u8, out, "  checks[2]{exit,name}:\n") != null);
    try testing.expect(std.mem.find(u8, out, "    0,build\n") != null);
    try testing.expect(std.mem.find(u8, out, "  files[2]: a.zig,b.zig\n") != null);
    try testing.expect(std.mem.find(u8, out, "  ok: true") != null);
}

test "return_format: nameless blocked run with cause and error prefers error over result" {
    const gpa = testing.allocator;
    const steps = [_]journal.Step{
        make_step(1, .code, .failed, .child_failed, 2, ""),
    };

    const out = try format_completion(gpa, .{
        .run_id = "yw_blk9",
        .status = .blocked,
        .cause = "check_failed",
        .steps = &steps,
        .result = "{\"ignored\":true}",
        .err = "compile failed\non line 42",
    });
    defer gpa.free(out);

    try testing.expect(out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.mem.startsWith(
        u8,
        out,
        "summary: workflow yw_blk9 blocked (0/1 phases, cause check_failed)\n",
    ));
    try testing.expect(std.mem.find(u8, out, "\n  1,code,failed,child_failed,2,-") != null);
    try testing.expect(std.mem.find(u8, out, "\nerror: compile failed / on line 42") != null);
    try testing.expect(std.mem.find(u8, out, "ignored") == null);
}

test "return_format: plain text result is kept concise without JSON parsing" {
    const gpa = testing.allocator;
    const out = try format_completion(gpa, .{
        .run_id = "yw_txt1",
        .name = "solo",
        .status = .done,
        .result = "  all checks passed\n2 tests ok  ",
    });
    defer gpa.free(out);

    try testing.expectEqualStrings(
        "summary: workflow solo (yw_txt1) done (0/0 phases)\n" ++
            "result: all checks passed / 2 tests ok",
        out,
    );
}

test "return_format: 500 phases are capped with shown notice and never starve result" {
    const gpa = testing.allocator;
    var steps: [500]journal.Step = undefined;
    for (&steps, 0..) |*s, i| {
        s.* = make_step(@intCast(i + 1), .code, .done, .none, 1, "yw_sub");
    }

    const out = try format_completion(gpa, .{
        .run_id = "yw_many500",
        .name = "fan",
        .status = .done,
        .steps = &steps,
        .result = "{\"summary\":\"final_answer_present\"}",
    });
    defer gpa.free(out);

    try testing.expect(out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.mem.find(u8, out, "done (500/500 phases)") != null);
    try testing.expect(std.mem.find(u8, out, "of 500 phases") != null);
    try testing.expect(
        std.mem.find(u8, out, "db{from=\"runs\",where={id=\"yw_many500\"}}") != null,
    );
    try testing.expect(std.mem.find(u8, out, "final_answer_present") != null);
}

test "return_format: cap_payload preserves short payloads and truncates UTF-8 safely" {
    const gpa = testing.allocator;

    const short = try cap_payload(gpa, "yw_s", "hello world");
    defer gpa.free(short);
    try testing.expectEqualStrings("hello world", short);

    // Build payload > 4096 bytes filled with 4-byte emoji sequences at every offset.
    const emoji = "\u{1F680}";
    for (0..4) |pad| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendNTimes(gpa, 'x', pad);
        while (buf.items.len < RETURN_CAP_BYTES + 1200) {
            try buf.appendSlice(gpa, emoji);
        }

        const capped = try cap_payload(gpa, "yw_utf8", buf.items);
        defer gpa.free(capped);

        try testing.expect(capped.len <= RETURN_CAP_BYTES);
        try testing.expect(std.unicode.utf8ValidateSlice(capped));
        try testing.expect(std.mem.find(u8, capped, "\n...[truncated: omitted ") != null);
        try testing.expect(
            std.mem.find(u8, capped, "db{from=\"runs\",where={id=\"yw_utf8\"}}]") != null,
        );
    }
}

test "return_format: strict 4096 cap holds with huge run_id, deep JSON, and huge payload" {
    const gpa = testing.allocator;

    const huge_id = try gpa.alloc(u8, 600);
    defer gpa.free(huge_id);
    @memset(huge_id, 'z');

    var deep_json: std.ArrayList(u8) = .empty;
    defer deep_json.deinit(gpa);
    for (0..24) |_| try deep_json.appendSlice(gpa, "{\"a\":");
    try deep_json.appendSlice(gpa, "\"leaf\"");
    for (0..24) |_| try deep_json.appendSlice(gpa, "}");

    const deep_out = try format_completion(gpa, .{
        .run_id = huge_id,
        .status = .cancelled,
        .result = deep_json.items,
    });
    defer gpa.free(deep_out);
    try testing.expect(deep_out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(deep_out));

    // Huge multi-byte UTF-8 result payload (2-byte, 3-byte, 4-byte chars).
    var big_text: std.ArrayList(u8) = .empty;
    defer big_text.deinit(gpa);
    for (0..1000) |_| {
        try big_text.appendSlice(gpa, "caf\u{00E9}-\u{65E5}\u{672C}-\u{1F680} ");
    }
    const big_out = try format_completion(gpa, .{
        .run_id = huge_id,
        .name = "big",
        .status = .failed,
        .result = big_text.items,
    });
    defer gpa.free(big_out);
    try testing.expect(big_out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(big_out));
    try testing.expect(std.mem.find(u8, big_out, "\n...[truncated: omitted ") != null);
}

test "return_format: exact 4096 boundary, root JSON arrays, and revision variants" {
    const gpa = testing.allocator;

    const exact_in: [RETURN_CAP_BYTES]u8 = @splat('a');
    const exact_out = try cap_payload(gpa, "yw_exact", &exact_in);
    defer gpa.free(exact_out);
    try testing.expectEqual(RETURN_CAP_BYTES, exact_out.len);
    try testing.expectEqualStrings(&exact_in, exact_out);

    const over_in: [RETURN_CAP_BYTES + 1]u8 = @splat('b');
    const over_out = try cap_payload(gpa, "yw_over", &over_in);
    defer gpa.free(over_out);
    try testing.expect(over_out.len <= RETURN_CAP_BYTES);
    try testing.expect(std.mem.find(u8, over_out, "\n...[truncated: omitted ") != null);

    // Root JSON array of primitives and commit-only revision.
    const arr_out = try format_completion(gpa, .{
        .run_id = "yw_arr",
        .status = .done,
        .enqueued_commit = "abcdef0123456789",
        .result = "[\"one\",\"two\",\"three\"]",
    });
    defer gpa.free(arr_out);
    try testing.expect(std.mem.find(u8, arr_out, "\nrevision: abcdef012345\n") != null);
    try testing.expect(std.mem.find(u8, arr_out, "\nresult[3]: one,two,three") != null);

    // Root mixed array with nested empty array and 40-char source SHA.
    const mixed_out = try format_completion(gpa, .{
        .run_id = "yw_mix",
        .status = .failed,
        .source_revision = "fedcba9876543210fedcba9876543210fedcba98",
        .result = "[1,{},[]]",
    });
    defer gpa.free(mixed_out);
    try testing.expect(std.mem.find(u8, mixed_out, "\nrevision: fedcba987654\n") != null);
    try testing.expect(std.mem.find(u8, mixed_out, "\n  - []") != null);
    try testing.expect(std.mem.find(u8, mixed_out, "\n  - {}") != null);

    const fmt_raw: ReturnFormat = .raw;
    const fmt_toon: ReturnFormat = .compact_toon;
    try testing.expect(fmt_raw != fmt_toon);
}

fn format_oom_probe(gpa: Allocator) Allocator.Error!void {
    const steps = [_]journal.Step{
        make_step(1, .start, .done, .none, 1, "yw_c1"),
    };
    const out = try format_completion(gpa, .{
        .run_id = "yw_oom",
        .name = "probe",
        .status = .done,
        .source_revision = "main",
        .enqueued_commit = "0123456789abcdef",
        .steps = &steps,
        .result = "{\"ok\":true,\"items\":[{\"id\":1,\"tag\":\"a\"}]}",
    });
    gpa.free(out);
}

test "return_format: format_completion handles allocation failures without leaking" {
    try testing.checkAllAllocationFailures(testing.allocator, format_oom_probe, .{});
}

test {
    testing.refAllDecls(@This());
}
