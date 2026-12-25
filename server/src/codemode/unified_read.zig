//! Unified & batch native Zig `read{}` engine absorbing `read_all`, `read_lines`, `read_json`,
//! `jsonl`, `outline`, `region`, `tail`, and batch `paths={...}` / `qid` reading in one call.
//! Opens regular files safely via `search/confine.zig`, bounds output via `ContextBudget`,
//! and emits actionable `Error:` / `Next step:` guidance without leaking absolute host roots.

const std = @import("std");
const builtin = @import("builtin");
const platform_paths = @import("../platform/paths.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const confine = @import("../search/confine.zig");
const regex = @import("../regex/regex.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const output_cap = @import("../harness/cap.zig");
const files = @import("../harness/files.zig");
const file_cache = @import("../harness/file_cache.zig");
const missing_path = @import("../harness/missing.zig");
const model_text = @import("../harness/model_text.zig");
const read_defs = @import("../harness/read_defs.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const context_budget = @import("context_budget.zig");
const huge_file = @import("huge_file.zig");
const surface = @import("surface.zig");
const query_session = @import("../runner/query_session.zig");

/// Default line limit for `.slice` and bare `read{path}` reads when `limit` is omitted.
/// Chosen from the bench files (189-739 lines / up to 36 KiB fit whole; 1244+ lines cut cleanly).
pub const DEFAULT_SLICE_LINES: u32 = 800;
/// Default line limit per file in `.batch` mode when `limit` is omitted.
pub const DEFAULT_BATCH_LINES: u32 = 800;
/// Default context radius around `region.line` when no enclosing definition is found.
pub const DEFAULT_REGION_CONTEXT: u32 = 10;
/// Maximum file size read into memory (8 MiB).
pub const FILE_BYTES_MAX: usize = huge_file.NORMAL_BYTES_MAX;
/// Bytes probed at file start for binary NUL detection.
pub const BINARY_PROBE_BYTES: usize = 8192;
/// Maximum files processed in a single `.batch` call.
pub const BATCH_FILES_MAX: usize = 64;
/// Default total rendered output byte cap when no `ContextBudget` is active (under 50 KiB OUT_MAX).
pub const DEFAULT_OUTPUT_BYTES: usize = 48 * 1024;
/// Default byte budget for `.batch` mode (under `cap.OUT_MAX` with headroom for tool framing).
pub const DEFAULT_BATCH_OUTPUT_BYTES: usize = context_budget.BATCH_READ_STANDARD.bytes;
/// Default total rendered line cap across `.batch` mode (under `cap.OUT_LINES` with headroom).
pub const DEFAULT_BATCH_TOTAL_LINES: u32 = context_budget.BATCH_READ_STANDARD.lines;
/// Minimum lines reserved per file when splitting a `.batch` wave line budget.
const BATCH_FILE_LINES_MIN: usize = 8;

comptime {
    assert(DEFAULT_BATCH_OUTPUT_BYTES < output_cap.OUT_MAX);
    assert(DEFAULT_BATCH_TOTAL_LINES < output_cap.OUT_LINES);
}
/// Maximum lines returned by a single `tail` call.
pub const TAIL_LINES_MAX: u32 = 2000;
/// Maximum explicit line ranges in a single `read{lines={{a,b},...}}` call.
pub const RANGES_MAX: usize = 64;
/// Batches with at least this many files load them on `Io.Group` workers.
const BATCH_PARALLEL_MIN: usize = 4;
/// Files a parallel batch loads at once. It bounds the loads past an early budget stop.
const BATCH_WAVE_MAX: usize = 8;
/// Least bytes of the budget that one `.batch` file gets. A batch too large for this share
/// stops early and names the count of files that it shows.
const BATCH_FILE_BYTES_MIN: usize = 256;

/// Inclusive 1-based line range (`lines={a,b}` or `lines={{a,b},{c,d}}`).
pub const LineRange = struct {
    first: u32,
    last: u32,
};

/// File content identity loaded from disk for exact unchanged checks across session reads/edits.
pub const FileIdentity = struct {
    canonical_path: []const u8,
    display_path: []const u8,
    bytes: []const u8,
    lines: []const []const u8,
    mtime_ns: ?i96 = null,
};

/// Result of checking whether a line range of a file was shown to the model and is unchanged.
pub const RangeStatus = enum { ok, not_shown, changed };

/// One line-count transformation applied by the edit tool since the last read view.
/// `old_start` is 1-based in the pre-edit file (`old_count == 0`: insertion before `old_start`).
pub const LineHunk = struct {
    old_start: u32,
    old_count: u32,
    new_count: u32,
};

/// Result of resolving a line-range edit against the session's shown history and line map.
pub const EditRangeResolution = union(enum) {
    exact: LineRange,
    mapped: struct { orig: LineRange, mapped: LineRange },
    not_shown,
    touched,
    changed,
};

/// Previously shown lines for an unchanged file in the current session.
pub const UnchangedInfo = struct {
    call_num: u32,
    shown: []const LineRange,
};

/// Closed set controlling whether recorded shown lines participate in `read{}` deduplication.
pub const ShownScope = enum {
    /// Recorded by `read{}` (or edit-map): authorizes positional edits and enables `read{}` dedup.
    read_and_edit,
    /// Recorded by `grep{}`: authorizes positional edits without causing `read{}` to omit lines.
    edit_only,
};

/// Outcome of comparing an edit's requested range and content tag(s) against `ReadHistory`
/// context vs current disk lines.
pub const TagRecovery = union(enum) {
    /// No recorded snapshot covers `[first, last]` or caller's tag(s) did not match the recorded
    /// snapshot for this file (MUST REFUSE — e.g. wrong-file tag or typo).
    unverified,
    /// Caller's tag(s) matched the recorded snapshot at `[first, last]` and every line in
    /// `[first, last]` has identical trimmed content (whitespace/CRLF-only change).
    whitespace_only,
    /// Caller's tag(s) matched the recorded snapshot at `[first, last]` and disk has a unique
    /// shifted range whose full-block hashes match the recorded snapshot.
    relocated: LineRange,
    /// Caller's tag(s) matched the recorded snapshot, but disk content diverged (or shift was
    /// ambiguous).
    diverged,
};
/// Session-scoped history of shown file lines for re-read deduplication and line-range edit guards.
pub const ReadHistory = struct {
    call_seq: u32 = 0,
    files: std.hash_map.String(FileRecord) = .empty,

    const DedupRange = struct {
        first: u32,
        last: u32,
        call_num: u32,
    };

    /// Maximum lines hashed per tracked file for prefix-unchanged edit authorization (~512 KiB).
    const LINE_HASHES_MAX: usize = 65_536;

    const FileRecord = struct {
        valid: bool = false,
        has_edit_state: bool = false,
        has_edit_digest: bool = false,
        ever_shown: bool = false,
        sha256: [32]u8 = undefined,
        size: usize = 0,
        mtime_ns: ?i96 = null,
        edit_sha256: [32]u8 = undefined,
        edit_size: usize = 0,
        edit_mtime_ns: ?i96 = null,
        total_lines: u32 = 0,
        call_num: u32 = 0,
        dedup_call_num: u32 = 0,
        /// Edit-authorized lines (populated by both `read{}` and `grep{}`).
        shown: std.ArrayList(LineRange) = .empty,
        /// Coalesced lines eligible for `read{}` unchanged-dedup (populated by `read{}` only).
        dedup_shown: std.ArrayList(LineRange) = .empty,
        /// Per-call `read{}` ranges backing `dedup_shown` so truncated calls can be rolled back.
        dedup_entries: std.ArrayList(DedupRange) = .empty,
        view_shown: std.ArrayList(LineRange) = .empty,
        edit_hunks: std.ArrayList(LineHunk) = .empty,
        written_ranges: std.ArrayList(LineRange) = .empty,
        /// Per-line hashes (including trailing `\n`) for the snapshot backing `shown`.
        line_hashes: std.ArrayList(u64) = .empty,
        /// Per-line trimmed hashes (`trimEnd(" \t\r")`) for the snapshot backing `shown`.
        trimmed_hashes: std.ArrayList(u64) = .empty,
        /// Per-line 2-hex content tags for the snapshot backing `shown`.
        line_tags: std.ArrayList([2]u8) = .empty,
        /// Per-line hashes (including trailing `\n`) for the post-edit snapshot.
        edit_line_hashes: std.ArrayList(u64) = .empty,
        /// Per-line trimmed hashes for the post-edit snapshot.
        edit_trimmed_hashes: std.ArrayList(u64) = .empty,
        /// Per-line 2-hex content tags for the post-edit snapshot.
        edit_line_tags: std.ArrayList([2]u8) = .empty,
        /// Last valid authorized ranges + line snapshots preserved across `invalidate`/`.changed`.
        stale_shown: std.ArrayList(LineRange) = .empty,
        stale_line_hashes: std.ArrayList(u64) = .empty,
        stale_trimmed_hashes: std.ArrayList(u64) = .empty,
        stale_line_tags: std.ArrayList([2]u8) = .empty,
    };

    pub fn deinit(self: *ReadHistory, gpa: Allocator) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.shown.deinit(gpa);
            entry.value_ptr.dedup_shown.deinit(gpa);
            entry.value_ptr.dedup_entries.deinit(gpa);
            entry.value_ptr.view_shown.deinit(gpa);
            entry.value_ptr.edit_hunks.deinit(gpa);
            entry.value_ptr.written_ranges.deinit(gpa);
            entry.value_ptr.line_hashes.deinit(gpa);
            entry.value_ptr.trimmed_hashes.deinit(gpa);
            entry.value_ptr.line_tags.deinit(gpa);
            entry.value_ptr.edit_line_hashes.deinit(gpa);
            entry.value_ptr.edit_trimmed_hashes.deinit(gpa);
            entry.value_ptr.edit_line_tags.deinit(gpa);
            entry.value_ptr.stale_shown.deinit(gpa);
            entry.value_ptr.stale_line_hashes.deinit(gpa);
            entry.value_ptr.stale_trimmed_hashes.deinit(gpa);
            entry.value_ptr.stale_line_tags.deinit(gpa);
        }
        self.files.deinit(gpa);
        self.* = .{};
    }
    /// Starts a new codemode call in this session and returns its 1-based call number.
    pub fn begin_call(self: *ReadHistory) u32 {
        self.call_seq += 1;
        return self.call_seq;
    }

    /// Clears all shown state on fold without requiring allocation.
    pub fn reset_on_fold(self: *ReadHistory) void {
        self.invalidate_all();
    }

    /// Marks every tracked file stale (used on fold and broad reverts).
    pub fn invalidate_all(self: *ReadHistory) void {
        var it = self.files.valueIterator();
        while (it.next()) |rec| {
            rec.valid = false;
            rec.has_edit_state = false;
            rec.dedup_call_num = 0;
            rec.shown.clearRetainingCapacity();
            rec.dedup_shown.clearRetainingCapacity();
            rec.dedup_entries.clearRetainingCapacity();
            rec.view_shown.clearRetainingCapacity();
            rec.edit_hunks.clearRetainingCapacity();
            rec.written_ranges.clearRetainingCapacity();
            rec.line_hashes.clearRetainingCapacity();
            rec.trimmed_hashes.clearRetainingCapacity();
            rec.line_tags.clearRetainingCapacity();
            rec.edit_line_hashes.clearRetainingCapacity();
            rec.edit_trimmed_hashes.clearRetainingCapacity();
            rec.edit_line_tags.clearRetainingCapacity();
            rec.stale_shown.clearRetainingCapacity();
            rec.stale_line_hashes.clearRetainingCapacity();
            rec.stale_trimmed_hashes.clearRetainingCapacity();
            rec.stale_line_tags.clearRetainingCapacity();
        }
    }

    /// Invalidates a single file's shown state immediately (on write or external invalidation),
    /// retaining its last authorized ranges and per-line hashes so edits strictly above later
    /// changes remain safe without re-reading.
    pub fn invalidate(self: *ReadHistory, canonical_path: []const u8) void {
        if (self.files.getPtr(canonical_path)) |rec| {
            if (rec.valid and rec.shown.items.len > 0 and rec.line_hashes.items.len > 0) {
                std.mem.swap(std.ArrayList(LineRange), &rec.stale_shown, &rec.shown);
                std.mem.swap(std.ArrayList(u64), &rec.stale_line_hashes, &rec.line_hashes);
                std.mem.swap(std.ArrayList(u64), &rec.stale_trimmed_hashes, &rec.trimmed_hashes);
                std.mem.swap(std.ArrayList([2]u8), &rec.stale_line_tags, &rec.line_tags);
            } else if (rec.has_edit_state and rec.written_ranges.items.len > 0 and
                rec.edit_line_hashes.items.len > 0)
            {
                std.mem.swap(std.ArrayList(LineRange), &rec.stale_shown, &rec.written_ranges);
                std.mem.swap(std.ArrayList(u64), &rec.stale_line_hashes, &rec.edit_line_hashes);
                std.mem.swap(
                    std.ArrayList(u64),
                    &rec.stale_trimmed_hashes,
                    &rec.edit_trimmed_hashes,
                );
                std.mem.swap(std.ArrayList([2]u8), &rec.stale_line_tags, &rec.edit_line_tags);
            } else {
                rec.stale_shown.clearRetainingCapacity();
                rec.stale_line_hashes.clearRetainingCapacity();
                rec.stale_trimmed_hashes.clearRetainingCapacity();
                rec.stale_line_tags.clearRetainingCapacity();
            }
            rec.valid = false;
            rec.has_edit_state = false;
            rec.dedup_call_num = 0;
            rec.shown.clearRetainingCapacity();
            rec.dedup_shown.clearRetainingCapacity();
            rec.dedup_entries.clearRetainingCapacity();
            rec.view_shown.clearRetainingCapacity();
            rec.edit_hunks.clearRetainingCapacity();
            rec.written_ranges.clearRetainingCapacity();
            rec.line_hashes.clearRetainingCapacity();
            rec.trimmed_hashes.clearRetainingCapacity();
            rec.line_tags.clearRetainingCapacity();
            rec.edit_line_hashes.clearRetainingCapacity();
            rec.edit_trimmed_hashes.clearRetainingCapacity();
            rec.edit_line_tags.clearRetainingCapacity();
        }
    }
    /// Removes `read{}` dedup entries recorded during `call_num` (used when a call's output was
    /// truncated or spilled so a subsequent `read{}` does not hide lines the model never saw).
    pub fn invalidate_dedup_call(self: *ReadHistory, call_num: u32) void {
        if (call_num == 0) return;
        var it = self.files.valueIterator();
        while (it.next()) |rec| {
            if (rec.dedup_entries.items.len == 0) continue;
            var write_idx: usize = 0;
            var max_call: u32 = 0;
            for (rec.dedup_entries.items) |entry| {
                if (entry.call_num == call_num) continue;
                rec.dedup_entries.items[write_idx] = entry;
                write_idx += 1;
                if (entry.call_num > max_call) max_call = entry.call_num;
            }
            if (write_idx == rec.dedup_entries.items.len) continue;
            rec.dedup_entries.shrinkRetainingCapacity(write_idx);
            rec.dedup_shown.clearRetainingCapacity();
            for (rec.dedup_entries.items) |entry| {
                rec.dedup_shown.appendAssumeCapacity(.{ .first = entry.first, .last = entry.last });
            }
            coalesce_ranges(&rec.dedup_shown);
            rec.dedup_call_num = max_call;
        }
    }

    /// Returns the unchanged `read{}` dedup summary when `bytes` and `mtime_ns` match the stored
    /// file; invalidates the stored entry and returns null if the file changed.
    pub fn check_unchanged(
        self: *ReadHistory,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
    ) ?UnchangedInfo {
        const rec = self.files.getPtr(canonical_path) orelse return null;
        if (!rec.valid or rec.dedup_shown.items.len == 0) return null;
        if (!record_matches(rec, bytes, mtime_ns)) {
            rec.valid = false;
            rec.dedup_call_num = 0;
            rec.shown.clearRetainingCapacity();
            rec.dedup_shown.clearRetainingCapacity();
            rec.dedup_entries.clearRetainingCapacity();
            return null;
        }
        return .{ .call_num = rec.dedup_call_num, .shown = rec.dedup_shown.items };
    }
    pub fn has_file_state(self: *const ReadHistory, canonical_path: []const u8) bool {
        const rec = self.files.getPtr(canonical_path) orelse return false;
        return rec.valid or rec.has_edit_state;
    }

    /// Checks whether lines `first..last` were shown and the file is unchanged since that read.
    pub fn has_shown_range(
        self: *ReadHistory,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
        first: u32,
        last: u32,
    ) RangeStatus {
        const rec = self.files.getPtr(canonical_path) orelse return .not_shown;
        if (!rec.valid or rec.shown.items.len == 0) return .not_shown;
        if (!record_matches(rec, bytes, mtime_ns)) {
            rec.valid = false;
            rec.dedup_call_num = 0;
            rec.shown.clearRetainingCapacity();
            rec.dedup_shown.clearRetainingCapacity();
            rec.dedup_entries.clearRetainingCapacity();
            return .changed;
        }
        for (rec.shown.items) |r| {
            if (r.first <= first and last <= r.last) return .ok;
        }
        return .not_shown;
    }

    /// Records newly shown line ranges for `canonical_path` at `call_num` (both read dedup and
    /// edit authorization).
    pub fn record_shown(
        self: *ReadHistory,
        gpa: Allocator,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
        total_lines: u32,
        call_num: u32,
        ranges: []const LineRange,
    ) Allocator.Error!void {
        return self.record_shown_scoped(
            gpa,
            canonical_path,
            bytes,
            mtime_ns,
            total_lines,
            call_num,
            ranges,
            .read_and_edit,
        );
    }

    /// Records newly shown line ranges for `canonical_path` at `call_num` with explicit `scope`.
    pub fn record_shown_scoped(
        self: *ReadHistory,
        gpa: Allocator,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
        total_lines: u32,
        call_num: u32,
        ranges: []const LineRange,
        scope: ShownScope,
    ) Allocator.Error!void {
        var valid_count: usize = 0;
        for (ranges) |r| {
            if (r.first > 0 and r.last >= r.first) valid_count += 1;
        }
        if (valid_count == 0) return;

        const digest = sha256_bytes(bytes);
        if (self.files.getPtr(canonical_path)) |rec| {
            const same = rec.valid and rec.size == bytes.len and
                std.mem.eql(u8, &rec.sha256, &digest) and
                (rec.mtime_ns == null or mtime_ns == null or rec.mtime_ns.? == mtime_ns.?);
            if (!same) {
                rec.shown.clearRetainingCapacity();
                rec.dedup_shown.clearRetainingCapacity();
                rec.dedup_entries.clearRetainingCapacity();
                rec.dedup_call_num = 0;
                rec.view_shown.clearRetainingCapacity();
                rec.edit_hunks.clearRetainingCapacity();
                rec.written_ranges.clearRetainingCapacity();
                rec.edit_line_hashes.clearRetainingCapacity();
                rec.edit_trimmed_hashes.clearRetainingCapacity();
                rec.edit_line_tags.clearRetainingCapacity();
                rec.stale_shown.clearRetainingCapacity();
                rec.stale_line_hashes.clearRetainingCapacity();
                rec.stale_trimmed_hashes.clearRetainingCapacity();
                rec.stale_line_tags.clearRetainingCapacity();
                rec.has_edit_state = false;
                rec.has_edit_digest = false;
                rec.valid = true;
                rec.sha256 = digest;
                rec.size = bytes.len;
                rec.mtime_ns = mtime_ns;
                try snapshot_lines_into(
                    gpa,
                    &rec.line_hashes,
                    &rec.trimmed_hashes,
                    &rec.line_tags,
                    bytes,
                );
            }
            rec.call_num = call_num;
            for (ranges) |r| {
                if (r.first > 0 and r.last >= r.first) try rec.shown.append(gpa, r);
            }
            coalesce_ranges(&rec.shown);
            if (scope == .read_and_edit) {
                for (ranges) |r| {
                    if (r.first > 0 and r.last >= r.first) {
                        try rec.dedup_entries.append(gpa, .{
                            .first = r.first,
                            .last = r.last,
                            .call_num = call_num,
                        });
                    }
                }
                try rec.dedup_shown.ensureTotalCapacity(gpa, rec.dedup_entries.items.len);
                for (ranges) |r| {
                    if (r.first > 0 and r.last >= r.first) {
                        rec.dedup_shown.appendAssumeCapacity(r);
                    }
                }
                coalesce_ranges(&rec.dedup_shown);
                rec.dedup_call_num = call_num;
            }
            return;
        }

        const key = try gpa.dupe(u8, canonical_path);
        errdefer gpa.free(key);
        var rec: FileRecord = .{
            .valid = true,
            .ever_shown = true,
            .sha256 = digest,
            .size = bytes.len,
            .mtime_ns = mtime_ns,
            .total_lines = total_lines,
            .call_num = call_num,
            .dedup_call_num = if (scope == .read_and_edit) call_num else 0,
        };
        errdefer {
            rec.shown.deinit(gpa);
            rec.dedup_shown.deinit(gpa);
            rec.dedup_entries.deinit(gpa);
            rec.line_hashes.deinit(gpa);
            rec.trimmed_hashes.deinit(gpa);
            rec.line_tags.deinit(gpa);
        }
        try snapshot_lines_into(
            gpa,
            &rec.line_hashes,
            &rec.trimmed_hashes,
            &rec.line_tags,
            bytes,
        );
        for (ranges) |r| {
            if (r.first > 0 and r.last >= r.first) try rec.shown.append(gpa, r);
        }
        coalesce_ranges(&rec.shown);
        if (scope == .read_and_edit) {
            for (ranges) |r| {
                if (r.first > 0 and r.last >= r.first) {
                    try rec.dedup_entries.append(gpa, .{
                        .first = r.first,
                        .last = r.last,
                        .call_num = call_num,
                    });
                }
            }
            try rec.dedup_shown.ensureTotalCapacity(gpa, rec.dedup_entries.items.len);
            for (ranges) |r| {
                if (r.first > 0 and r.last >= r.first) {
                    rec.dedup_shown.appendAssumeCapacity(r);
                }
            }
            coalesce_ranges(&rec.dedup_shown);
        }
        try self.files.put(gpa, key, rec);
    }
    /// Updates read history after `write{path, append=...}`: preserves previously shown ranges
    /// within the unchanged prefix (verified by per-line hashes) and authorizes the newly appended
    /// `[first_appended..last_appended]` lines with `.edit_only` scope.
    pub fn record_append_write(
        self: *ReadHistory,
        gpa: Allocator,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
        total_lines: u32,
        call_num: u32,
        first_appended: u32,
        last_appended: u32,
    ) Allocator.Error!void {
        if (first_appended == 0 or last_appended < first_appended) return;
        var merged: std.ArrayList(LineRange) = .empty;
        defer merged.deinit(gpa);
        const prefix_len: usize = @intCast(first_appended - 1);
        if (prefix_len > 0) {
            if (self.files.getPtr(canonical_path)) |rec| {
                if (rec.valid and rec.line_hashes.items.len >= prefix_len) {
                    var new_hashes: std.ArrayList(u64) = .empty;
                    defer new_hashes.deinit(gpa);
                    try hash_lines_into(gpa, &new_hashes, bytes);
                    if (new_hashes.items.len >= prefix_len and
                        std.mem.eql(u64, rec.line_hashes.items[0..prefix_len], new_hashes.items[0..prefix_len]))
                    {
                        const prefix_u32: u32 = @intCast(prefix_len);
                        for (rec.shown.items) |r| {
                            if (r.first > prefix_u32) continue;
                            try merged.append(gpa, .{
                                .first = r.first,
                                .last = @min(r.last, prefix_u32),
                            });
                        }
                    }
                }
            }
        }
        try merged.append(gpa, .{ .first = first_appended, .last = last_appended });
        try self.record_shown_scoped(
            gpa,
            canonical_path,
            bytes,
            mtime_ns,
            total_lines,
            call_num,
            merged.items,
            .edit_only,
        );
    }

    /// Records a tool-applied edit on `canonical_path`: invalidates `valid` (so re-reads always
    /// fetch fresh text), while preserving `view_shown` and appending `hunks` to map untouched
    /// ranges in later scripts.
    pub fn record_tool_edit(
        self: *ReadHistory,
        gpa: Allocator,
        canonical_path: []const u8,
        before_bytes: []const u8,
        new_bytes: []const u8,
        new_mtime_ns: ?i96,
        hunks: []const LineHunk,
    ) Allocator.Error!void {
        const rec = self.files.getPtr(canonical_path) orelse return;
        if (!rec.valid and !rec.has_edit_state) return;
        if (rec.valid) {
            const before_sha = sha256_bytes(before_bytes);
            if (rec.size != before_bytes.len or !std.mem.eql(u8, &rec.sha256, &before_sha)) {
                const prefix = unchanged_prefix_lines(rec.line_hashes.items, before_bytes);
                clamp_ranges_max(&rec.shown, prefix);
            }
            rec.view_shown.clearRetainingCapacity();
            try rec.view_shown.appendSlice(gpa, rec.shown.items);
            if (rec.shown.items.len > 0 and rec.line_hashes.items.len > 0) {
                std.mem.swap(std.ArrayList(LineRange), &rec.stale_shown, &rec.shown);
                std.mem.swap(std.ArrayList(u64), &rec.stale_line_hashes, &rec.line_hashes);
                std.mem.swap(std.ArrayList(u64), &rec.stale_trimmed_hashes, &rec.trimmed_hashes);
                std.mem.swap(std.ArrayList([2]u8), &rec.stale_line_tags, &rec.line_tags);
            } else {
                rec.stale_shown.clearRetainingCapacity();
                rec.stale_line_hashes.clearRetainingCapacity();
                rec.stale_trimmed_hashes.clearRetainingCapacity();
                rec.stale_line_tags.clearRetainingCapacity();
            }
            rec.shown.clearRetainingCapacity();
            rec.dedup_shown.clearRetainingCapacity();
            rec.dedup_entries.clearRetainingCapacity();
            rec.dedup_call_num = 0;
            rec.edit_hunks.clearRetainingCapacity();
            rec.written_ranges.clearRetainingCapacity();
            rec.line_hashes.clearRetainingCapacity();
            rec.trimmed_hashes.clearRetainingCapacity();
            rec.line_tags.clearRetainingCapacity();
            rec.valid = false;
            rec.has_edit_state = true;
        } else {
            const before_sha = sha256_bytes(before_bytes);
            if (rec.edit_size != before_bytes.len or
                !std.mem.eql(u8, &rec.edit_sha256, &before_sha))
            {
                const prefix = unchanged_prefix_lines(rec.edit_line_hashes.items, before_bytes);
                clamp_ranges_max(&rec.written_ranges, prefix);
                clamp_view_shown_by_prefix(&rec.view_shown, rec.edit_hunks.items, prefix);
            }
        }
        try rec.edit_hunks.appendSlice(gpa, hunks);
        try update_written_ranges(gpa, &rec.written_ranges, hunks);
        try snapshot_lines_into(
            gpa,
            &rec.edit_line_hashes,
            &rec.edit_trimmed_hashes,
            &rec.edit_line_tags,
            new_bytes,
        );
        rec.has_edit_digest = true;
        rec.edit_sha256 = sha256_bytes(new_bytes);
        rec.edit_size = new_bytes.len;
        rec.edit_mtime_ns = new_mtime_ns;
    }
    fn update_written_ranges(
        gpa: Allocator,
        ranges: *std.ArrayList(LineRange),
        hunks: []const LineHunk,
    ) Allocator.Error!void {
        for (hunks) |h| {
            var write_idx: usize = 0;
            for (ranges.items) |orig| {
                var r = orig;
                if (h.old_count == 0) {
                    if (h.old_start <= r.first) {
                        r.first += h.new_count;
                        r.last += h.new_count;
                    } else if (h.old_start <= r.last + 1) {
                        r.last += h.new_count;
                    }
                    ranges.items[write_idx] = r;
                    write_idx += 1;
                } else {
                    const h_end = h.old_start + h.old_count - 1;
                    const delta: i64 = @as(i64, h.new_count) - @as(i64, h.old_count);
                    if (h_end < r.first) {
                        r.first = @intCast(@as(i64, r.first) + delta);
                        r.last = @intCast(@as(i64, r.last) + delta);
                        ranges.items[write_idx] = r;
                        write_idx += 1;
                    } else if (h.old_start > r.last) {
                        ranges.items[write_idx] = r;
                        write_idx += 1;
                    } else if (h.new_count == 0) {
                        if (h.old_start <= r.first and h_end >= r.last) {
                            continue;
                        } else if (h.old_start <= r.first) {
                            r.first = h.old_start;
                            r.last = @intCast(@as(i64, r.last) + delta);
                        } else if (h_end >= r.last) {
                            r.last = h.old_start - 1;
                        } else {
                            r.last = @intCast(@as(i64, r.last) + delta);
                        }
                        ranges.items[write_idx] = r;
                        write_idx += 1;
                    } else {
                        r.first = @min(r.first, h.old_start);
                        r.last = @intCast(@as(i64, @max(r.last, h_end)) + delta);
                        ranges.items[write_idx] = r;
                        write_idx += 1;
                    }
                }
            }
            ranges.shrinkRetainingCapacity(write_idx);
            if (h.new_count > 0) {
                try ranges.append(gpa, .{
                    .first = h.old_start,
                    .last = h.old_start + h.new_count - 1,
                });
            }
        }
        coalesce_ranges(ranges);
    }

    /// Resolves `first..last` against the current file on disk, mapping untouched ranges from
    /// earlier read views through tool-applied `edit_hunks`, allowing immediate follow-up edits
    /// on newly written lines, and refusing externally modified files.
    pub fn resolve_edit_range(
        self: *ReadHistory,
        canonical_path: []const u8,
        bytes: []const u8,
        mtime_ns: ?i96,
        first: u32,
        last: u32,
    ) EditRangeResolution {
        const rec = self.files.getPtr(canonical_path) orelse return .not_shown;
        if (rec.valid and rec.shown.items.len > 0) {
            const matched = record_matches(rec, bytes, mtime_ns);
            const prefix: u32 = if (matched)
                std.math.maxInt(u32)
            else
                unchanged_prefix_lines(rec.line_hashes.items, bytes);
            const covered = range_in_list(rec.shown.items, first, last);
            if (last <= prefix) {
                if (covered) return .{ .exact = .{ .first = first, .last = last } };
                return .not_shown;
            }
            if (covered and range_hashes_match(rec.line_hashes.items, bytes, first, last)) {
                return .{ .exact = .{ .first = first, .last = last } };
            }
            if (rec.shown.items.len > 0 and rec.line_hashes.items.len > 0) {
                std.mem.swap(std.ArrayList(LineRange), &rec.stale_shown, &rec.shown);
                std.mem.swap(std.ArrayList(u64), &rec.stale_line_hashes, &rec.line_hashes);
                std.mem.swap(std.ArrayList(u64), &rec.stale_trimmed_hashes, &rec.trimmed_hashes);
                std.mem.swap(std.ArrayList([2]u8), &rec.stale_line_tags, &rec.line_tags);
            }
            rec.valid = false;
            rec.has_edit_state = false;
            rec.shown.clearRetainingCapacity();
            rec.line_hashes.clearRetainingCapacity();
            rec.trimmed_hashes.clearRetainingCapacity();
            rec.line_tags.clearRetainingCapacity();
            return .changed;
        }
        if (rec.has_edit_state and
            (rec.view_shown.items.len > 0 or rec.written_ranges.items.len > 0))
        {
            const matched = edit_matches(rec, bytes, mtime_ns);
            const prefix: u32 = if (matched)
                std.math.maxInt(u32)
            else
                unchanged_prefix_lines(rec.edit_line_hashes.items, bytes);
            if (range_in_list(rec.written_ranges.items, first, last)) {
                if (last <= prefix or
                    range_hashes_match(rec.edit_line_hashes.items, bytes, first, last))
                {
                    return .{ .exact = .{ .first = first, .last = last } };
                }
            }
            var covered = false;
            for (rec.view_shown.items) |r| {
                if (r.first <= first and last <= r.last) {
                    covered = true;
                    break;
                }
            }
            if (covered) {
                if (map_through_hunks(rec.edit_hunks.items, first, last)) |cur| {
                    if (cur.last <= prefix or
                        range_hashes_match(rec.edit_line_hashes.items, bytes, cur.first, cur.last))
                    {
                        if (cur.first == first and cur.last == last) return .{ .exact = cur };
                        return .{ .mapped = .{
                            .orig = .{ .first = first, .last = last },
                            .mapped = cur,
                        } };
                    }
                } else if (matched) return .touched;
            } else if (matched) {
                return .not_shown;
            }
            if (!matched) {
                if (rec.written_ranges.items.len > 0 and rec.edit_line_hashes.items.len > 0) {
                    std.mem.swap(std.ArrayList(LineRange), &rec.stale_shown, &rec.written_ranges);
                    std.mem.swap(
                        std.ArrayList(u64),
                        &rec.stale_line_hashes,
                        &rec.edit_line_hashes,
                    );
                    std.mem.swap(
                        std.ArrayList(u64),
                        &rec.stale_trimmed_hashes,
                        &rec.edit_trimmed_hashes,
                    );
                    std.mem.swap(std.ArrayList([2]u8), &rec.stale_line_tags, &rec.edit_line_tags);
                }
                rec.has_edit_state = false;
                rec.view_shown.clearRetainingCapacity();
                rec.edit_hunks.clearRetainingCapacity();
                rec.written_ranges.clearRetainingCapacity();
                rec.edit_line_hashes.clearRetainingCapacity();
                rec.edit_trimmed_hashes.clearRetainingCapacity();
                rec.edit_line_tags.clearRetainingCapacity();
                return .changed;
            }
            return .not_shown;
        }
        if (rec.stale_shown.items.len > 0 and rec.stale_line_hashes.items.len > 0) {
            const prefix = unchanged_prefix_lines(rec.stale_line_hashes.items, bytes);
            const covered = range_in_list(rec.stale_shown.items, first, last);
            if (last <= prefix) {
                if (covered) return .{ .exact = .{ .first = first, .last = last } };
                return .not_shown;
            }
            if (covered and range_hashes_match(rec.stale_line_hashes.items, bytes, first, last)) {
                return .{ .exact = .{ .first = first, .last = last } };
            }
        }
        if (!rec.ever_shown) return .not_shown;
        const expected_size = if (rec.has_edit_digest) rec.edit_size else rec.size;
        const expected_sha = if (rec.has_edit_digest) rec.edit_sha256 else rec.sha256;
        if (bytes.len == expected_size) {
            const digest = sha256_bytes(bytes);
            if (std.mem.eql(u8, &expected_sha, &digest)) return .not_shown;
        }
        return .changed;
    }
    /// Where `edit_hunks` moved `first..last`; null when a hunk changed a line of the range.
    fn map_through_hunks(hunks: []const LineHunk, first: u32, last: u32) ?LineRange {
        var cur: LineRange = .{ .first = first, .last = last };
        for (hunks) |h| {
            const old_end = h.old_start + h.old_count;
            const above = if (h.old_count == 0) h.old_start <= cur.first else old_end <= cur.first;
            if (above) {
                const delta: i64 = @as(i64, h.new_count) - @as(i64, h.old_count);
                cur.first = @intCast(@as(i64, cur.first) + delta);
                cur.last = @intCast(@as(i64, cur.last) + delta);
            } else if (h.old_start <= cur.last) return null;
        }
        return cur;
    }

    /// Recovery for tags of the view before the session's own edits: only for lines that no edit
    /// changed, and only when their one match on disk is where the edits moved them.
    fn check_moved_recovery(
        rec: *const FileRecord,
        disk_lines: []const []const u8,
        disk_bytes: []const u8,
        first: u32,
        last: u32,
        first_tag: ?[2]u8,
        last_tag: ?[2]u8,
    ) TagRecovery {
        if (!range_in_list(rec.view_shown.items, first, last)) return .unverified;
        const moved = map_through_hunks(rec.edit_hunks.items, first, last) orelse
            return .unverified;
        const recovery = check_snapshot_recovery(
            rec.stale_shown.items,
            rec.stale_line_hashes.items,
            rec.stale_trimmed_hashes.items,
            rec.stale_line_tags.items,
            disk_lines,
            disk_bytes,
            first,
            last,
            first_tag,
            last_tag,
        );
        return switch (recovery) {
            .relocated => |found| if (found.first == moved.first and found.last == moved.last)
                recovery
            else
                .unverified,
            .whitespace_only, .diverged, .unverified => .unverified,
        };
    }
    /// Compares an edit's requested range and tag(s) against the recorded `ReadHistory` context
    /// snapshot for `canonical_path` vs current disk lines. NEVER returns `.whitespace_only` or
    /// `.relocated` unless `[first, last]` was shown for THIS file and all provided tag(s) match
    /// the recorded snapshot's tags at `[first, last]`.
    pub fn verify_tag_recovery(
        self: *const ReadHistory,
        canonical_path: []const u8,
        disk_lines: []const []const u8,
        disk_bytes: []const u8,
        first: u32,
        last: u32,
        first_tag: ?[2]u8,
        last_tag: ?[2]u8,
    ) TagRecovery {
        if (first == 0 or last < first) return .unverified;
        if (first_tag == null and last_tag == null) return .unverified;
        const rec = self.files.getPtr(canonical_path) orelse return .unverified;

        if (rec.valid) {
            if (rec.shown.items.len > 0 and rec.line_tags.items.len > 0 and
                range_in_list(rec.shown.items, first, last))
            {
                return check_snapshot_recovery(
                    rec.shown.items,
                    rec.line_hashes.items,
                    rec.trimmed_hashes.items,
                    rec.line_tags.items,
                    disk_lines,
                    disk_bytes,
                    first,
                    last,
                    first_tag,
                    last_tag,
                );
            }
            return .unverified;
        }
        if (rec.has_edit_state and rec.written_ranges.items.len > 0 and
            rec.edit_line_tags.items.len > 0 and
            range_in_list(rec.written_ranges.items, first, last))
        {
            const recovery = check_snapshot_recovery(
                rec.written_ranges.items,
                rec.edit_line_hashes.items,
                rec.edit_trimmed_hashes.items,
                rec.edit_line_tags.items,
                disk_lines,
                disk_bytes,
                first,
                last,
                first_tag,
                last_tag,
            );
            if (recovery != .unverified) return recovery;
            return check_moved_recovery(
                rec,
                disk_lines,
                disk_bytes,
                first,
                last,
                first_tag,
                last_tag,
            );
        }
        if (rec.stale_shown.items.len > 0 and rec.stale_line_tags.items.len > 0) {
            return check_snapshot_recovery(
                rec.stale_shown.items,
                rec.stale_line_hashes.items,
                rec.stale_trimmed_hashes.items,
                rec.stale_line_tags.items,
                disk_lines,
                disk_bytes,
                first,
                last,
                first_tag,
                last_tag,
            );
        }
        return .unverified;
    }

    fn check_snapshot_recovery(
        shown: []const LineRange,
        ctx_hashes: []const u64,
        ctx_trimmed: []const u64,
        ctx_tags: []const [2]u8,
        disk_lines: []const []const u8,
        disk_bytes: []const u8,
        first: u32,
        last: u32,
        first_tag: ?[2]u8,
        last_tag: ?[2]u8,
    ) TagRecovery {
        if (last > ctx_hashes.len or last > ctx_trimmed.len or last > ctx_tags.len) {
            return .unverified;
        }
        if (!range_in_list(shown, first, last)) return .unverified;
        if (first_tag) |wt| {
            if (!std.mem.eql(u8, &ctx_tags[first - 1], &wt)) return .unverified;
        }
        if (last_tag) |wt| {
            if (!std.mem.eql(u8, &ctx_tags[last - 1], &wt)) return .unverified;
        }

        // 1. Trailing-whitespace / CRLF-only change at `[first, last]`.
        if (last <= disk_lines.len) {
            var all_trimmed_match = true;
            var k: u32 = first;
            while (k <= last) : (k += 1) {
                const trimmed = std.mem.trimEnd(u8, disk_lines[k - 1], " \t\r");
                if (std.hash.Wyhash.hash(0, trimmed) != ctx_trimmed[k - 1]) {
                    all_trimmed_match = false;
                    break;
                }
            }
            if (all_trimmed_match) {
                var nearby_conflict = false;
                if (first_tag) |wt| {
                    const actual = model_text.line_tag(disk_lines[first - 1]);
                    if (!std.mem.eql(u8, &actual, &wt) and
                        has_nearby_tag_on_disk(disk_lines, first, wt, 16))
                    {
                        nearby_conflict = true;
                    }
                }
                if (!nearby_conflict) {
                    if (last_tag) |wt| {
                        const actual = model_text.line_tag(disk_lines[last - 1]);
                        if (!std.mem.eql(u8, &actual, &wt) and
                            has_nearby_tag_on_disk(disk_lines, last, wt, 16))
                        {
                            nearby_conflict = true;
                        }
                    }
                }
                if (!nearby_conflict) return .whitespace_only;
                return .diverged;
            }
        }

        // 2. Context-verified unique full-block shift recovery.
        const max_shift: i32 = if (last > first) 256 else 64;
        if (find_unique_hash_shift(ctx_hashes, disk_bytes, first, last, max_shift, false)) |rel| {
            return .{ .relocated = rel };
        }
        if (last > first) {
            if (find_unique_hash_shift(
                ctx_trimmed,
                disk_bytes,
                first,
                last,
                max_shift,
                true,
            )) |rel| {
                return .{ .relocated = rel };
            }
        }
        return .diverged;
    }

    fn has_nearby_tag_on_disk(
        disk_lines: []const []const u8,
        around: u32,
        want: [2]u8,
        radius: u32,
    ) bool {
        const total: u32 = @intCast(disk_lines.len);
        if (total == 0) return false;
        const lo: u32 = if (around > radius) around - radius else 1;
        const hi: u32 = @min(total, around + radius);
        var ln = lo;
        while (ln <= hi) : (ln += 1) {
            if (ln == around) continue;
            const actual = model_text.line_tag(disk_lines[ln - 1]);
            if (std.mem.eql(u8, &actual, &want)) return true;
        }
        return false;
    }

    fn find_unique_hash_shift(
        ctx_hashes: []const u64,
        disk_bytes: []const u8,
        first: u32,
        last: u32,
        max_shift: i32,
        trimmed: bool,
    ) ?LineRange {
        const span: usize = @intCast(last - first + 1);
        const target = ctx_hashes[first - 1 .. last];
        const min_start: u32 = if (first > @as(u32, @intCast(max_shift)))
            first - @as(u32, @intCast(max_shift))
        else
            1;
        const max_start: u32 = first + @as(u32, @intCast(max_shift));
        const max_needed_line: u32 = max_start + @as(u32, @intCast(span)) - 1;

        var pos: usize = 0;
        var line_no: u32 = 1;
        // Ring buffer of hashed disk lines within `[min_start, max_needed_line]` would need
        // dynamic size; scan with a rolling window or direct line-start offsets for the window.
        var win_hashes: [512 + 256]u64 = undefined;
        // For very large blocks (>256 lines), compare directly by streaming line hashes.
        if (span <= 256) {
            var win_len: usize = 0;
            while (pos < disk_bytes.len and line_no <= max_needed_line) : (line_no += 1) {
                const nl = std.mem.findScalarPos(u8, disk_bytes, pos, '\n');
                const end = if (nl) |idx| idx + 1 else disk_bytes.len;
                if (line_no >= min_start and win_len < win_hashes.len) {
                    win_hashes[win_len] = hash_raw_line(disk_bytes[pos..end], nl != null, trimmed);
                    win_len += 1;
                }
                pos = end;
            }
            if (win_len < span) return null;
            var found: ?LineRange = null;
            var off: usize = 0;
            while (off + span <= win_len) : (off += 1) {
                const cand_first: u32 = min_start + @as(u32, @intCast(off));
                if (cand_first > max_start) continue;
                if (std.mem.eql(u64, win_hashes[off .. off + span], target)) {
                    if (found != null) return null;
                    found = .{
                        .first = cand_first,
                        .last = cand_first + @as(u32, @intCast(span)) - 1,
                    };
                }
            }
            if (found) |f| {
                if (f.first == first) return null;
                return f;
            }
            return null;
        }
        return null;
    }

    fn hash_raw_line(raw_with_nl: []const u8, has_nl: bool, trimmed: bool) u64 {
        if (!trimmed) return std.hash.Wyhash.hash(0, raw_with_nl);
        const no_nl = if (has_nl and raw_with_nl.len > 0)
            raw_with_nl[0 .. raw_with_nl.len - 1]
        else
            raw_with_nl;
        return std.hash.Wyhash.hash(0, std.mem.trimEnd(u8, no_nl, " \t\r"));
    }

    fn range_in_list(ranges: []const LineRange, first: u32, last: u32) bool {
        for (ranges) |r| {
            if (r.first <= first and last <= r.last) return true;
        }
        return false;
    }

    fn range_hashes_match(
        saved: []const u64,
        bytes: []const u8,
        first: u32,
        last: u32,
    ) bool {
        if (first == 0 or last < first or last > saved.len) return false;
        var pos: usize = 0;
        var line_no: u32 = 1;
        while (pos < bytes.len and line_no <= last) : (line_no += 1) {
            const nl = std.mem.findScalarPos(u8, bytes, pos, '\n');
            const end = if (nl) |idx| idx + 1 else bytes.len;
            if (line_no >= first) {
                if (std.hash.Wyhash.hash(0, bytes[pos..end]) != saved[line_no - 1]) return false;
            }
            pos = end;
        }
        return line_no > last;
    }

    fn record_matches(rec: *const FileRecord, bytes: []const u8, mtime_ns: ?i96) bool {
        if (rec.size != bytes.len) return false;
        if (rec.mtime_ns != null and mtime_ns != null and rec.mtime_ns.? != mtime_ns.?) {
            return false;
        }
        const digest = sha256_bytes(bytes);
        return std.mem.eql(u8, &rec.sha256, &digest);
    }

    fn edit_matches(rec: *const FileRecord, bytes: []const u8, mtime_ns: ?i96) bool {
        if (rec.edit_size != bytes.len) return false;
        if (rec.edit_mtime_ns != null and mtime_ns != null and
            rec.edit_mtime_ns.? != mtime_ns.?)
        {
            return false;
        }
        const digest = sha256_bytes(bytes);
        return std.mem.eql(u8, &rec.edit_sha256, &digest);
    }

    fn hash_lines_into(
        gpa: Allocator,
        out: *std.ArrayList(u64),
        bytes: []const u8,
    ) Allocator.Error!void {
        out.clearRetainingCapacity();
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (out.items.len >= LINE_HASHES_MAX) {
                out.clearRetainingCapacity();
                return;
            }
            const nl = std.mem.findScalarPos(u8, bytes, pos, '\n');
            const end = if (nl) |idx| idx + 1 else bytes.len;
            try out.append(gpa, std.hash.Wyhash.hash(0, bytes[pos..end]));
            pos = end;
        }
    }

    fn snapshot_lines_into(
        gpa: Allocator,
        hashes: *std.ArrayList(u64),
        trimmed_hashes: *std.ArrayList(u64),
        tags: *std.ArrayList([2]u8),
        bytes: []const u8,
    ) Allocator.Error!void {
        hashes.clearRetainingCapacity();
        trimmed_hashes.clearRetainingCapacity();
        tags.clearRetainingCapacity();
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (hashes.items.len >= LINE_HASHES_MAX) {
                hashes.clearRetainingCapacity();
                trimmed_hashes.clearRetainingCapacity();
                tags.clearRetainingCapacity();
                return;
            }
            const nl = std.mem.findScalarPos(u8, bytes, pos, '\n');
            const end = if (nl) |idx| idx + 1 else bytes.len;
            const no_nl = if (nl) |idx| bytes[pos..idx] else bytes[pos..bytes.len];
            const no_cr = std.mem.trimEnd(u8, no_nl, "\r");
            const trimmed = std.mem.trimEnd(u8, no_nl, " \t\r");
            try hashes.append(gpa, std.hash.Wyhash.hash(0, bytes[pos..end]));
            try trimmed_hashes.append(gpa, std.hash.Wyhash.hash(0, trimmed));
            try tags.append(gpa, model_text.line_tag(no_cr));
            pos = end;
        }
    }

    fn unchanged_prefix_lines(saved: []const u64, bytes: []const u8) u32 {
        if (saved.len == 0) return 0;
        var pos: usize = 0;
        var matched: u32 = 0;
        while (pos < bytes.len and matched < saved.len) {
            const nl = std.mem.findScalarPos(u8, bytes, pos, '\n');
            const end = if (nl) |idx| idx + 1 else bytes.len;
            if (std.hash.Wyhash.hash(0, bytes[pos..end]) != saved[matched]) break;
            matched += 1;
            pos = end;
        }
        return matched;
    }

    fn clamp_ranges_max(ranges: *std.ArrayList(LineRange), max_line: u32) void {
        if (max_line == 0) {
            ranges.clearRetainingCapacity();
            return;
        }
        var write_idx: usize = 0;
        for (ranges.items) |r| {
            if (r.first > max_line) continue;
            ranges.items[write_idx] = .{
                .first = r.first,
                .last = @min(r.last, max_line),
            };
            write_idx += 1;
        }
        ranges.shrinkRetainingCapacity(write_idx);
    }

    fn clamp_view_shown_by_prefix(
        view_shown: *std.ArrayList(LineRange),
        hunks: []const LineHunk,
        max_post_line: u32,
    ) void {
        var cap: i64 = max_post_line;
        var idx: usize = hunks.len;
        while (idx > 0) {
            idx -= 1;
            const h = hunks[idx];
            const h_start: i64 = h.old_start;
            const h_new_end: i64 = h_start + h.new_count;
            if (cap < h_start) continue;
            if (cap < h_new_end) {
                cap = h_start - 1;
            } else {
                cap -= @as(i64, h.new_count) - @as(i64, h.old_count);
            }
        }
        clamp_ranges_max(view_shown, if (cap <= 0) 0 else @intCast(cap));
    }
};

/// Computes a single bounding `LineHunk` transforming `before_lines` into `after_lines`.
pub fn compute_diff_hunk(
    before_lines: []const []const u8,
    after_lines: []const []const u8,
) ?LineHunk {
    var prefix: usize = 0;
    while (prefix < before_lines.len and prefix < after_lines.len and
        std.mem.eql(u8, before_lines[prefix], after_lines[prefix])) : (prefix += 1)
    {}
    var b_end: usize = before_lines.len;
    var a_end: usize = after_lines.len;
    while (b_end > prefix and a_end > prefix and
        std.mem.eql(u8, before_lines[b_end - 1], after_lines[a_end - 1]))
    {
        b_end -= 1;
        a_end -= 1;
    }
    const old_count: u32 = @intCast(b_end - prefix);
    const new_count: u32 = @intCast(a_end - prefix);
    if (old_count == 0 and new_count == 0) return null;
    return .{
        .old_start = @intCast(prefix + 1),
        .old_count = old_count,
        .new_count = new_count,
    };
}

pub fn sha256_bytes(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn line_range_less(_: void, a: LineRange, b: LineRange) bool {
    if (a.first != b.first) return a.first < b.first;
    return a.last < b.last;
}

/// Sorts and merges overlapping or adjacent 1-based inclusive ranges in place.
pub fn coalesce_ranges(list: *std.ArrayList(LineRange)) void {
    if (list.items.len <= 1) return;
    std.mem.sort(LineRange, list.items, {}, line_range_less);
    var write: usize = 0;
    for (list.items[1..]) |curr| {
        var prev = &list.items[write];
        if (curr.first <= prev.last +| 1) {
            if (curr.last > prev.last) prev.last = curr.last;
        } else {
            write += 1;
            list.items[write] = curr;
        }
    }
    list.shrinkRetainingCapacity(write + 1);
}

/// Subtracts already-`shown` ranges from `asked` ranges, returning sorted coalesced unseen ranges.
pub fn subtract_shown(
    arena: Allocator,
    asked: []const LineRange,
    shown: []const LineRange,
) Allocator.Error![]const LineRange {
    var pending: std.ArrayList(LineRange) = .empty;
    for (asked) |r| {
        if (r.first > 0 and r.last >= r.first) try pending.append(arena, r);
    }
    if (pending.items.len == 0 or shown.len == 0) {
        coalesce_ranges(&pending);
        return pending.items;
    }
    coalesce_ranges(&pending);

    var out: std.ArrayList(LineRange) = .empty;
    for (pending.items) |req_r| {
        var cur_first = req_r.first;
        const cur_last = req_r.last;
        for (shown) |s| {
            if (s.last < cur_first) continue;
            if (s.first > cur_last) break;
            if (s.first > cur_first) {
                try out.append(arena, .{ .first = cur_first, .last = s.first - 1 });
            }
            if (s.last >= cur_last) {
                cur_first = cur_last +| 1;
                break;
            }
            cur_first = s.last + 1;
        }
        if (cur_first <= cur_last) {
            try out.append(arena, .{ .first = cur_first, .last = cur_last });
        }
    }
    coalesce_ranges(&out);
    return out.items;
}

/// Formats the one-line unchanged header: `unchanged since call N; shown lines a-b\n`.
pub fn format_unchanged_header(
    arena: Allocator,
    call_num: u32,
    shown: []const LineRange,
) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("unchanged since call {d}; shown lines ", .{call_num}) catch return error.OutOfMemory;
    for (shown, 0..) |r, idx| {
        if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{d}-{d}", .{ r.first, r.last }) catch return error.OutOfMemory;
    }
    w.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

/// Resolves a workspace-relative or absolute path to its canonical key for `ReadHistory`.
pub fn resolve_canonical_path(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    raw_path: []const u8,
) Allocator.Error![]const u8 {
    if (raw_path.len == 0) return "";
    const joined = if (std.fs.path.isAbsolute(raw_path) or root_path.len == 0)
        raw_path
    else
        try std.fs.path.join(arena, &.{ root_path, raw_path });
    return Io.Dir.cwd().realPathFileAlloc(io, joined, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.fs.path.resolve(arena, &.{joined}),
    };
}

/// Loads a regular text file's bytes, mtime, lines, and canonical path; returns null if unreadable
/// or binary.
pub fn load_file_identity(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    raw_path: []const u8,
) Allocator.Error!?FileIdentity {
    if (raw_path.len == 0) return null;
    const joined = if (std.fs.path.isAbsolute(raw_path) or root_path.len == 0)
        raw_path
    else
        try std.fs.path.join(arena, &.{ root_path, raw_path });
    var file = Io.Dir.cwd().openFile(io, joined, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    if (st.kind != .file or st.size > FILE_BYTES_MAX) return null;

    var reader_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    const probe = bytes[0..@min(bytes.len, BINARY_PROBE_BYTES)];
    if (std.mem.findScalar(u8, probe, 0) != null) return null;

    const canonical = Io.Dir.cwd().realPathFileAlloc(io, joined, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try std.fs.path.resolve(arena, &.{joined}),
    };
    const lines = try line_finder.split_lines(arena, bytes);
    return .{
        .canonical_path = canonical,
        .display_path = clean_display_path(raw_path),
        .bytes = bytes,
        .lines = lines,
        .mtime_ns = st.mtime.nanoseconds,
    };
}

/// Renders only `unseen` ranges from `id` in fx2 format under `budget`, returning rendered text and
/// the actual ranges rendered.
pub fn render_unseen_ranges(
    arena: Allocator,
    id: FileIdentity,
    unseen: []const LineRange,
    budget: usize,
) Allocator.Error!struct { text: []const u8, shown: []const LineRange } {
    if (unseen.len == 0) return .{ .text = "", .shown = &.{} };
    const loaded: LoadedFile = .{
        .display_path = id.display_path,
        .bytes = id.bytes,
        .total = @intCast(id.lines.len),
        .base = 0,
        .lines = id.lines,
    };
    const res = try run_ranges(arena, loaded, unseen, budget, budget);
    var actually_shown: std.ArrayList(LineRange) = .empty;
    for (res.entries) |entry| {
        if (entry.first > 0 and entry.last >= entry.first) {
            try actually_shown.append(arena, .{ .first = entry.first, .last = entry.last });
        }
    }
    return .{ .text = res.text, .shown = actually_shown.items };
}

/// Renders a bare default `read{path}` (whole file up to `line_cap` lines and `byte_cap` bytes)
/// in fx2 format. When cut, appends a single cut line naming the exact one-call read for the rest.
pub fn render_default_read(
    arena: Allocator,
    id: FileIdentity,
    line_cap: u32,
    byte_cap: usize,
) Allocator.Error!struct { text: []const u8, last: u32, truncated: bool } {
    const total: u32 = @intCast(id.lines.len);
    if (total == 0) {
        return .{
            .text = try std.fmt.allocPrint(arena, "({s} is empty)", .{id.display_path}),
            .last = 0,
            .truncated = false,
        };
    }
    const max_lines: u32 = @min(total, line_cap);
    const reserve: usize = 200;
    const budget = byte_cap -| reserve;
    var used: usize = 0;
    var count: u32 = 0;
    while (count < max_lines) : (count += 1) {
        const row_bytes = 8 + id.lines[count].len;
        if (count > 0 and used + row_bytes > budget) break;
        used += row_bytes;
    }
    const last: u32 = count;
    const truncated = last < total;
    var out: Io.Writer.Allocating = .init(arena);
    model_text.read(&out.writer, id.display_path, 1, total, id.lines[0..last]) catch {
        return error.OutOfMemory;
    };
    if (truncated) {
        out.writer.print(
            "[cut at line {d} of {d}; read{{path=\"{s}\", lines={{{d}, {d}}}}} reads the rest]\n",
            .{ last, total, id.display_path, last + 1, total },
        ) catch return error.OutOfMemory;
    }
    return .{ .text = out.written(), .last = last, .truncated = truncated };
}

/// Closed mode enum for unified `read{}`.
pub const ReadMode = enum {
    slice,
    whole,
    lines,
    ranges,
    json,
    jsonl,
    outline,
    symbol,
    region,
    tail,
    match,
    batch,
    /// Parses a closed `ReadMode` from text, rejecting unknown values.
    pub fn parse(raw: []const u8) error{InvalidEnum}!ReadMode {
        return std.meta.stringToEnum(ReadMode, raw) orelse error.InvalidEnum;
    }
};

/// Line-targeted region request (`region={line, context?}`).
pub const RegionSpec = struct {
    line: u32,
    context: u32 = 0,
};

/// Typed error set for unified `read{}`.
pub const ReadError = Allocator.Error || error{
    MissingTarget,
    InvalidCombination,
    InvalidEnum,
    UnknownHandle,
    MissingFile,
    IsDir,
    BinaryFile,
    FileTooLarge,
    InvalidJson,
    SymbolNotFound,
    InvalidRegex,
    IoError,
};

/// The canonical named fields accepted by unified `read{}` (excluding call options).
pub const REQUEST_FIELDS = surface.READ_REQUEST_FIELDS;

/// Safe forgiving aliases accepted by unified `read{}` alongside canonical `REQUEST_FIELDS`.
pub const REQUEST_ALIASES = surface.READ_ALIASES;
pub const ACCEPTED_FIELDS = surface.READ_ACCEPTED;

pub fn is_alias(key: []const u8) bool {
    const field = std.meta.stringToEnum(surface.ReadField, key) orelse return false;
    return field.class() == .alias;
}

comptime {
    for (REQUEST_FIELDS) |name| assert(@hasField(ReadRequest, name));
    // ReadRequest also holds `ranges`, populated from `lines={...}`.
    assert(REQUEST_FIELDS.len + 1 == @typeInfo(ReadRequest).@"struct".field_names.len);
}
/// Typed request for unified & batch `read{}`.
pub const ReadRequest = struct {
    path: ?[]const u8 = null,
    paths: []const []const u8 = &.{},
    qid: ?[]const u8 = null,
    offset: ?u32 = null,
    limit: ?u32 = null,
    whole: bool = false,
    lines: bool = false,
    ranges: []const LineRange = &.{},
    json: bool = false,
    jsonl: bool = false,
    outline: bool = false,
    symbol: ?[]const u8 = null,
    symbols: []const []const u8 = &.{},
    region: ?RegionSpec = null,
    tail: ?u32 = null,
    match: ?[]const u8 = null,
    match_regex: bool = false,
    max_bytes: ?usize = null,
    /// Accepted as in grep{} and edit{}. A read names its files and has a limit of its own, so
    /// it reads a huge file also without the flag.
    huge: bool = false,

    /// Closed-set description of why a `ReadRequest` option combination is invalid.
    pub const CombinationError = union(enum) {
        multiple_targets,
        zero_offset,
        zero_limit,
        invalid_tail: u32,
        zero_region_line,
        match_regex_without_match,
        too_many_ranges: usize,
        invalid_line_range: LineRange,
        conflicting_modes: struct { first: []const u8, second: []const u8 },
        batch_with_mode: []const u8,
        batch_outline_with_window,
        mode_with_window: []const u8,
        match_with_mode: []const u8,
    };

    /// Returns the specific `CombinationError` for an invalid option combination, or null if valid
    /// (excluding missing target, which is `error.MissingTarget`).
    pub fn validate_combination(self: ReadRequest) ?CombinationError {
        const has_path = if (self.path) |p| p.len > 0 else false;
        const has_paths = self.paths.len > 0;
        const has_qid = if (self.qid) |q| q.len > 0 else false;
        const targets: u8 =
            @as(u8, @intFromBool(has_path)) +
            @as(u8, @intFromBool(has_paths)) +
            @as(u8, @intFromBool(has_qid));
        if (targets > 1) return .multiple_targets;

        if (self.offset) |off| if (off == 0) return .zero_offset;
        if (self.limit) |lim| if (lim == 0) return .zero_limit;
        if (self.tail) |n| if (n == 0 or n > TAIL_LINES_MAX) return .{ .invalid_tail = n };
        if (self.region) |reg| if (reg.line == 0) return .zero_region_line;
        if (self.match_regex and self.match == null) return .match_regex_without_match;
        if (self.ranges.len > RANGES_MAX) return .{ .too_many_ranges = self.ranges.len };
        for (self.ranges) |r| {
            if (r.first == 0 or r.last == 0 or r.first > r.last) {
                return .{ .invalid_line_range = r };
            }
        }

        const has_symbol = (self.symbol != null and self.symbol.?.len > 0) or
            self.symbols.len > 0;
        const has_ranges = self.ranges.len > 0;
        const active_modes = [_]struct { active: bool, name: []const u8 }{
            .{ .active = self.whole, .name = "whole" },
            .{ .active = self.lines, .name = "lines=true" },
            .{ .active = has_ranges and !self.outline, .name = "lines={...}" },
            .{ .active = self.json, .name = "json" },
            .{ .active = self.jsonl, .name = "jsonl" },
            .{ .active = self.outline, .name = "outline" },
            .{ .active = has_symbol, .name = "symbol" },
            .{ .active = self.region != null, .name = "region" },
            .{ .active = self.tail != null, .name = "tail" },
        };
        var first_mode: ?[]const u8 = null;
        for (active_modes) |m| {
            if (!m.active) continue;
            if (first_mode) |prev| {
                return .{ .conflicting_modes = .{ .first = prev, .second = m.name } };
            }
            first_mode = m.name;
        }

        const has_window = self.offset != null or self.limit != null;

        if (has_paths or has_qid) {
            if (first_mode) |mode_name| {
                const allow_batch_ranges = has_ranges and self.ranges.len == 1;
                const allow_batch_tail = self.tail != null;
                if (!self.outline and !allow_batch_ranges and !allow_batch_tail) {
                    return .{ .batch_with_mode = mode_name };
                }
            }
            if (self.match != null) return .{ .batch_with_mode = "match" };
            if (self.outline and has_window) return .batch_outline_with_window;
            if (has_ranges and has_window) return .{ .mode_with_window = "lines={...}" };
            if (self.tail != null and has_window) return .{ .mode_with_window = "tail" };
            return null;
        }

        if (self.match != null) {
            if (first_mode) |mode_name| {
                if (self.tail == null) return .{ .match_with_mode = mode_name };
            }
        }

        if (has_window) {
            if (self.whole) return .{ .mode_with_window = "whole" };
            if (has_ranges) return .{ .mode_with_window = "lines={...}" };
            if (self.json) return .{ .mode_with_window = "json" };
            if (self.outline) return .{ .mode_with_window = "outline" };
            if (has_symbol) return .{ .mode_with_window = "symbol" };
            if (self.region != null) return .{ .mode_with_window = "region" };
            if (self.tail != null) return .{ .mode_with_window = "tail" };
        }
        return null;
    }

    /// Validates option combinations and resolves the closed `ReadMode`.
    pub fn resolve_mode(self: ReadRequest) ReadError!ReadMode {
        const has_path = if (self.path) |p| p.len > 0 else false;
        const has_paths = self.paths.len > 0;
        const has_qid = if (self.qid) |q| q.len > 0 else false;
        if (!has_path and !has_paths and !has_qid) return error.MissingTarget;
        if (self.validate_combination() != null) return error.InvalidCombination;

        if (has_paths or has_qid) return .batch;
        if (self.whole) return .whole;
        if (self.lines) return .lines;
        // An outline with lines={...} is the outline of those lines.
        if (self.ranges.len > 0 and !self.outline) return .ranges;
        if (self.json) return .json;
        if (self.jsonl) return .jsonl;
        if (self.outline) return .outline;
        if ((self.symbol != null and self.symbol.?.len > 0) or self.symbols.len > 0) return .symbol;
        if (self.region != null) return .region;
        if (self.tail != null) return .tail;
        if (self.match != null) return .match;
        return .slice;
    }
};
/// Runtime context for executing a unified `read{}` call.
pub const ReadContext = struct {
    io: Io,
    root_path: []const u8,
    handles: ?*const query_session.VirtualHandleStore = null,
    finder: ?Finder = null,
    max_output_bytes: ?usize = null,
    file_lease: file_cache.Lease = .none,
};
/// One structural definition entry returned in `.outline` mode.
pub const OutlineItem = struct {
    name: []const u8,
    kind: []const u8,
    first: u32,
    last: u32,
    depth: u32,
    parent: ?[]const u8 = null,
    signature: []const u8 = "",
};

/// Per-entry payload variant matching the resolved `ReadMode`.
pub const Payload = union(enum) {
    text: []const u8,
    lines: []const []const u8,
    json_value: JsonValue,
    jsonl_values: []const JsonValue,
    outline: []const OutlineItem,
};

/// One file entry in a `ReadResult`.
pub const LuaData = struct {
    lines: ?[]const []const u8 = null,
    content: ?[]const u8 = null,
    first: u32 = 0,
    last: u32 = 0,
    truncated: bool = false,
};

pub const ReadEntry = struct {
    path: []const u8,
    first: u32,
    last: u32,
    total: u32,
    truncated: bool = false,
    payload: Payload,
    /// Optional wider Lua data view populated when a transport cap truncates `text` tighter
    /// than the pre-transport window budget (`read_data_bytes`).
    lua_data: ?LuaData = null,
    /// The definitions that a `.symbol` read shows; its payload is their text.
    definitions: []const OutlineItem = &.{},
    /// Raw UTF-8 bytes of the file when parsed into `.json_value` or `.jsonl_values`.
    raw_content: ?[]const u8 = null,
};

/// Structured result returned by unified `read{}`.
pub const ReadResult = struct {
    mode: ReadMode,
    entries: []const ReadEntry,
    truncated: bool,
    text: []const u8,
    /// The files of a batch that have no entry.
    files_left: usize = 0,
};

/// A read ends before the last line that `req` asks for. A shorter range that the call names, or
/// its own `max_bytes`, is no cut.
pub fn is_cut(req: ReadRequest, mode: ReadMode, entry: ReadEntry) bool {
    const last = if (entry.lua_data) |data| data.last else entry.last;
    const truncated = if (entry.lua_data) |data| data.truncated else entry.truncated;
    if (!truncated or req.max_bytes != null) return false;
    switch (mode) {
        .whole, .ranges, .tail, .region => return true,
        .match => {
            const limit = req.limit orelse return true;
            return std.mem.countScalar(u8, entry.payload.text, '\n') < limit;
        },
        .slice, .lines, .batch => {
            if (entry.first == 0 or entry.payload == .outline) return false;
            const asked = if (mode == .batch and req.ranges.len == 1)
                @min(entry.total, req.ranges[0].last)
            else
                asked_last(entry.first, req.limit, entry.total);
            return last < asked;
        },
        .outline, .symbol, .json, .jsonl => return false,
    }
}

/// The last line that a read from `first` asks for; with no `limit`, the end of the file.
pub fn asked_last(first: u32, limit: ?u32, total: u32) u32 {
    return if (limit) |lines| @min(total, first +| lines -| 1) else total;
}

/// The note for a part of the lines: `.content` has no sign of it.
pub fn cut_at_note(
    arena: Allocator,
    path: []const u8,
    last: u32,
    total: u32,
) Allocator.Error![]const u8 {
    return arena.print(
        "note: read{{}} cut {s} at line {d} of {d}: .content and .lines end there; " ++
            "read the rest with lines={{{d}, N}}",
        .{ path, last, total, last + 1 },
    );
}

/// A note when the result has a part of the lines or of the files that `req` asks for.
pub fn cut_note(arena: Allocator, req: ReadRequest, res: ReadResult) Allocator.Error!?[]const u8 {
    var note: std.ArrayList(u8) = .empty;
    var cut_count: u32 = 0;
    for (res.entries) |entry| {
        if (!is_cut(req, res.mode, entry)) continue;
        cut_count += 1;
        if (cut_count > 1) continue;
        const last = if (entry.lua_data) |data| data.last else entry.last;
        try note.appendSlice(arena, try cut_at_note(arena, entry.path, last, entry.total));
    }
    if (cut_count > 1) {
        try note.print(arena, "; more=true marks {d} more cut .entries", .{cut_count - 1});
    }
    if (res.files_left > 0) {
        if (note.items.len > 0) try note.append(arena, '\n');
        try note.print(
            arena,
            "note: read{{}} gave {d} of {d} files: read the others in a new call",
            .{ res.entries.len, res.entries.len + res.files_left },
        );
    }
    return if (note.items.len > 0) note.items else null;
}

/// Formats an actionable `Error:` / `Next step:` message without leaking absolute root paths.
pub fn format_request_error(
    arena: Allocator,
    err: ReadError,
    req: ReadRequest,
    target: []const u8,
) Allocator.Error![]const u8 {
    if (err == error.InvalidCombination) {
        if (req.validate_combination()) |detail| {
            return format_combination_error(arena, detail);
        }
    }
    return format_error(arena, err, target);
}

/// Formats an actionable `Error:` / `Next step:` message with workspace-aware `missing.zig` hints.
pub fn format_request_error_with_context(
    arena: Allocator,
    ctx: *const ReadContext,
    err: ReadError,
    req: ReadRequest,
    target: []const u8,
) Allocator.Error![]const u8 {
    if (err == error.InvalidCombination) {
        if (req.validate_combination()) |detail| {
            return format_combination_error(arena, detail);
        }
    }
    return format_error_with_context(arena, ctx, err, target);
}
fn format_combination_error(
    arena: Allocator,
    detail: ReadRequest.CombinationError,
) Allocator.Error![]const u8 {
    return switch (detail) {
        .multiple_targets => std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: pass only one of path=, paths=, or qid=.\n" ++
                "Next step: choose a single target (path=\"...\", paths={{...}}, or qid=r.qid).",
            .{},
        ),
        .zero_offset => std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: offset must be >= 1 (1-based line number).\n" ++
                "Next step: pass lines={{1, 100}}.",
            .{},
        ),
        .zero_limit => std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: limit must be >= 1.\n" ++
                "Next step: pass a positive limit=N.",
            .{},
        ),
        .invalid_tail => |n| std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: tail={d} must be between 1 and {d}.\n" ++
                "Next step: pass tail=50 (or omit tail= and use match=\"...\" to filter lines).",
            .{ n, TAIL_LINES_MAX },
        ),
        .zero_region_line => std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: region.line must be >= 1.\n" ++
                "Next step: pass a 1-based line number in region={{line=N}}.",
            .{},
        ),
        .match_regex_without_match => std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: match_regex=true requires match=\"...\".\n" ++
                "Next step: pass match=\"pattern\" alongside match_regex=true.",
            .{},
        ),
        .too_many_ranges => |n| std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: {d} line ranges exceed maximum {d}.\n" ++
                "Next step: combine adjacent ranges or split into two read{{}} calls.",
            .{ n, RANGES_MAX },
        ),
        .invalid_line_range => |r| std.fmt.allocPrint(
            arena,
            "Error: incompatible read option: invalid line range {{{d}, {d}}} " ++
                "(must be 1-based with start <= end).\n" ++
                "Next step: pass lines={{{d}, {d}}} with start >= 1 and start <= end.",
            .{ r.first, r.last, @max(r.first, 1), @max(r.last, @max(r.first, 1)) },
        ),
        .conflicting_modes => |pair| std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: {s} cannot be combined with {s}.\n" ++
                "Next step: drop one of {s} or {s} (use one read mode per call).",
            .{ pair.first, pair.second, pair.first, pair.second },
        ),
        .batch_with_mode => |mode_name| std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: paths/qid batch read cannot be combined " ++
                "with {s}.\nNext step: use paths/qid with optional limit=, lines={{a, b}}, " ++
                "tail=N, or outline=true, or pass a single path= for {s}.",
            .{ mode_name, mode_name },
        ),
        .batch_outline_with_window => std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: batch outline=true cannot be combined with " ++
                "offset/limit.\nNext step: remove offset/limit when using outline=true.",
            .{},
        ),
        .mode_with_window => |mode_name| std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: {s} cannot be combined with offset/limit.\n" ++
                "Next step: remove offset/limit or switch to a plain slice/match read.",
            .{mode_name},
        ),
        .match_with_mode => |mode_name| std.fmt.allocPrint(
            arena,
            "Error: incompatible read options: match=\"...\" cannot be combined with {s}.\n" ++
                "Next step: pick one read mode (whole=true, json=true, jsonl=true, " ++
                "lines={{a, b}}, tail=N, or match_regex=true).",
            .{mode_name},
        ),
    };
}

pub fn format_error(
    arena: Allocator,
    err: ReadError,
    target: []const u8,
) Allocator.Error![]const u8 {
    return switch (err) {
        error.MissingTarget => std.fmt.allocPrint(
            arena,
            "Error: read requires path=, paths=, or qid=.\n" ++
                "Next step: pass read{{path=\"...\"}} or read{{paths={{...}}}}.",
            .{},
        ),
        error.InvalidCombination => std.fmt.allocPrint(
            arena,
            "Error: incompatible read options combined.\n" ++
                "Next step: choose one mode (offset/limit, whole, lines, json, jsonl, " ++
                "outline, symbol, region, tail, or match).",
            .{},
        ),
        error.InvalidEnum => std.fmt.allocPrint(
            arena,
            "Error: unknown read mode.\n" ++
                "Next step: use a valid mode option.",
            .{},
        ),
        error.UnknownHandle => std.fmt.allocPrint(
            arena,
            "Error: unknown or expired handle: {s}\n" ++
                "Next step: re-run grep{{}}, files{{}}, or symbols{{}} to obtain a fresh qid.",
            .{target},
        ),
        error.MissingFile => blk: {
            const hint = last_error_detail.take(error.MissingFile, target) orelse "";
            const parent = std.fs.path.dirname(target) orelse "";
            // The hint names the nearest folder that exists and what it holds. A step that
            // lists the folder of the path would list a folder that can be missing too.
            if (hint.len > 0) {
                break :blk std.fmt.allocPrint(
                    arena,
                    "Error: file not found: {s}{s}\n" ++
                        "Next step: read a confirmed name above or run " ++
                        "files{{path=..., depth=1}}; never guess filenames.",
                    .{ target, hint },
                );
            }
            if (parent.len > 0) {
                break :blk std.fmt.allocPrint(
                    arena,
                    "Error: file not found: {s}{s}\n" ++
                        "Next step: run files{{path=\"{s}\", depth=1}} " ++
                        "to list matching files.",
                    .{ target, hint, parent },
                );
            }
            break :blk std.fmt.allocPrint(
                arena,
                "Error: file not found: {s}{s}\n" ++
                    "Next step: run files{{depth=1}} " ++
                    "to list files in the workspace.",
                .{ target, hint },
            );
        },
        error.IsDir => std.fmt.allocPrint(
            arena,
            "Error: path is a directory, not a file: {s}\n" ++
                "Next step: run files{{path=\"{s}\", depth=1}} " ++
                "to list its entries.",
            .{ target, target },
        ),
        error.BinaryFile => blk: {
            if (last_error_detail.take(error.BinaryFile, target)) |detail| {
                break :blk arena.dupe(u8, detail);
            }
            break :blk std.fmt.allocPrint(
                arena,
                "Error: binary file cannot be read as text: {s}\n" ++
                    "Next step: inspect metadata or target a text file instead.",
                .{target},
            );
        },
        error.FileTooLarge => std.fmt.allocPrint(
            arena,
            "Error: huge file: {s} ({s}); this read needs all of its text\n" ++
                "Next step: read{{path=\"{s}\", lines={{1, 200}}}} or tail=200 for a part, " ++
                "grep{{path=\"{s}\", pattern=\"...\"}} to find lines.",
            .{
                target,
                last_error_detail.take(error.FileTooLarge, target) orelse "over 8 MiB",
                target,
                target,
            },
        ),
        error.InvalidJson => std.fmt.allocPrint(
            arena,
            "Error: invalid JSON in {s}\n" ++
                "Next step: read{{path=\"{s}\", limit=50}} to inspect raw lines.",
            .{ target, target },
        ),
        error.SymbolNotFound => std.fmt.allocPrint(
            arena,
            "Error: symbol not found in {s}\n" ++
                "Next step: run read{{path=\"{s}\", outline=true}} to list defined symbols.",
            .{ target, target },
        ),
        error.InvalidRegex => std.fmt.allocPrint(
            arena,
            "Error: invalid regex pattern for tail match.\n" ++
                "Next step: fix the pattern or set match_regex=false for literal matching.",
            .{},
        ),
        error.IoError => std.fmt.allocPrint(
            arena,
            "Error: I/O error reading {s}\n" ++
                "Next step: verify the path is a readable regular file.",
            .{target},
        ),
        error.OutOfMemory => error.OutOfMemory,
    };
}

const LastErrorDetail = struct {
    valid: bool = false,
    err: ReadError = error.MissingFile,
    target_len: usize = 0,
    target_buf: [256]u8 = undefined,
    detail_len: usize = 0,
    detail_buf: [4096]u8 = undefined,

    fn clear(self: *LastErrorDetail) void {
        self.valid = false;
        self.target_len = 0;
        self.detail_len = 0;
    }

    fn set(self: *LastErrorDetail, err: ReadError, target: []const u8, detail: []const u8) void {
        if (detail.len == 0) {
            self.clear();
            return;
        }
        self.valid = true;
        self.err = err;
        const tlen = @min(target.len, self.target_buf.len);
        @memcpy(self.target_buf[0..tlen], target[0..tlen]);
        self.target_len = tlen;
        const dlen = @min(detail.len, self.detail_buf.len);
        @memcpy(self.detail_buf[0..dlen], detail[0..dlen]);
        self.detail_len = dlen;
    }

    fn take(self: *LastErrorDetail, err: ReadError, target: []const u8) ?[]const u8 {
        if (!self.valid or self.err != err) return null;
        const tlen = @min(target.len, self.target_buf.len);
        if (self.target_len != tlen) return null;
        if (!std.mem.eql(u8, self.target_buf[0..tlen], target[0..tlen])) return null;
        self.valid = false;
        return self.detail_buf[0..self.detail_len];
    }
};

threadlocal var last_error_detail: LastErrorDetail = .{};
fn strip_root_prefix(
    arena: Allocator,
    text: []const u8,
    root_path: []const u8,
) Allocator.Error![]const u8 {
    if (text.len == 0 or root_path.len == 0) return text;
    const root_prefix = try std.mem.concat(arena, u8, &.{ root_path, "/" });
    return std.mem.replaceOwned(u8, arena, text, root_prefix, "");
}

fn compute_missing_hint(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    raw_path: []const u8,
) Allocator.Error![]const u8 {
    if (root_path.len == 0 or raw_path.len == 0) return "";
    const files_ctx: files.Context = .{
        .io = io,
        .root = root_path,
    };
    const full = try files.resolve(arena, &files_ctx, raw_path);
    const raw_hint = try missing_path.hint(arena, &files_ctx, full);
    if (raw_hint.len == 0) return "";
    return strip_root_prefix(arena, raw_hint, root_path);
}
fn detect_image_subtype(path: []const u8, bytes: []const u8, has_nul: bool) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return "png";
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF)
        return "jpeg";
    if (bytes.len >= 6 and
        (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a")))
        return "gif";
    if (bytes.len >= 12 and
        std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP"))
        return "webp";
    if (!has_nul) return null;
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg"))
        return "jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "webp";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "gif";
    return null;
}

fn try_recover_symbol(
    arena: Allocator,
    ctx: *const ReadContext,
    req: ReadRequest,
    raw_path: []const u8,
) Allocator.Error!?ReadResult {
    if (ctx.root_path.len == 0 or raw_path.len == 0) return null;
    confine.check_text(raw_path) catch return null;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "path", .{ .string = raw_path });
    if (req.symbol) |sym| {
        if (sym.len > 0) try obj.put(arena, "symbol", .{ .string = sym });
    } else if (req.symbols.len > 0) {
        var arr: std.json.Array = .empty;
        for (req.symbols) |sym| {
            if (sym.len > 0) try arr.append(arena, .{ .string = sym });
        }
        if (arr.items.len == 0) return null;
        try obj.put(arena, "symbols", .{ .array = arr });
    } else {
        return null;
    }
    const files_ctx: files.Context = .{
        .io = ctx.io,
        .root = ctx.root_path,
        .finder = ctx.finder,
    };
    const res = try read_defs.read(arena, &files_ctx, .{ .object = obj }, false);
    if (res.failed or res.text.len == 0) return null;
    const text = try strip_root_prefix(arena, res.text, ctx.root_path);
    const display_path = clean_display_path(raw_path);
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = display_path,
        .first = 0,
        .last = 0,
        .total = 0,
        .truncated = false,
        .payload = .{ .text = text },
    };
    return .{
        .mode = .symbol,
        .entries = entries,
        .truncated = false,
        .text = text,
    };
}

/// Formats an actionable error message with workspace-aware `missing.zig` hints when available.
pub fn format_error_with_context(
    arena: Allocator,
    ctx: *const ReadContext,
    err: ReadError,
    target: []const u8,
) Allocator.Error![]const u8 {
    if (err == error.MissingFile and !last_error_detail.valid) {
        const hint = try compute_missing_hint(arena, ctx.io, ctx.root_path, target);
        last_error_detail.set(error.MissingFile, target, hint);
    }
    return format_error(arena, err, target);
}

/// Executes a unified or batch `read{}` request under strict workspace confinement.
pub fn execute(
    arena: Allocator,
    ctx: *const ReadContext,
    req: ReadRequest,
) ReadError!ReadResult {
    assert(ctx.root_path.len > 0);
    last_error_detail.clear();
    const mode = try req.resolve_mode();
    const budget = resolve_output_budget(ctx, req.max_bytes);
    const data_budget = resolve_data_budget(ctx, req.max_bytes);

    var root_dir = Io.Dir.openDirAbsolute(ctx.io, ctx.root_path, .{}) catch {
        return error.IoError;
    };
    defer root_dir.close(ctx.io);

    if (mode == .batch) {
        const batch_budget = resolve_batch_budget(ctx, req.max_bytes);
        return run_batch(arena, ctx, root_dir, req, batch_budget, .parallel);
    }

    const raw_path = req.path.?;
    const want = line_want(mode, req);
    const loaded = load_file(arena, ctx, root_dir, raw_path, want, req.ranges) catch |err| {
        if (err == error.MissingFile and mode == .symbol) {
            if (try try_recover_symbol(arena, ctx, req, raw_path)) |recovered| {
                last_error_detail.clear();
                return recovered;
            }
        }
        return err;
    };
    var result = try run_mode(arena, ctx, loaded, mode, req, budget, data_budget);
    if (loaded.huge) |bytes| result.text = try arena.print("{s}huge file: {s}\n", .{
        result.text,
        try huge_file.size_text(arena, bytes),
    });
    return result;
}

fn run_mode(
    arena: Allocator,
    ctx: *const ReadContext,
    loaded: LoadedFile,
    mode: ReadMode,
    req: ReadRequest,
    budget: usize,
    data_budget: usize,
) ReadError!ReadResult {
    return switch (mode) {
        .slice => run_slice(arena, loaded, req, budget, data_budget),
        .whole => run_whole(arena, loaded, budget, data_budget),
        .lines => run_lines(arena, loaded, req, budget, data_budget),
        .ranges => run_ranges(arena, loaded, req.ranges, budget, data_budget),
        .json => run_json(arena, loaded, budget),
        .jsonl => run_jsonl(arena, loaded, req, budget),
        .outline => run_outline(arena, ctx, loaded, req.ranges, budget),
        .symbol => run_symbol(arena, ctx, loaded, req, budget),
        .region => run_region(arena, ctx, loaded, req.region.?, budget),
        .tail => run_tail(arena, loaded, req, budget),
        .match => run_match(arena, loaded, req, budget),
        .batch => unreachable,
    };
}

const LoadedFile = struct {
    display_path: []const u8,
    bytes: []const u8,
    /// Lines in the whole file, counted as `line_finder.split_lines` counts them.
    total: u32,
    /// `lines[0]` is line `base + 1`. A whole split has `base == 0` and `total` lines.
    base: u32,
    lines: []const []const u8,
    /// The size of a file over FILE_BYTES_MAX. `bytes` is then empty, and `lines` can end before
    /// the wanted window does: after the line that passes the budget of the call.
    huge: ?u64 = null,
    /// The lines of each range of a huge file; one window from the first range to the last does
    /// not fit in memory.
    parts: []const LoadedFile = &.{},

    fn line(loaded: LoadedFile, line_1: u32) []const u8 {
        assert(line_1 > loaded.base);
        return loaded.lines[line_1 - 1 - loaded.base];
    }

    fn is_whole(loaded: LoadedFile) bool {
        return loaded.base == 0 and loaded.lines.len == loaded.total;
    }

    /// Every line. A load that kept only a window splits the bytes here.
    fn whole_lines(loaded: LoadedFile, arena: Allocator) Allocator.Error![]const []const u8 {
        if (loaded.is_whole()) return loaded.lines;
        return line_finder.split_lines(arena, loaded.bytes);
    }
};

/// The lines a mode reads. The line count always covers the whole file.
const LineWant = union(enum) {
    /// Every line: the mode may reach any of them.
    all,
    /// No line text: the mode uses only the count.
    count,
    /// Lines `first..first + count - 1`, clamped to the file; a `first` past the end gives none.
    span: Span,
    /// The last `count` lines.
    tail: u32,

    const Span = struct { first: u32, count: u32 };
};

fn line_want(mode: ReadMode, req: ReadRequest) LineWant {
    const offset = req.offset orelse 1;
    return switch (mode) {
        .slice => .{ .span = .{ .first = offset, .count = req.limit orelse DEFAULT_SLICE_LINES } },
        .lines => .{ .span = .{ .first = offset, .count = req.limit orelse std.math.maxInt(u32) } },
        .ranges => ranges_want(req.ranges),
        .whole, .json, .outline => .count,
        .tail => if (req.match != null) .all else .{ .tail = req.tail.? },
        .jsonl, .symbol, .region, .match => .all,
        .batch => unreachable,
    };
}

/// One span from the lowest first line to the highest last line of `ranges`.
fn ranges_want(ranges: []const LineRange) LineWant {
    if (ranges.len == 0) return .count;
    var first: u32 = std.math.maxInt(u32);
    var last: u32 = 0;
    for (ranges) |range| {
        if (range.first == 0 or range.last < range.first) return .all;
        first = @min(first, range.first);
        last = @max(last, range.last);
    }
    return .{ .span = .{ .first = first, .count = last - first + 1 } };
}

/// The count of `line_finder.split_lines`: an empty file and a last line end count as
/// one line and no line.
fn count_file_lines(bytes: []const u8) u32 {
    assert(bytes.len <= FILE_BYTES_MAX);
    const newlines: u32 = @intCast(std.mem.countScalar(u8, bytes, '\n'));
    const last_ends = bytes.len > 0 and bytes[bytes.len - 1] == '\n';
    return newlines + 1 - @intFromBool(last_ends);
}

/// The inclusive window that `want` selects in a file of `total` lines; `first == 0` or
/// `last < first` selects none.
fn want_window(want: LineWant, total: u32) LineRange {
    return switch (want) {
        .all => .{ .first = 1, .last = total },
        .count => .{ .first = 0, .last = 0 },
        .span => |span| span: {
            const first: u32 = if (total == 0 or span.first > total) 0 else span.first;
            const last: u32 = if (first == 0) 0 else @min(total, first +| span.count -| 1);
            break :span .{ .first = first, .last = last };
        },
        .tail => |count| if (count == 0 or total == 0)
            .{ .first = 0, .last = 0 }
        else
            .{ .first = if (count >= total) 1 else total - count + 1, .last = total },
    };
}

/// The byte where line `line_1` starts. It scans from the nearer end of the file.
fn line_start(bytes: []const u8, total: u32, line_1: u32) usize {
    assert(line_1 >= 1 and line_1 <= total);
    const skip = line_1 - 1;
    if (skip == 0) return 0;
    const last_ends = bytes.len > 0 and bytes[bytes.len - 1] == '\n';
    const newlines = total - 1 + @intFromBool(last_ends);
    assert(skip <= newlines);
    // `newlines` came from these bytes, so each search below finds its line end.
    if (skip <= newlines / 2) {
        var pos: usize = 0;
        for (0..skip) |_| pos = std.mem.findScalarPos(u8, bytes, pos, '\n').? + 1;
        return pos;
    }
    var end: usize = bytes.len;
    for (0..newlines - skip + 1) |_| end = std.mem.findScalarLast(u8, bytes[0..end], '\n').?;
    return end + 1;
}

/// Lines `window.first..window.last` of `bytes`, cut as `line_finder.split_lines` cuts them.
fn slice_window(
    arena: Allocator,
    bytes: []const u8,
    total: u32,
    window: LineRange,
) Allocator.Error![]const []const u8 {
    if (window.first == 0 or window.last < window.first) return &.{};
    assert(window.last <= total);
    const lines = try arena.alloc([]const u8, window.last - window.first + 1);
    var start = line_start(bytes, total, window.first);
    for (lines) |*line| {
        const end = std.mem.findScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        line.* = std.mem.trimEnd(u8, bytes[start..end], "\r");
        start = end + 1;
    }
    return lines;
}

/// Cuts only the lines that `want` names.
fn split_loaded(
    arena: Allocator,
    raw_path: []const u8,
    bytes: []const u8,
    want: LineWant,
) Allocator.Error!LoadedFile {
    const display_path = clean_display_path(raw_path);
    if (want == .all) {
        const lines = try line_finder.split_lines(arena, bytes);
        return .{
            .display_path = display_path,
            .bytes = bytes,
            .total = @intCast(lines.len),
            .base = 0,
            .lines = lines,
        };
    }
    const total = count_file_lines(bytes);
    const window = want_window(want, total);
    const lines = try slice_window(arena, bytes, total, window);
    return .{
        .display_path = display_path,
        .bytes = bytes,
        .total = total,
        .base = if (lines.len == 0) 0 else window.first - 1,
        .lines = lines,
    };
}

fn resolve_output_budget(ctx: *const ReadContext, req_cap: ?usize) usize {
    const base = if (ctx.max_output_bytes) |b|
        b
    else if (context_budget.active()) |cb|
        cb.inline_code_bytes
    else
        DEFAULT_OUTPUT_BYTES;
    const chosen = if (req_cap) |r| @min(base, r) else base;
    return @max(chosen, 128);
}
/// The active bytes and lines of one batch read, always under the limit of the result.
fn batch_read_max() output_cap.Limits {
    const active = context_budget.active() orelse return context_budget.BATCH_READ_STANDARD;
    return active.batch_read_max;
}

fn resolve_batch_budget(ctx: *const ReadContext, req_cap: ?usize) usize {
    const ceiling: usize = batch_read_max().bytes;
    const base = if (ctx.max_output_bytes) |b| @min(b, ceiling) else ceiling;
    const chosen = if (req_cap) |r| @min(base, r) else base;
    return @max(chosen, 128);
}

fn resolve_data_budget(ctx: *const ReadContext, req_cap: ?usize) usize {
    const base = if (ctx.max_output_bytes) |b|
        b
    else if (context_budget.active()) |cb|
        cb.read_data_bytes
    else
        DEFAULT_OUTPUT_BYTES;
    const chosen = if (req_cap) |r| @min(base, r) else base;
    return @max(chosen, 128);
}

fn decimal_digits(n: u32) usize {
    if (n < 10) return 1;
    if (n < 100) return 2;
    if (n < 1_000) return 3;
    if (n < 10_000) return 4;
    if (n < 100_000) return 5;
    if (n < 1_000_000) return 6;
    return 10;
}

fn slice_lines_for_data_budget(
    loaded: LoadedFile,
    first: u32,
    target_last: u32,
    used: *usize,
    data_budget: usize,
) LuaData {
    if (first == 0 or first > target_last) {
        return .{ .lines = &.{}, .first = 0, .last = 0, .truncated = false };
    }
    var actual_last: u32 = 0;
    var count: usize = 0;
    var trunc = false;
    var ln = first;
    while (ln <= target_last) : (ln += 1) {
        const raw_bytes = loaded.line(ln).len + 1;
        if ((used.* > 0 or count > 0) and used.* + raw_bytes > data_budget) {
            trunc = true;
            break;
        }
        used.* += raw_bytes;
        actual_last = ln;
        count += 1;
    }
    const slice: []const []const u8 = if (count == 0)
        &.{}
    else
        loaded.lines[first - 1 - loaded.base ..][0..count];
    const data_first: u32 = if (count == 0) 0 else first;
    return .{ .lines = slice, .first = data_first, .last = actual_last, .truncated = trunc };
}

fn load_file(
    arena: Allocator,
    ctx: *const ReadContext,
    root_dir: Io.Dir,
    raw_path: []const u8,
    want: LineWant,
    ranges: []const LineRange,
) ReadError!LoadedFile {
    return load_slot_file(arena, ctx, root_dir, raw_path, want, ranges) catch |err| {
        if (err == error.MissingFile) {
            const hint = try compute_missing_hint(arena, ctx.io, ctx.root_path, raw_path);
            last_error_detail.set(error.MissingFile, raw_path, hint);
        }
        return err;
    };
}

fn clean_display_path(raw_path: []const u8) []const u8 {
    var out = raw_path;
    while (std.mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

/// The lines that `want` names of an open file over FILE_BYTES_MAX.
fn load_huge(
    arena: Allocator,
    ctx: *const ReadContext,
    file: Io.File,
    size: u64,
    raw_path: []const u8,
    want: LineWant,
    ranges: []const LineRange,
) ReadError!LoadedFile {
    var probe: [BINARY_PROBE_BYTES]u8 = undefined;
    const got = file.readPositionalAll(ctx.io, &probe, 0) catch return error.IoError;
    if (std.mem.findScalar(u8, probe[0..got], 0) != null) return error.BinaryFile;
    switch (want) {
        .all, .count => {
            const detail = try huge_file.size_text(arena, size);
            last_error_detail.set(error.FileTooLarge, raw_path, detail);
            return error.FileTooLarge;
        },
        .span, .tail => {},
    }
    const budget = @max(resolve_output_budget(ctx, null), resolve_data_budget(ctx, null));
    const lines = huge_file.Lines.init(arena, ctx.io, file, size) catch |err|
        return huge_error(err);
    var loaded: LoadedFile = .{
        .display_path = clean_display_path(raw_path),
        .bytes = "",
        .total = lines.total,
        .base = 0,
        .lines = &.{},
        .huge = size,
    };
    if (ranges.len > 1) {
        const parts = try arena.alloc(LoadedFile, ranges.len);
        for (ranges, parts) |range, *part| {
            const span: LineWant.Span = .{
                .first = range.first,
                .count = range.last - range.first +| 1,
            };
            part.* = loaded;
            try load_window(arena, &lines, .{ .span = span }, budget, part);
        }
        loaded.parts = parts;
        return loaded;
    }
    try load_window(arena, &lines, want, budget, &loaded);
    return loaded;
}

fn load_window(
    arena: Allocator,
    lines: *const huge_file.Lines,
    want: LineWant,
    budget: usize,
    loaded: *LoadedFile,
) ReadError!void {
    const window = want_window(want, lines.total);
    if (window.first == 0 or window.last < window.first) return;
    loaded.base = window.first - 1;
    loaded.lines = lines.read(arena, window.first, window.last, budget) catch |err|
        return huge_error(err);
}

fn huge_error(err: huge_file.Lines.Error) ReadError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled, error.ReadFailed, error.TooManyLines => error.IoError,
    };
}

/// Opens the regular file at `path`.
pub fn open_file(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    base_dir: Io.Dir,
    path: []const u8,
) ReadError!Io.File {
    // The policy and the sandbox checked the path with each `..` removed by name: open that one.
    const checked = if (root_path.len > 0 and platform_paths.has_parent_step(path))
        try platform_paths.tool_path(arena, root_path, "", path)
    else
        path;
    const opened = confine.open_entry_path(io, base_dir, checked) catch |err| switch (err) {
        error.Missing, error.NulByte => return error.MissingFile,
        else => return error.IoError,
    };
    switch (opened) {
        .file => |file| return file,
        .folder => |d| {
            var dir = d;
            dir.close(io);
            return error.IsDir;
        },
    }
}

fn read_file_at(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    file: Io.File,
    st: Io.File.Stat,
    path: []const u8,
    lease: file_cache.Lease,
) ReadError![]const u8 {
    assert(st.size <= FILE_BYTES_MAX);

    const cache_key: []const u8 = if (lease != .none) blk: {
        if (root_path.len > 0 and !std.fs.path.isAbsolute(path)) {
            break :blk try std.fs.path.join(arena, &.{ root_path, path });
        }
        break :blk path;
    } else "";
    if (lease != .none) {
        if (try lease.bytes(io, arena, cache_key, st, FILE_BYTES_MAX)) |cached| {
            return cached;
        }
    }

    var reader_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.FileTooLarge,
            else => return error.IoError,
        };

    const probe = bytes[0..@min(bytes.len, BINARY_PROBE_BYTES)];
    const has_nul = std.mem.findScalar(u8, probe, 0) != null;
    if (detect_image_subtype(path, bytes, has_nul)) |subtype| {
        const display_path = clean_display_path(path);
        const detail = try std.fmt.allocPrint(
            arena,
            "{s} is an image (image/{s}, {d} bytes)",
            .{ display_path, subtype, st.size },
        );
        last_error_detail.set(error.BinaryFile, path, detail);
        return error.BinaryFile;
    }
    if (has_nul) return error.BinaryFile;
    if (lease != .none) {
        if (file.stat(io)) |after| {
            lease.remember(io, cache_key, st, after, bytes);
        } else |_| {}
    }
    return bytes;
}

fn format_numbered_range(
    arena: Allocator,
    loaded: LoadedFile,
    first_1: u32,
    last_1: u32,
    budget: usize,
    actual_last: *u32,
    truncated: *bool,
) Allocator.Error![]const u8 {
    if (loaded.lines.len == 0 or first_1 == 0 or first_1 > last_1) {
        actual_last.* = 0;
        return "";
    }
    const end_1 = loaded.base + loaded.lines.len;
    assert(first_1 > loaded.base);
    if (loaded.huge == null) assert(@min(last_1, loaded.total) <= end_1);
    var out: std.ArrayList(u8) = .empty;
    var line_num = first_1;
    var shown: u32 = 0;
    while (line_num <= last_1 and line_num <= end_1) : (line_num += 1) {
        const line_text = loaded.line(line_num);
        const tag = model_text.line_tag(line_text);
        const formatted = try std.fmt.allocPrint(
            arena,
            "{d}#{s}\t{s}\n",
            .{ line_num, &tag, line_text },
        );
        if (shown > 0 and out.items.len + formatted.len > budget) {
            truncated.* = true;
            break;
        }
        try out.appendSlice(arena, formatted);
        actual_last.* = line_num;
        shown += 1;
    }
    return out.items;
}

fn run_slice(
    arena: Allocator,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
    data_budget: usize,
) Allocator.Error!ReadResult {
    const total = loaded.total;
    const offset = req.offset orelse 1;
    const limit = req.limit orelse DEFAULT_SLICE_LINES;
    const first: u32 = if (total == 0 or offset > total) 0 else offset;
    const target_last: u32 = if (first == 0)
        0
    else
        @min(total, first +| limit -| 1);

    var actual_last: u32 = 0;
    var truncated = target_last < total and first > 0;
    const reserve: usize = 160;
    const body = try format_numbered_range(
        arena,
        loaded,
        first,
        target_last,
        budget -| reserve,
        &actual_last,
        &truncated,
    );

    const text = try render_single_header(
        arena,
        loaded.display_path,
        first,
        actual_last,
        total,
        body,
        truncated,
    );
    const lua_data: ?LuaData = if (data_budget > budget and truncated and first > 0) blk: {
        var used: usize = 0;
        var ld = slice_lines_for_data_budget(loaded, first, target_last, &used, data_budget);
        if (target_last < total) ld.truncated = true;
        break :blk ld;
    } else null;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = actual_last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = body },
        .lua_data = lua_data,
    };
    return .{ .mode = .slice, .entries = entries, .truncated = truncated, .text = text };
}

fn run_whole(
    arena: Allocator,
    loaded: LoadedFile,
    budget: usize,
    data_budget: usize,
) Allocator.Error!ReadResult {
    const total = loaded.total;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var truncated = false;
    const content = if (loaded.bytes.len > cap) blk: {
        truncated = true;
        break :blk utf8_prefix(loaded.bytes, cap);
    } else loaded.bytes;

    const first: u32 = if (total > 0) 1 else 0;
    const last: u32 = if (truncated) count_lines_in(content) else total;
    const text = if (truncated)
        try std.fmt.allocPrint(
            arena,
            "{s}\n[truncated whole read at {d} of {d} bytes]\n" ++
                "Next step: read{{path=\"{s}\", lines={{{d}, {d}}}}} to read the rest.\n",
            .{ content, content.len, loaded.bytes.len, loaded.display_path, last + 1, total },
        )
    else
        content;

    const lua_data: ?LuaData = if (data_budget > budget and truncated) blk: {
        const data_trunc = loaded.bytes.len > data_budget;
        const full_content = if (data_trunc)
            utf8_prefix(loaded.bytes, data_budget)
        else
            loaded.bytes;
        const full_last: u32 = if (data_trunc) count_lines_in(full_content) else total;
        break :blk .{
            .content = full_content,
            .first = first,
            .last = full_last,
            .truncated = data_trunc,
        };
    } else null;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = content },
        .lua_data = lua_data,
    };
    return .{ .mode = .whole, .entries = entries, .truncated = truncated, .text = text };
}

fn run_lines(
    arena: Allocator,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
    data_budget: usize,
) Allocator.Error!ReadResult {
    const total = loaded.total;
    const offset = req.offset orelse 1;
    const first: u32 = if (total == 0 or offset > total) 0 else offset;
    const target_last: u32 = if (first == 0)
        0
    else if (req.limit) |lim|
        @min(total, first +| lim -| 1)
    else
        total;

    var actual_last: u32 = 0;
    var truncated = target_last < total and first > 0;
    const reserve: usize = 160;
    const body = try format_numbered_range(
        arena,
        loaded,
        first,
        target_last,
        budget -| reserve,
        &actual_last,
        &truncated,
    );
    const slice = if (first == 0 or actual_last < first)
        &[_][]const u8{}
    else
        loaded.lines[first - 1 - loaded.base .. actual_last - loaded.base];
    const text = try render_single_header(
        arena,
        loaded.display_path,
        first,
        actual_last,
        total,
        body,
        truncated,
    );
    const lua_data: ?LuaData = if (data_budget > budget and truncated and first > 0) blk: {
        var used: usize = 0;
        var ld = slice_lines_for_data_budget(loaded, first, target_last, &used, data_budget);
        if (target_last < total) ld.truncated = true;
        break :blk ld;
    } else null;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = actual_last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .lines = slice },
        .lua_data = lua_data,
    };
    return .{ .mode = .lines, .entries = entries, .truncated = truncated, .text = text };
}

fn run_ranges(
    arena: Allocator,
    loaded: LoadedFile,
    ranges: []const LineRange,
    budget: usize,
    data_budget: usize,
) Allocator.Error!ReadResult {
    const total = loaded.total;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var used: usize = 0;
    var truncated = false;
    var next_line: u32 = 0;
    var next_end: u32 = 0;

    const entries = try arena.alloc(ReadEntry, ranges.len);
    const rendered = try arena.alloc(model_text.ReadRange, ranges.len);
    for (ranges, 0..) |r, idx| {
        const part = if (loaded.parts.len > 0) loaded.parts[idx] else loaded;
        const first: u32 = if (total == 0 or r.first > total) 0 else r.first;
        const target_last: u32 = if (first == 0) 0 else @min(total, r.last);
        var actual_last: u32 = 0;
        var range_trunc = false;
        var count: usize = 0;
        if (first > 0 and !truncated) {
            var ln = first;
            while (ln <= target_last) : (ln += 1) {
                // Exact `model_text.read_ranges` line cost: "  <ln>#<2B tag>\t<line>\n".
                const row_bytes = 7 + decimal_digits(ln) + part.line(ln).len;
                if ((used > 0 or count > 0) and used + row_bytes > cap) {
                    truncated = true;
                    range_trunc = true;
                    next_line = ln;
                    next_end = target_last;
                    break;
                }
                used += row_bytes;
                actual_last = ln;
                count += 1;
            }
        } else if (first > 0 and truncated) {
            range_trunc = true;
        }
        const slice: []const []const u8 = if (count == 0)
            &.{}
        else
            part.lines[first - 1 - part.base ..][0..count];
        const entry_first: u32 = if (count == 0) 0 else first;
        entries[idx] = .{
            .path = loaded.display_path,
            .first = entry_first,
            .last = actual_last,
            .total = total,
            .truncated = range_trunc,
            .payload = .{ .lines = slice },
        };
        rendered[idx] = .{ .first = entry_first, .lines = slice };
    }

    if (data_budget > budget and truncated) {
        var data_used: usize = 0;
        var data_truncated = false;
        for (ranges, 0..) |r, idx| {
            const first: u32 = if (total == 0 or r.first > total) 0 else r.first;
            const target_last: u32 = if (first == 0) 0 else @min(total, r.last);
            if (first == 0) continue;
            if (data_truncated) {
                entries[idx].lua_data = .{ .lines = &.{}, .last = 0, .truncated = true };
                continue;
            }
            const ld = slice_lines_for_data_budget(
                if (loaded.parts.len > 0) loaded.parts[idx] else loaded,
                first,
                target_last,
                &data_used,
                data_budget,
            );
            if (ld.truncated) data_truncated = true;
            entries[idx].lua_data = ld;
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    model_text.read_ranges(&out.writer, loaded.display_path, total, rendered) catch {
        return error.OutOfMemory;
    };
    if (truncated and next_line > 0) {
        out.writer.print(
            "[truncated]\nNext step: read{{path=\"{s}\", lines={{{d}, {d}}}}} to continue.\n",
            .{ loaded.display_path, next_line, next_end },
        ) catch return error.OutOfMemory;
    }
    return .{
        .mode = .ranges,
        .entries = entries,
        .truncated = truncated,
        .text = out.written(),
    };
}

/// The lines of a definition that a shown window shows whole when the window cuts it.
const DEFINITION_LINES_SMALL: u32 = 80;

/// The text of windows that go to the end of the definitions they cut.
pub const GrownWindows = struct {
    text: []const u8,
    ranges: []const LineRange,
};

/// The text that takes the place of `plain`, the text of a read of the windows `asked`: a window
/// that cuts a small definition shows all of it, and a note names a large one with the call for
/// the other lines. Null when `plain` stays: no definition is cut, the file has no grammar, the
/// file changed after the read, or `plain` does not hold each line asked for.
pub fn grow_windows(
    arena: Allocator,
    finder: Finder,
    file: FileIdentity,
    asked: []const LineRange,
    plain: []const u8,
    budget: usize,
) Allocator.Error!?GrownWindows {
    if (finder.language(file.display_path) == null) return null;
    const total: u32 = @intCast(file.lines.len);
    const windows = try arena.dupe(LineRange, asked);
    for (windows) |*window| {
        if (window.first == 0 or window.first > total) return null;
        window.last = @min(window.last, total);
    }
    if (!std.mem.eql(u8, plain, try windows_text(arena, file, windows))) return null;
    const defs = try TreeFinder.cached_defs(
        finder,
        arena,
        file.display_path,
        file.bytes,
        null,
    ) orelse return null;
    // Without room for the definitions, the notes alone can fit.
    for ([_]u32{ DEFINITION_LINES_SMALL, 0 }) |lines_small| {
        const grown = try arena.dupe(LineRange, windows);
        for (grown, windows) |*wide, window| for (defs) |def| {
            const first = def_first(def);
            if (!cuts(def, window) or def.last - first + 1 > lines_small) continue;
            if (is_container(defs, def)) continue;
            wide.first = @min(wide.first, first);
            wide.last = @max(wide.last, def.last);
        };
        const notes = try cut_notes(arena, file.display_path, defs, grown);
        const changed = for (grown, windows) |wide, window| {
            if (wide.first != window.first or wide.last != window.last) break true;
        } else false;
        if (!changed and notes.len == 0) return null;
        const ranges = if (changed) try merged_ranges(arena, grown) else grown;
        const text = try std.mem.concat(
            arena,
            u8,
            &.{ try windows_text(arena, file, ranges), notes },
        );
        if (text.len <= budget) return .{ .text = text, .ranges = ranges };
    }
    return null;
}

fn windows_text(
    arena: Allocator,
    file: FileIdentity,
    windows: []const LineRange,
) Allocator.Error![]const u8 {
    const rendered = try arena.alloc(model_text.ReadRange, windows.len);
    for (rendered, windows) |*range, window| range.* = .{
        .first = window.first,
        .lines = file.lines[window.first - 1 .. window.last],
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    model_text.read_ranges(
        &out.writer,
        file.display_path,
        @intCast(file.lines.len),
        rendered,
    ) catch return error.OutOfMemory;
    return out.written();
}

/// The first line of the comment of a definition, or of the definition.
fn def_first(def: Finder.Def) u32 {
    return @max(def.first -| def.doc, 1);
}

fn cuts_start(def: Finder.Def, window: LineRange) bool {
    return def.first < window.first and window.first <= def.last;
}

fn cuts_end(def: Finder.Def, window: LineRange) bool {
    return def.first <= window.last and window.last < def.last;
}

/// True when the window has a part of the definition. A window of one line asks for that line.
fn cuts(def: Finder.Def, window: LineRange) bool {
    return window.first < window.last and (cuts_start(def, window) or cuts_end(def, window));
}

/// True for a type, a module or a section that holds other definitions: a window between two of
/// them cuts none.
fn is_container(defs: []const Finder.Def, def: Finder.Def) bool {
    switch (def.kind) {
        .function, .method, .procedure, .macro, .@"test" => return false,
        else => {},
    }
    for (defs) |inner| {
        if (inner.first > def.first and inner.last <= def.last) return true;
    }
    return false;
}

/// One line for the smallest definition that each window still cuts.
fn cut_notes(
    arena: Allocator,
    path: []const u8,
    defs: []const Finder.Def,
    windows: []const LineRange,
) Allocator.Error![]const u8 {
    var notes: std.ArrayList(u8) = .empty;
    for (windows) |window| {
        var smallest: ?Finder.Def = null;
        for (defs) |def| {
            if (!cuts(def, window)) continue;
            if (smallest) |found| if (def.last - def.first >= found.last - found.first) continue;
            if (!is_container(defs, def)) smallest = def;
        }
        const def = smallest orelse continue;
        const first = def_first(def);
        const rest: LineRange = if (!cuts_start(def, window))
            .{ .first = window.last + 1, .last = def.last }
        else if (!cuts_end(def, window))
            .{ .first = first, .last = window.first - 1 }
        else
            .{ .first = first, .last = def.last };
        const what = if (cuts_start(def, window) and cuts_end(def, window)) "all" else "the rest";
        try notes.print(
            arena,
            "[cut] {t} {s} is lines {d}-{d}; {s}: read{{path=\"{s}\", lines={{{d}, {d}}}}}\n",
            .{ def.kind, def.name, first, def.last, what, path, rest.first, rest.last },
        );
    }
    return notes.items;
}

/// The ranges, with each one that starts in the range before it joined to that range.
fn merged_ranges(arena: Allocator, ranges: []const LineRange) Allocator.Error![]const LineRange {
    var merged: std.ArrayList(LineRange) = try .initCapacity(arena, ranges.len);
    for (ranges) |range| {
        if (merged.items.len > 0) {
            const before = &merged.items[merged.items.len - 1];
            if (before.first <= range.first and range.first <= before.last) {
                before.last = @max(before.last, range.last);
                continue;
            }
        }
        merged.appendAssumeCapacity(range);
    }
    return merged.items;
}

fn run_json(
    arena: Allocator,
    loaded: LoadedFile,
    budget: usize,
) ReadError!ReadResult {
    const parsed = std.json.parseFromSliceLeaky(JsonValue, arena, loaded.bytes, .{
        .allocate = .alloc_if_needed,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };

    const compact = std.json.Stringify.valueAlloc(arena, parsed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    const reserve: usize = 128;
    const cap = budget -| reserve;
    var truncated = false;
    const text = if (compact.len > cap) blk: {
        truncated = true;
        const prefix = utf8_prefix(compact, cap);
        break :blk try std.fmt.allocPrint(
            arena,
            "{s}\n[truncated JSON at {d} of {d} bytes]\n" ++
                "Next step: db{{from=\"json\", path=\"{s}\"}} to filter keys.\n",
            .{ prefix, prefix.len, compact.len, loaded.display_path },
        );
    } else compact;

    const total = loaded.total;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = if (total > 0) 1 else 0,
        .last = total,
        .total = total,
        .truncated = truncated,
        .payload = .{ .json_value = parsed },
        .raw_content = loaded.bytes,
    };
    return .{ .mode = .json, .entries = entries, .truncated = truncated, .text = text };
}

fn run_jsonl(
    arena: Allocator,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
) ReadError!ReadResult {
    var records: std.ArrayList(JsonValue) = .empty;
    var record_lines: std.ArrayList(u32) = .empty;

    assert(loaded.is_whole());
    for (loaded.lines, 0..) |raw_line, idx| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed.len == 0) continue;
        const val = std.json.parseFromSliceLeaky(JsonValue, arena, trimmed, .{
            .allocate = .alloc_if_needed,
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        try records.append(arena, val);
        try record_lines.append(arena, @intCast(idx + 1));
    }

    const total_records = records.items.len;
    const start_idx: usize = if (req.offset) |off| @min(off - 1, total_records) else 0;
    const end_idx: usize = if (req.limit) |lim|
        @min(start_idx +| lim, total_records)
    else
        total_records;
    const selected = records.items[start_idx..end_idx];

    var truncated = end_idx < total_records;
    var out: std.ArrayList(u8) = .empty;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var shown: usize = 0;

    for (selected, 0..) |rec, idx| {
        const encoded = std.json.Stringify.valueAlloc(arena, rec, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        const row = try std.fmt.allocPrint(
            arena,
            "{d}\t{s}\n",
            .{ record_lines.items[start_idx + idx], encoded },
        );
        if (shown > 0 and out.items.len + row.len > cap) {
            truncated = true;
            break;
        }
        try out.appendSlice(arena, row);
        shown += 1;
    }

    if (truncated) {
        const note = try std.fmt.allocPrint(
            arena,
            "[truncated JSONL: showing {d} of {d} records]\n" ++
                "Next step: use read{{path=\"{s}\", jsonl=true, offset={d}, limit=50}}.\n",
            .{ shown, total_records, loaded.display_path, start_idx + shown + 1 },
        );
        try out.appendSlice(arena, note);
    }

    const first: u32 = if (selected.len > 0) record_lines.items[start_idx] else 0;
    const last: u32 = if (selected.len > 0) record_lines.items[end_idx - 1] else 0;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = last,
        .total = loaded.total,
        .truncated = truncated,
        .payload = .{ .jsonl_values = selected },
        .raw_content = loaded.bytes,
    };
    return .{ .mode = .jsonl, .entries = entries, .truncated = truncated, .text = out.items };
}

fn extract_defs(
    arena: Allocator,
    ctx: *const ReadContext,
    loaded: LoadedFile,
) Allocator.Error![]const read_defs.Entry {
    if (ctx.finder) |finder| {
        if (try TreeFinder.cached_defs(
            finder,
            arena,
            loaded.display_path,
            loaded.bytes,
            null,
        )) |defs| {
            return read_defs.entries_of(arena, loaded.display_path, defs, 0);
        }
    }
    const syntax = line_finder.syntax_of(loaded.display_path) orelse return &.{};
    const defs = try line_finder.defs(arena, syntax, loaded.bytes);
    if (defs.len == 0) return &.{};
    return read_defs.entries_of(arena, loaded.display_path, defs, 0);
}

/// True when no range is given, or a range holds a line of `first..last`.
fn ranges_overlap(ranges: []const LineRange, first: u32, last: u32) bool {
    if (ranges.len == 0) return true;
    for (ranges) |range| {
        if (range.first <= last and first <= range.last) return true;
    }
    return false;
}

/// The outline of the file; with `ranges`, only the definitions that hold one of their lines.
fn run_outline(
    arena: Allocator,
    ctx: *const ReadContext,
    loaded: LoadedFile,
    ranges: []const LineRange,
    budget: usize,
) Allocator.Error!ReadResult {
    const def_entries = try extract_defs(arena, ctx, loaded);
    var kept: std.ArrayList(OutlineItem) = try .initCapacity(arena, def_entries.len);
    // An outline load keeps no line text: split once, only when a signature is missing.
    var whole_lines: ?[]const []const u8 = null;
    for (def_entries) |entry| {
        if (!ranges_overlap(ranges, entry.first, entry.last)) continue;
        const sig = if (entry.signature.len > 0)
            entry.signature
        else sig: {
            if (whole_lines == null) whole_lines = try loaded.whole_lines(arena);
            break :sig read_defs.signature(whole_lines.?, entry.first);
        };
        kept.appendAssumeCapacity(.{
            .name = entry.name,
            .kind = @tagName(entry.kind),
            .first = entry.first,
            .last = entry.last,
            .depth = entry.depth,
            .parent = if (entry.parent.len > 0) entry.parent else null,
            .signature = sig,
        });
    }
    const items = kept.items;

    var out: std.ArrayList(u8) = .empty;
    const header = if (ranges.len == 0) try std.fmt.allocPrint(
        arena,
        "outline: {s} ({d} symbols, {d} lines)\n",
        .{ loaded.display_path, items.len, loaded.total },
    ) else try std.fmt.allocPrint(
        arena,
        "outline: {s} ({d} of {d} symbols in the lines asked, {d} lines)\n",
        .{ loaded.display_path, items.len, def_entries.len, loaded.total },
    );
    try out.appendSlice(arena, header);

    const reserve: usize = 160;
    const cap = budget -| reserve;
    var truncated = false;
    var shown: usize = 0;

    for (items) |item| {
        const row = try std.fmt.allocPrint(
            arena,
            "  {d}-{d}\t{s}\t{s}\n",
            .{ item.first, item.last, item.kind, item.name },
        );
        if (shown > 0 and out.items.len + row.len > cap) {
            truncated = true;
            break;
        }
        try out.appendSlice(arena, row);
        shown += 1;
    }

    if (truncated) {
        const note = try std.fmt.allocPrint(
            arena,
            "[truncated outline: showing {d} of {d} symbols]\n" ++
                "Next step: read{{path=\"{s}\", symbol=\"<name>\"}} for a specific definition.\n",
            .{ shown, items.len, loaded.display_path },
        );
        try out.appendSlice(arena, note);
    }

    const total = loaded.total;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = if (total > 0) 1 else 0,
        .last = total,
        .total = total,
        .truncated = truncated,
        .payload = .{ .outline = items },
    };
    return .{ .mode = .outline, .entries = entries, .truncated = truncated, .text = out.items };
}

fn run_symbol(
    arena: Allocator,
    ctx: *const ReadContext,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
) ReadError!ReadResult {
    assert(loaded.is_whole());
    const def_entries = try extract_defs(arena, ctx, loaded);
    var wanted: std.ArrayList([]const u8) = .empty;
    if (req.symbol) |sym| {
        if (sym.len > 0) try wanted.append(arena, sym);
    }
    for (req.symbols) |sym| {
        if (sym.len > 0) try wanted.append(arena, sym);
    }

    var matched: std.ArrayList(read_defs.Entry) = .empty;
    for (def_entries) |entry| {
        for (wanted.items) |name| {
            if (std.mem.eql(u8, entry.name, name)) {
                try matched.append(arena, entry);
                break;
            }
        }
    }
    if (matched.items.len == 0) return error.SymbolNotFound;

    var out: std.ArrayList(u8) = .empty;
    var shown: std.ArrayList(OutlineItem) = .empty;
    var truncated = false;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var first_line: u32 = std.math.maxInt(u32);
    var last_line: u32 = 0;

    for (matched.items, 0..) |entry, idx| {
        const start = doc_start_line(loaded.lines, entry);
        const end = @min(entry.last, loaded.total);
        if (start < first_line) first_line = start;
        if (end > last_line) last_line = end;

        const heading = try std.fmt.allocPrint(
            arena,
            "# {s}:{d}-{d} ({s} {s})\n",
            .{ loaded.display_path, start, end, @tagName(entry.kind), entry.name },
        );
        var actual_end: u32 = 0;
        const remaining = cap -| (out.items.len + heading.len);
        if (idx > 0 and remaining < 32) {
            truncated = true;
            break;
        }
        try out.appendSlice(arena, heading);
        try shown.append(arena, .{
            .name = entry.name,
            .kind = @tagName(entry.kind),
            .first = start,
            .last = end,
            .depth = 0,
        });
        const snippet = try format_numbered_range(
            arena,
            loaded,
            start,
            end,
            remaining,
            &actual_end,
            &truncated,
        );
        try out.appendSlice(arena, snippet);
        if (truncated) break;
    }

    if (truncated) {
        const note = try std.fmt.allocPrint(
            arena,
            "[truncated symbol output]\n" ++
                "Next step: " ++ surface.snippet("read{{path=\"{s}\", lines={{{d}, {d}}}}}") ++
                " for full lines.\n",
            .{ loaded.display_path, first_line, first_line + 199 },
        );
        try out.appendSlice(arena, note);
    }

    const total = loaded.total;
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first_line,
        .last = last_line,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = out.items },
        .definitions = shown.items,
    };
    return .{ .mode = .symbol, .entries = entries, .truncated = truncated, .text = out.items };
}

fn run_region(
    arena: Allocator,
    ctx: *const ReadContext,
    loaded: LoadedFile,
    spec: RegionSpec,
    budget: usize,
) Allocator.Error!ReadResult {
    const total = loaded.total;
    assert(loaded.is_whole());
    const def_entries = try extract_defs(arena, ctx, loaded);

    var first: u32 = 0;
    var target_last: u32 = 0;
    if (total > 0) {
        const clamped_line = @min(spec.line, total);
        if (read_defs.innermost(def_entries, clamped_line, true)) |enc| {
            const doc_start = doc_start_line(loaded.lines, enc);
            first = @max(@as(u32, 1), doc_start -| spec.context);
            target_last = @min(total, enc.last +| spec.context);
        } else {
            const radius = if (spec.context > 0) spec.context else DEFAULT_REGION_CONTEXT;
            first = @max(@as(u32, 1), clamped_line -| radius);
            target_last = @min(total, clamped_line +| radius);
        }
    }

    var actual_last: u32 = 0;
    var truncated = false;
    const reserve: usize = 160;
    const body = try format_numbered_range(
        arena,
        loaded,
        first,
        target_last,
        budget -| reserve,
        &actual_last,
        &truncated,
    );
    const text = try render_single_header(
        arena,
        loaded.display_path,
        first,
        actual_last,
        total,
        body,
        truncated,
    );
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = actual_last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = body },
    };
    return .{ .mode = .region, .entries = entries, .truncated = truncated, .text = text };
}

fn run_tail(
    arena: Allocator,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
) ReadError!ReadResult {
    const count = req.tail.?;
    const total = loaded.total;

    var regex_cache: regex.Cache = .init(arena);
    defer regex_cache.deinit();
    if (req.match) |pat| {
        if (req.match_regex) {
            var offsets: std.ArrayList(i64) = .empty;
            defer offsets.deinit(arena);
            _ = regex.exec_cached_options(
                arena,
                "",
                pat,
                "",
                0,
                1,
                &offsets,
                false,
                regex.INTS_MAX,
                -1,
                &regex_cache,
                .{ .hash_comments = false },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidRegex,
            };
        }
    }

    if (req.match != null) assert(loaded.is_whole());
    var matched_indices: std.ArrayList(u32) = .empty;
    for (loaded.lines, @as(usize, loaded.base) + 1..) |line_text, line_usize| {
        if (req.match) |pat| {
            const ok = try tail_line_matches(arena, line_text, pat, req.match_regex, &regex_cache);
            if (!ok) continue;
        }
        try matched_indices.append(arena, @intCast(line_usize));
    }

    const keep_start = matched_indices.items.len -| count;
    const kept = matched_indices.items[keep_start..];
    var truncated = false;
    var out: std.ArrayList(u8) = .empty;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var shown: usize = 0;

    for (kept) |line_num| {
        const line_text = loaded.line(line_num);
        const tag = model_text.line_tag(line_text);
        const formatted = try std.fmt.allocPrint(
            arena,
            "{d}#{s}\t{s}\n",
            .{ line_num, &tag, line_text },
        );
        if (shown > 0 and out.items.len + formatted.len > cap) {
            truncated = true;
            break;
        }
        try out.appendSlice(arena, formatted);
        shown += 1;
    }

    const first: u32 = if (kept.len > 0) kept[0] else 0;
    const last: u32 = if (shown > 0) kept[shown - 1] else 0;
    const text = try render_single_header(
        arena,
        loaded.display_path,
        first,
        last,
        total,
        out.items,
        truncated,
    );
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = out.items },
    };
    return .{ .mode = .tail, .entries = entries, .truncated = truncated, .text = text };
}

fn run_match(
    arena: Allocator,
    loaded: LoadedFile,
    req: ReadRequest,
    budget: usize,
) ReadError!ReadResult {
    assert(loaded.is_whole());
    const pat = req.match.?;
    const total = loaded.total;

    var regex_cache: regex.Cache = .init(arena);
    defer regex_cache.deinit();
    if (req.match_regex) {
        var offsets: std.ArrayList(i64) = .empty;
        defer offsets.deinit(arena);
        _ = regex.exec_cached_options(
            arena,
            "",
            pat,
            "",
            0,
            1,
            &offsets,
            false,
            regex.INTS_MAX,
            -1,
            &regex_cache,
            .{ .hash_comments = false },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRegex,
        };
    }

    const start_line: u32 = req.offset orelse 1;
    const max_matches: u32 = req.limit orelse DEFAULT_SLICE_LINES;
    var truncated = false;
    var out: std.ArrayList(u8) = .empty;
    const reserve: usize = 160;
    const cap = budget -| reserve;
    var first: u32 = 0;
    var last: u32 = 0;
    var shown: u32 = 0;

    if (start_line <= total) {
        for (loaded.lines[start_line - 1 ..], start_line..) |line_text, ln_usize| {
            const ok = try tail_line_matches(arena, line_text, pat, req.match_regex, &regex_cache);
            if (!ok) continue;
            if (shown >= max_matches) {
                truncated = true;
                break;
            }
            const line_num: u32 = @intCast(ln_usize);
            const tag = model_text.line_tag(line_text);
            const formatted = try std.fmt.allocPrint(
                arena,
                "{d}#{s}\t{s}\n",
                .{ line_num, &tag, line_text },
            );
            if (shown > 0 and out.items.len + formatted.len > cap) {
                truncated = true;
                break;
            }
            try out.appendSlice(arena, formatted);
            if (first == 0) first = line_num;
            last = line_num;
            shown += 1;
        }
    }

    const text = try render_single_header(
        arena,
        loaded.display_path,
        first,
        last,
        total,
        out.items,
        truncated,
    );
    const entries = try arena.alloc(ReadEntry, 1);
    entries[0] = .{
        .path = loaded.display_path,
        .first = first,
        .last = last,
        .total = total,
        .truncated = truncated,
        .payload = .{ .text = out.items },
    };
    return .{ .mode = .match, .entries = entries, .truncated = truncated, .text = text };
}
fn tail_line_matches(
    arena: Allocator,
    line_text: []const u8,
    pattern: []const u8,
    use_regex: bool,
    cache: *regex.Cache,
) ReadError!bool {
    if (!use_regex) return std.mem.find(u8, line_text, pattern) != null;
    var offsets: std.ArrayList(i64) = .empty;
    defer offsets.deinit(arena);
    _ = regex.exec_cached_options(
        arena,
        line_text,
        pattern,
        "",
        0,
        1,
        &offsets,
        false,
        regex.INTS_MAX,
        -1,
        cache,
        .{ .hash_comments = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong,
        error.UnknownFlag,
        error.Backreference,
        error.TooManyGroups,
        error.NestTooDeep,
        error.ProgramTooBig,
        error.BadRegex,
        => return error.InvalidRegex,
        else => return false,
    };
    return offsets.items.len > 0 and offsets.items[0] >= 0;
}

/// How `run_batch` loads files. `parallel` loads waves of files on `Io.Group` workers when
/// the batch has `BATCH_PARALLEL_MIN` files or more.
const BatchLoad = enum { serial, parallel };

/// One file of a wave. A `failed` load runs again on the caller's thread, in order.
const BatchSlot = union(enum) {
    loaded: LoadedFile,
    failed,
};

/// Serializes calls into an allocator that is not thread safe (the caller's arena), so
/// batch workers can allocate memory that lives as long as the read result. It lives on
/// the stack of one `load_wave` call.
const LockedAllocator = struct {
    child: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,

    fn allocator(locked: *LockedAllocator) Allocator {
        return .{ .ptr = locked, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const locked: *LockedAllocator = @ptrCast(@alignCast(context));
        locked.mutex.lockUncancelable(locked.io);
        defer locked.mutex.unlock(locked.io);
        return locked.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const locked: *LockedAllocator = @ptrCast(@alignCast(context));
        locked.mutex.lockUncancelable(locked.io);
        defer locked.mutex.unlock(locked.io);
        return locked.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const locked: *LockedAllocator = @ptrCast(@alignCast(context));
        locked.mutex.lockUncancelable(locked.io);
        defer locked.mutex.unlock(locked.io);
        return locked.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const locked: *LockedAllocator = @ptrCast(@alignCast(context));
        locked.mutex.lockUncancelable(locked.io);
        defer locked.mutex.unlock(locked.io);
        locked.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Loads `paths` at once, one task per file, into `slots` in the same order. Each load
/// opens through `confine` and stats the handle before it asks the file cache, as a
/// serial load does. The memory of every slot lives in `arena`.
fn load_wave(
    arena: Allocator,
    ctx: *const ReadContext,
    root_dir: Io.Dir,
    paths: []const []const u8,
    want: LineWant,
    slots: []BatchSlot,
) ReadError!void {
    assert(paths.len == slots.len);
    assert(paths.len > 0 and paths.len <= BATCH_WAVE_MAX);
    var locked: LockedAllocator = .{ .child = arena, .io = ctx.io };
    const shared = locked.allocator();
    var group: Io.Group = .init;
    for (paths[1..], slots[1..]) |path, *slot| {
        const args = .{ shared, ctx, root_dir, path, want, slot };
        group.concurrent(ctx.io, load_slot, args) catch |err| switch (err) {
            error.ConcurrencyUnavailable => load_slot(shared, ctx, root_dir, path, want, slot),
        };
    }
    load_slot(shared, ctx, root_dir, paths[0], want, &slots[0]);
    group.await(ctx.io) catch |err| switch (err) {
        error.Canceled => {
            ctx.io.recancel();
            return error.IoError;
        },
    };
    // A load on this thread may leave the detail of a later file. The caller loads each
    // failed file again, and that load sets its detail.
    last_error_detail.clear();
}

fn load_slot(
    shared: Allocator,
    ctx: *const ReadContext,
    root_dir: Io.Dir,
    raw_path: []const u8,
    want: LineWant,
    slot: *BatchSlot,
) void {
    // Not freed here: the loaded file points into it, and its memory belongs to the
    // caller's arena through `shared`.
    var slot_arena: std.heap.ArenaAllocator = .init(shared);
    // The error is not lost: the caller loads a failed slot again and returns its error.
    const file = load_slot_file(slot_arena.allocator(), ctx, root_dir, raw_path, want, &.{});
    slot.* = if (file) |loaded|
        .{ .loaded = loaded }
    else |_|
        .failed;
    // A detail left on a worker thread would point into the caller's arena after it resets.
    last_error_detail.clear();
}

fn load_slot_file(
    arena: Allocator,
    ctx: *const ReadContext,
    root_dir: Io.Dir,
    raw_path: []const u8,
    want: LineWant,
    ranges: []const LineRange,
) ReadError!LoadedFile {
    if (raw_path.len == 0) return error.MissingFile;
    var file = try open_file(arena, ctx.io, ctx.root_path, root_dir, raw_path);
    defer file.close(ctx.io);
    const stat = file.stat(ctx.io) catch return error.IoError;
    if (stat.size > FILE_BYTES_MAX) {
        return load_huge(arena, ctx, file, stat.size, raw_path, want, ranges);
    }
    const bytes = try read_file_at(
        arena,
        ctx.io,
        ctx.root_path,
        file,
        stat,
        raw_path,
        ctx.file_lease,
    );
    return split_loaded(arena, raw_path, bytes, want);
}
const BATCH_CUT_NOTE = "[truncated: {s} shows lines {d}-{d} of {d}]\n" ++
    "Next step: read{{path=\"{s}\", lines={{{d}, {d}}}}} for the rest.\n";

/// The lines of one `.batch` file. `default_cut` is set when only the default line cap
/// ends the span before the end of the file.
const BatchSpan = struct { first: u32, last: u32, default_cut: bool };

fn batch_span(req: ReadRequest, total: u32, offset: u32, limit: u32) BatchSpan {
    const first: u32 = if (total == 0)
        0
    else if (req.tail) |tail_n| blk: {
        const count = @max(tail_n, 1);
        break :blk if (count >= total) 1 else total - count + 1;
    } else if (offset > total)
        0
    else
        offset;
    const last: u32 = if (first == 0)
        0
    else if (req.tail != null)
        total
    else
        @min(total, first +| limit -| 1);
    assert(last <= total);
    const default_cut = req.ranges.len == 0 and req.limit == null and req.tail == null and
        last < total;
    return .{ .first = first, .last = last, .default_cut = default_cut };
}

/// The most bytes that the next step of a cut `.batch` file uses.
fn batch_cut_note_max(loaded: LoadedFile) usize {
    const path = loaded.display_path;
    const total = loaded.total;
    return std.fmt.count(BATCH_CUT_NOTE, .{ path, total, total, total, path, total, total });
}

/// The bytes that one `.batch` file adds when no byte budget cuts it.
fn batch_lines_need(loaded: LoadedFile, span: BatchSpan) usize {
    const path = loaded.display_path;
    var need: usize = std.fmt.count("=== {s} ({d} lines) ===\n", .{ path, loaded.total });
    if (span.default_cut) need += batch_cut_note_max(loaded);
    if (loaded.lines.len == 0 or span.first == 0) return need;
    assert(span.first > loaded.base);
    const end_1: u32 = @intCast(loaded.base + loaded.lines.len);
    const tag_len = model_text.line_tag("").len;
    var line_num = span.first;
    while (line_num <= span.last and line_num <= end_1) : (line_num += 1) {
        // The row is `<line>#<tag>\t<text>\n`.
        need += std.fmt.count("{d}", .{line_num}) + tag_len + 3 + loaded.line(line_num).len;
    }
    return need;
}

/// Gives each file of a wave its cap. When `needs` fit in `budget`, each cap is the need, so
/// no cap cuts a file. If not, the files at or below the even share keep their need, and the
/// larger files split the rest evenly, with a floor of `BATCH_FILE_BYTES_MIN`. The caps do
/// not depend on the order of the files.
fn fill_caps(needs: []const usize, budget: usize, floor: usize, caps: []usize) void {
    assert(needs.len == caps.len);
    assert(needs.len > 0 and needs.len <= BATCH_WAVE_MAX);
    @memcpy(caps, needs);
    var total: usize = 0;
    for (needs) |need| total +|= need;
    if (total <= budget) return;

    var settled: [BATCH_WAVE_MAX]bool = @splat(false);
    var left = budget;
    var open = needs.len;
    // Each pass but the last settles a file, so `needs.len` passes are enough.
    for (0..needs.len) |_| {
        const share = left / open;
        var changed = false;
        for (needs, 0..) |need, i| {
            if (settled[i] or need > share) continue;
            settled[i] = true;
            left -= need;
            open -= 1;
            changed = true;
        }
        // The needs are larger than the budget, so one file or more stays open.
        assert(open > 0);
        if (!changed) break;
    }
    const share = @max(left / open, floor);
    for (settled[0..needs.len], caps) |is_settled, *dst| {
        if (!is_settled) dst.* = share;
    }
}

fn run_batch(
    arena: Allocator,
    ctx: *const ReadContext,
    root_dir: Io.Dir,
    req: ReadRequest,
    budget: usize,
    load: BatchLoad,
) ReadError!ReadResult {
    const raw_paths: []const []const u8 = if (req.qid) |qid| blk: {
        const store = ctx.handles orelse return error.UnknownHandle;
        const handle = store.get(qid) orelse return error.UnknownHandle;
        const copies = try arena.alloc([]const u8, handle.paths.len);
        for (handle.paths, copies) |p, *dst| dst.* = p;
        break :blk copies;
    } else req.paths;

    if (raw_paths.len == 0) {
        if (req.qid != null) {
            return .{
                .mode = .batch,
                .entries = &.{},
                .text = "(0 files)\n",
                .truncated = false,
            };
        }
        return error.MissingTarget;
    }

    var entries: std.ArrayList(ReadEntry) = .empty;
    var out: std.ArrayList(u8) = .empty;
    const reserve: usize = 192;
    const soft_cap = budget -| reserve;
    const line_reserve: usize = 4;
    const line_soft_cap: usize = batch_read_max().lines -| line_reserve;
    var rendered_lines: usize = 0;
    var truncated = raw_paths.len > BATCH_FILES_MAX;
    const files_limit = @min(raw_paths.len, BATCH_FILES_MAX);
    const per_file_offset = if (req.ranges.len == 1)
        req.ranges[0].first
    else
        req.offset orelse 1;
    const per_file_limit = if (req.ranges.len == 1)
        req.ranges[0].last - req.ranges[0].first + 1
    else
        req.limit orelse DEFAULT_BATCH_LINES;
    const want: LineWant = if (req.outline)
        .count
    else if (req.tail) |tail_n|
        .{ .tail = @max(tail_n, 1) }
    else
        .{ .span = .{ .first = per_file_offset, .count = per_file_limit } };
    const parallel = load == .parallel and files_limit >= BATCH_PARALLEL_MIN;
    var wave: [BATCH_WAVE_MAX]BatchSlot = undefined;
    var needs: [BATCH_WAVE_MAX]usize = @splat(0);
    var caps: [BATCH_WAVE_MAX]usize = @splat(0);
    var line_needs: [BATCH_WAVE_MAX]usize = @splat(0);
    var line_caps: [BATCH_WAVE_MAX]usize = @splat(0);
    var outlines: [BATCH_WAVE_MAX]?ReadResult = @splat(null);
    var wave_start: usize = 0;
    var files_noted: u32 = 0;
    var wave_len: usize = 0;
    for (raw_paths[0..files_limit], 0..) |raw_path, idx| {
        if (idx > 0 and (out.items.len >= soft_cap or rendered_lines >= line_soft_cap)) {
            truncated = true;
            break;
        }
        if (idx == wave_start + wave_len) {
            wave_start = idx;
            wave_len = @min(BATCH_WAVE_MAX, files_limit - idx);
            const wave_paths = raw_paths[idx..][0..wave_len];
            const slots = wave[0..wave_len];
            if (parallel) {
                try load_wave(arena, ctx, root_dir, wave_paths, want, slots);
            } else {
                for (wave_paths, slots) |path, *slot| {
                    load_slot(arena, ctx, root_dir, path, want, slot);
                }
            }
            // The caps bind only when the wave is larger than the budget that is left. Each
            // file of a later wave keeps the least share.
            const wave_remaining = soft_cap -| out.items.len;
            const wave_lines_rem = line_soft_cap -| rendered_lines;
            const later_files = files_limit - (idx + wave_len);
            for (
                slots,
                needs[0..wave_len],
                line_needs[0..wave_len],
                outlines[0..wave_len],
            ) |slot, *need, *line_need, *outline| {
                need.* = 0;
                line_need.* = 0;
                outline.* = null;
                const preloaded = switch (slot) {
                    .loaded => |preloaded| preloaded,
                    .failed => continue,
                };
                if (req.outline) {
                    const outline_cap = @max(wave_remaining, 128);
                    const sub = try run_outline(arena, ctx, preloaded, req.ranges, outline_cap);
                    need.* = if (sub.truncated) wave_remaining +| 1 else sub.text.len;
                    line_need.* = if (sub.truncated)
                        wave_lines_rem +| 1
                    else
                        std.mem.count(u8, sub.text, "\n");
                    if (!sub.truncated) outline.* = sub;
                } else {
                    const span = batch_span(req, preloaded.total, per_file_offset, per_file_limit);
                    need.* = batch_lines_need(preloaded, span);
                    const span_lines: usize = if (span.first > 0 and span.last >= span.first)
                        span.last - span.first + 1
                    else
                        0;
                    line_need.* = 1 + span_lines + @as(usize, if (span.default_cut) 2 else 0);
                }
            }
            fill_caps(
                needs[0..wave_len],
                wave_remaining -| later_files * BATCH_FILE_BYTES_MIN,
                BATCH_FILE_BYTES_MIN,
                caps[0..wave_len],
            );
            fill_caps(
                line_needs[0..wave_len],
                wave_lines_rem -| later_files * BATCH_FILE_LINES_MIN,
                BATCH_FILE_LINES_MIN,
                line_caps[0..wave_len],
            );
        }
        const slot = idx - wave_start;
        assert(slot < wave_len);
        // A failed load runs again here, so its error and detail are those of this file.
        const loaded = switch (wave[slot]) {
            .loaded => |preloaded| preloaded,
            .failed => try load_file(arena, ctx, root_dir, raw_path, want, &.{}),
        };
        const remaining = soft_cap -| out.items.len;
        const lines_remaining = line_soft_cap -| rendered_lines;
        const cut = caps[slot] < needs[slot];
        const line_cut = line_caps[slot] < line_needs[slot];
        const file_cap = if (cut)
            @min(remaining, @max(caps[slot], BATCH_FILE_BYTES_MIN))
        else
            remaining;

        if (req.outline) {
            const whole: ?ReadResult = if (cut) null else outlines[slot];
            const sub = whole orelse
                try run_outline(arena, ctx, loaded, req.ranges, @max(file_cap, 128));
            const sub_lines = std.mem.count(u8, sub.text, "\n");
            if (idx > 0 and (out.items.len + sub.text.len > soft_cap or
                rendered_lines + sub_lines > line_soft_cap))
            {
                truncated = true;
                break;
            }
            try out.appendSlice(arena, sub.text);
            rendered_lines += sub_lines;
            try entries.append(arena, sub.entries[0]);
            if (sub.truncated) truncated = true;
            continue;
        }

        const total = loaded.total;
        const span = batch_span(req, total, per_file_offset, per_file_limit);
        const first = span.first;
        const target_last = span.last;
        const header = try std.fmt.allocPrint(
            arena,
            "=== {s} ({d} lines{s}) ===\n",
            .{
                loaded.display_path,
                total,
                if (loaded.huge) |bytes| try arena.print(", huge file: {s}", .{
                    try huge_file.size_text(arena, bytes),
                }) else "",
            },
        );
        if (idx > 0 and (out.items.len + header.len + 24 > soft_cap or lines_remaining < 4)) {
            truncated = true;
            break;
        }

        const file_line_cap = if (line_cut)
            @min(lines_remaining, @max(line_caps[slot], BATCH_FILE_LINES_MIN))
        else
            lines_remaining;
        const span_lines: usize = if (first > 0 and target_last >= first)
            target_last - first + 1
        else
            0;
        const needs_note_room = cut or line_cut or span.default_cut or
            (1 + span_lines > file_line_cap);
        const max_body_lines: usize = if (needs_note_room)
            @max(file_line_cap -| 3, 1)
        else
            file_line_cap -| 1;
        const effective_last: u32 = if (first > 0 and span_lines > max_body_lines)
            first +| @as(u32, @intCast(max_body_lines)) -| 1
        else
            target_last;

        var actual_last: u32 = 0;
        var file_trunc = (effective_last < total and first > 0);
        // A cut file keeps room for its own next step, so the files after it stay whole.
        const body_cap = if (cut or effective_last < target_last or span.default_cut)
            file_cap -| (header.len + batch_cut_note_max(loaded))
        else
            file_cap -| header.len;
        const body = try format_numbered_range(
            arena,
            loaded,
            first,
            effective_last,
            @max(body_cap, 64),
            &actual_last,
            &file_trunc,
        );
        if (file_trunc) truncated = true;

        const out_before = out.items.len;
        try out.appendSlice(arena, header);
        try out.appendSlice(arena, body);
        // A file that the default line cap, line budget, or byte budget cut says so.
        if (actual_last > 0 and actual_last < total and
            (span.default_cut or actual_last < target_last))
        {
            try out.print(arena, BATCH_CUT_NOTE, .{
                loaded.display_path, first,           actual_last, total,
                loaded.display_path, actual_last + 1, total,
            });
            files_noted += 1;
        }
        rendered_lines += std.mem.count(u8, out.items[out_before..], "\n");
        try entries.append(arena, .{
            .path = loaded.display_path,
            .first = first,
            .last = actual_last,
            .total = total,
            .truncated = file_trunc,
            .payload = .{ .text = body },
        });
    }

    // The note counts files: it is for files left out, or for a cut that no file line names.
    if (truncated and (entries.items.len < raw_paths.len or files_noted == 0)) {
        const note = try std.fmt.allocPrint(
            arena,
            "[truncated batch read: showing {d} of {d} files within budget]\n" ++
                "Next step: read remaining paths individually with " ++
                "read{{path=\"...\", lines={{a,b}}}} or symbols{{path=, body=true}}.\n",
            .{ entries.items.len, raw_paths.len },
        );
        try out.appendSlice(arena, note);
    }

    return .{
        .mode = .batch,
        .entries = entries.items,
        .truncated = truncated,
        .text = out.items,
        .files_left = raw_paths.len - entries.items.len,
    };
}

fn render_single_header(
    arena: Allocator,
    display_path: []const u8,
    first: u32,
    last: u32,
    total: u32,
    body: []const u8,
    truncated: bool,
) Allocator.Error![]const u8 {
    if (!truncated) {
        return std.fmt.allocPrint(
            arena,
            "{s}:{d}-{d} of {d}\n{s}",
            .{ display_path, first, last, total, body },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "{s}:{d}-{d} of {d}\n{s}[truncated]\n" ++
            "Next step: read{{path=\"{s}\", lines={{{d}, {d}}}}} to read the rest.\n",
        .{ display_path, first, last, total, body, display_path, last + 1, total },
    );
}

fn utf8_prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

fn doc_start_line(lines: []const []const u8, entry: read_defs.Entry) u32 {
    if (entry.doc > 0) return entry.first - @min(entry.doc, entry.first -| 1);
    var start = entry.first;
    while (start > 1) {
        const prev = std.mem.trimStart(u8, lines[start - 2], " \t");
        if (!is_doc_comment_line(prev)) break;
        start -= 1;
    }
    return start;
}

fn is_doc_comment_line(trimmed: []const u8) bool {
    return std.mem.startsWith(u8, trimmed, "///") or
        std.mem.startsWith(u8, trimmed, "//") or
        std.mem.startsWith(u8, trimmed, "--") or
        (trimmed.len > 0 and trimmed[0] == '#');
}

fn count_lines_in(bytes: []const u8) u32 {
    if (bytes.len == 0) return 0;
    var count: u32 = 1;
    for (bytes) |b| {
        if (b == '\n') count += 1;
    }
    if (bytes[bytes.len - 1] == '\n' and count > 1) count -= 1;
    return count;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestFixture = struct {
    tmp: testing.TmpDir,
    root_buf: [Io.Dir.max_path_bytes]u8 = undefined,
    root_path: []const u8 = "",

    fn init(fixture: *TestFixture) !void {
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        try fixture.tmp.dir.createDirPath(testing.io, "workspace");
        var ws = try fixture.tmp.dir.openDir(testing.io, "workspace", .{});
        defer ws.close(testing.io);
        const len = try ws.realPath(testing.io, &fixture.root_buf);
        fixture.root_path = fixture.root_buf[0..len];
    }

    fn deinit(fixture: *TestFixture) void {
        fixture.tmp.cleanup();
    }

    fn write_ws(fixture: *TestFixture, sub_path: []const u8, data: []const u8) !void {
        var ws = try fixture.tmp.dir.openDir(testing.io, "workspace", .{});
        defer ws.close(testing.io);
        if (std.fs.path.dirname(sub_path)) |parent| {
            try ws.createDirPath(testing.io, parent);
        }
        try ws.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn write_outside(fixture: *TestFixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        }
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn ctx(fixture: *const TestFixture) ReadContext {
        return .{ .io = testing.io, .root_path = fixture.root_path };
    }
};

test "unified_read: slice, whole, and lines modes" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("notes.txt", "line1\nline2\nline3\nline4\nline5\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Slice with offset & limit.
    const r_slice = try execute(arena, &c, .{ .path = "notes.txt", .offset = 2, .limit = 2 });
    try testing.expectEqual(ReadMode.slice, r_slice.mode);
    try testing.expectEqual(@as(u32, 2), r_slice.entries[0].first);
    try testing.expectEqual(@as(u32, 3), r_slice.entries[0].last);
    try testing.expectEqual(@as(u32, 5), r_slice.entries[0].total);
    try testing.expect(r_slice.truncated);
    const line2_expected = try std.fmt.allocPrint(
        arena,
        "2#{s}\tline2",
        .{model_text.line_tag("line2")},
    );
    try testing.expect(std.mem.find(u8, r_slice.text, line2_expected) != null);
    try testing.expect(std.mem.find(u8, r_slice.text, "Next step:") != null);

    // Whole mode returns full raw content.
    const r_whole = try execute(arena, &c, .{ .path = "notes.txt", .whole = true });
    try testing.expectEqual(ReadMode.whole, r_whole.mode);
    try testing.expect(!r_whole.truncated);
    try testing.expectEqualStrings(
        "line1\nline2\nline3\nline4\nline5\n",
        r_whole.entries[0].payload.text,
    );

    // Lines mode returns structured string array.
    const r_lines = try execute(arena, &c, .{ .path = "notes.txt", .lines = true, .offset = 4 });
    try testing.expectEqual(ReadMode.lines, r_lines.mode);
    const items = r_lines.entries[0].payload.lines;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("line4", items[0]);
    try testing.expectEqualStrings("line5", items[1]);
}

test "unified_read: a `..` after a link opens the file that the policy checks by name" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("note.txt", "by name\n");
    try fx.write_outside("vault/note.txt", "by link\n");
    try fx.write_outside("vault/sub/a.txt", "a\n");
    try fx.tmp.dir.symLink(testing.io, "../vault/sub", "workspace/out", .{ .is_directory = true });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();
    const read = try execute(arena, &c, .{ .path = "out/../note.txt", .whole = true });
    try testing.expectEqualStrings("by name\n", read.entries[0].payload.text);
}

test "unified_read: json and jsonl modes with invalid JSON rejection" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("config.json", "{\"port\":8080,\"ok\":true}\n");
    try fx.write_ws("events.jsonl", "{\"id\":1}\n\n{\"id\":2}\n{\"id\":3}\n");
    try fx.write_ws("broken.json", "{not valid json");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Valid JSON object.
    const r_json = try execute(arena, &c, .{ .path = "config.json", .json = true });
    try testing.expectEqual(ReadMode.json, r_json.mode);
    const obj = r_json.entries[0].payload.json_value.object;
    try testing.expectEqual(@as(i64, 8080), obj.get("port").?.integer);

    // Valid JSONL with limit=2 skips blank lines and marks truncated.
    const r_jsonl = try execute(arena, &c, .{
        .path = "events.jsonl",
        .jsonl = true,
        .limit = 2,
    });
    try testing.expectEqual(ReadMode.jsonl, r_jsonl.mode);
    try testing.expect(r_jsonl.truncated);
    const recs = r_jsonl.entries[0].payload.jsonl_values;
    try testing.expectEqual(@as(usize, 2), recs.len);
    try testing.expectEqual(@as(i64, 1), recs[0].object.get("id").?.integer);
    try testing.expectEqual(@as(i64, 2), recs[1].object.get("id").?.integer);

    // Invalid JSON rejected cleanly.
    try testing.expectError(
        error.InvalidJson,
        execute(arena, &c, .{ .path = "broken.json", .json = true }),
    );
}

test "unified_read: outline, symbol, and region modes" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("src/mod.zig",
        \\const std = @import("std");
        \\
        \\/// Computes double of x.
        \\pub fn double(x: u32) u32 {
        \\    return x * 2;
        \\}
        \\
        \\pub fn triple(x: u32) u32 {
        \\    return x * 3;
        \\}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Outline lists both functions.
    const r_out = try execute(arena, &c, .{ .path = "src/mod.zig", .outline = true });
    try testing.expectEqual(ReadMode.outline, r_out.mode);
    const defs = r_out.entries[0].payload.outline;
    try testing.expectEqual(@as(usize, 2), defs.len);
    try testing.expectEqualStrings("double", defs[0].name);
    try testing.expectEqualStrings("function", defs[0].kind);
    try testing.expectEqualStrings("triple", defs[1].name);

    // Symbol mode extracts exact symbol + doc comment.
    const r_sym = try execute(arena, &c, .{ .path = "src/mod.zig", .symbol = "double" });
    try testing.expectEqual(ReadMode.symbol, r_sym.mode);
    try testing.expect(std.mem.find(u8, r_sym.text, "Computes double") != null);
    try testing.expect(std.mem.find(u8, r_sym.text, "return x * 2;") != null);
    try testing.expect(std.mem.find(u8, r_sym.text, "triple") == null);

    // Missing symbol returns error.SymbolNotFound.
    try testing.expectError(
        error.SymbolNotFound,
        execute(arena, &c, .{ .path = "src/mod.zig", .symbol = "nonexistent" }),
    );

    // Region mode resolves enclosing definition for line inside double().
    const r_reg = try execute(arena, &c, .{
        .path = "src/mod.zig",
        .region = .{ .line = 5 },
    });
    try testing.expectEqual(ReadMode.region, r_reg.mode);
    try testing.expect(r_reg.entries[0].first <= 4);
    try testing.expectEqual(@as(u32, 6), r_reg.entries[0].last);
    try testing.expect(std.mem.find(u8, r_reg.text, "return x * 2;") != null);
}

test "unified_read: tail mode with literal match and regex match" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("app.log",
        \\INFO boot
        \\ERROR disk full
        \\INFO retry 1
        \\ERROR timeout 42
        \\ERROR timeout 99
        \\INFO done
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Plain tail=2 returns last 2 lines.
    const r_tail = try execute(arena, &c, .{ .path = "app.log", .tail = 2 });
    try testing.expectEqual(ReadMode.tail, r_tail.mode);
    try testing.expectEqual(@as(u32, 5), r_tail.entries[0].first);
    try testing.expectEqual(@as(u32, 6), r_tail.entries[0].last);

    // tail=2 with literal match="ERROR" returns last 2 ERROR lines.
    const r_match = try execute(arena, &c, .{
        .path = "app.log",
        .tail = 2,
        .match = "ERROR",
    });
    try testing.expect(std.mem.find(u8, r_match.text, "timeout 42") != null);
    try testing.expect(std.mem.find(u8, r_match.text, "timeout 99") != null);
    try testing.expect(std.mem.find(u8, r_match.text, "disk full") == null);

    // tail with regex match.
    const r_rx = try execute(arena, &c, .{
        .path = "app.log",
        .tail = 1,
        .match = "timeout [0-9]+",
        .match_regex = true,
    });
    try testing.expect(std.mem.find(u8, r_rx.text, "timeout 99") != null);
}

test "unified_read: batch multi-file read with budget cap and qid handle resolution" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("a.txt", "alpha line 1\nalpha line 2\n");
    try fx.write_ws("b.txt", "beta line 1\nbeta line 2\n");
    try fx.write_ws("c.txt", "gamma line 1\ngamma line 2\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var handles = query_session.VirtualHandleStore.init(testing.allocator);
    defer handles.deinit();
    _ = try handles.save_with_id(
        "q7-xy",
        .repo,
        "{}",
        "summary",
        "{}",
        0,
        3,
        3,
        false,
        &.{ "a.txt", "b.txt", "c.txt" },
    );

    var c = fx.ctx();
    c.handles = &handles;

    // Batch read via qid resolves all 3 files in one call.
    const r_qid = try execute(arena, &c, .{ .qid = "q7-xy" });
    try testing.expectEqual(ReadMode.batch, r_qid.mode);
    try testing.expect(!r_qid.truncated);
    try testing.expectEqual(@as(usize, 3), r_qid.entries.len);
    try testing.expectEqualStrings("a.txt", r_qid.entries[0].path);
    try testing.expectEqualStrings("c.txt", r_qid.entries[2].path);

    // Batch read with tight budget cap truncates cleanly with Next step:.
    c.max_output_bytes = 256;
    const r_capped = try execute(arena, &c, .{
        .paths = &.{ "a.txt", "b.txt", "c.txt" },
    });
    try testing.expectEqual(ReadMode.batch, r_capped.mode);
    try testing.expect(r_capped.truncated);
    try testing.expect(r_capped.entries.len < 3);
    try testing.expect(std.mem.find(u8, r_capped.text, "Next step:") != null);

    // Unknown qid returns error.UnknownHandle.
    try testing.expectError(
        error.UnknownHandle,
        execute(arena, &c, .{ .qid = "q99-zz" }),
    );
}

test "unified_read: batch gives each requested file a share of a tight budget" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    // 64 bytes per line: 144 lines are 9 KiB and 16 lines are 1 KiB.
    const row = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\n";
    comptime assert(row.len == 64);
    var big: [144 * row.len]u8 = undefined;
    for (0..144) |i| @memcpy(big[i * row.len ..][0..row.len], row);
    try fx.write_ws("big.txt", &big);
    try fx.write_ws("small.txt", big[0 .. 16 * row.len]);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = fx.ctx();
    c.max_output_bytes = 8 * 1024;

    // The large first file is cut by lines and the file after it is still read.
    const r = try execute(arena, &c, .{ .paths = &.{ "big.txt", "small.txt" } });
    try testing.expectEqual(ReadMode.batch, r.mode);
    try testing.expect(r.truncated);
    try testing.expectEqual(2, r.entries.len);
    try testing.expectEqualStrings("big.txt", r.entries[0].path);
    try testing.expect(r.entries[0].truncated);
    try testing.expect(r.entries[0].last < 144);
    // The large file gets what the short file leaves, not an even half of the budget.
    try testing.expect(r.entries[0].last > 80);
    try testing.expectEqualStrings("small.txt", r.entries[1].path);
    try testing.expect(!r.entries[1].truncated);
    try testing.expectEqual(16, r.entries[1].last);
    const next_step = "Next step: read{path=\"big.txt\", lines={";
    try testing.expect(std.mem.find(u8, r.text, next_step) != null);
    try testing.expect(std.mem.find(u8, r.text, "truncated batch read") == null);
    try testing.expect(r.text.len <= 8 * 1024);

    // The order of the files does not change the lines that each file shows.
    const rev = try execute(arena, &c, .{ .paths = &.{ "small.txt", "big.txt" } });
    try testing.expectEqual(2, rev.entries.len);
    try testing.expect(!rev.entries[0].truncated);
    try testing.expectEqual(16, rev.entries[0].last);
    try testing.expectEqual(r.entries[0].last, rev.entries[1].last);
    try testing.expect(rev.text.len <= 8 * 1024);
}

test "unified_read: batch that fits the budget stays whole in each order" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    // 64 bytes per line: 80 lines are 5 KiB and 16 lines are 1 KiB. The large file is
    // more than an even half of the 8 KiB budget, and the two files fit in it.
    const row = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\n";
    comptime assert(row.len == 64);
    var big: [80 * row.len]u8 = undefined;
    for (0..80) |i| @memcpy(big[i * row.len ..][0..row.len], row);
    try fx.write_ws("big.txt", &big);
    try fx.write_ws("small.txt", big[0 .. 16 * row.len]);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = fx.ctx();
    c.max_output_bytes = 8 * 1024;

    const orders: [2][2][]const u8 = .{ .{ "big.txt", "small.txt" }, .{ "small.txt", "big.txt" } };
    for (orders, [2]usize{ 0, 1 }) |order, big_at| {
        const r = try execute(arena, &c, .{ .paths = &order });
        try testing.expect(!r.truncated);
        try testing.expectEqual(2, r.entries.len);
        try testing.expect(!r.entries[big_at].truncated);
        try testing.expectEqual(80, r.entries[big_at].last);
        try testing.expect(!r.entries[1 - big_at].truncated);
        try testing.expectEqual(16, r.entries[1 - big_at].last);
        try testing.expect(std.mem.find(u8, r.text, "truncated") == null);
    }
}

test "unified_read: unconfined reads, missing file Next step, and invalid combinations" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("inside.txt", "safe\n");
    try fx.write_outside("outside.txt", "outside_ok\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Relative parent and absolute paths outside the workspace are allowed.
    const rel_res = try execute(arena, &c, .{ .path = "../outside.txt", .whole = true });
    try testing.expectEqualStrings("outside_ok\n", rel_res.entries[0].payload.text);
    const abs_outside = try fx.tmp.dir.realPathFileAlloc(testing.io, "outside.txt", arena);
    const abs_res = try execute(arena, &c, .{ .path = abs_outside, .whole = true });
    try testing.expectEqualStrings("outside_ok\n", abs_res.entries[0].payload.text);

    // Symlinks to files outside the workspace are followed on POSIX.
    if (builtin.os.tag != .windows) {
        var ws = try fx.tmp.dir.openDir(testing.io, "workspace", .{});
        defer ws.close(testing.io);
        try ws.symLink(testing.io, "../outside.txt", "escape.txt", .{});
        const link_res = try execute(arena, &c, .{ .path = "escape.txt", .whole = true });
        try testing.expectEqualStrings("outside_ok\n", link_res.entries[0].payload.text);
    }

    // Missing file returns MissingFile and formatted Next step without leaking root_path.
    try testing.expectError(
        error.MissingFile,
        execute(arena, &c, .{ .path = "src/missing.zig" }),
    );
    const err_text = try format_error(arena, error.MissingFile, "src/missing.zig");
    try testing.expect(std.mem.find(u8, err_text, "Next step:") != null);
    try testing.expect(std.mem.find(u8, err_text, fx.root_path) == null);

    // Invalid option combinations rejected strictly.
    try testing.expectError(error.MissingTarget, (ReadRequest{}).resolve_mode());
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .paths = &.{"inside.txt"} }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .whole = true, .json = true }).resolve_mode(),
    );
    try testing.expectEqual(
        ReadMode.match,
        try (ReadRequest{ .path = "inside.txt", .match = "err" }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .match_regex = true }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .whole = true, .match = "err" }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .tail = 0 }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .region = .{ .line = 0 } }).resolve_mode(),
    );
    try testing.expectError(
        error.InvalidCombination,
        (ReadRequest{ .path = "inside.txt", .whole = true, .offset = 2 }).resolve_mode(),
    );
    try testing.expectError(error.InvalidEnum, ReadMode.parse("unknown_mode"));

    // Binary file rejected cleanly.
    try fx.write_ws("bin.dat", "abc\x00def");
    try testing.expectError(
        error.BinaryFile,
        execute(arena, &c, .{ .path = "bin.dat", .whole = true }),
    );

    // Whole mode with tight max_bytes truncates cleanly with Next step:.
    const long_data: [400]u8 = @splat('a');
    try fx.write_ws("long.txt", &long_data);
    const r_trunc = try execute(arena, &c, .{
        .path = "long.txt",
        .whole = true,
        .max_bytes = 200,
    });
    try testing.expect(r_trunc.truncated);
    try testing.expect(std.mem.find(u8, r_trunc.text, "Next step:") != null);

    // Multi-symbol read and batch outline work cleanly.
    try fx.write_ws("s1.zig", "pub fn alpha() void {}\npub fn beta() void {}\n");
    try fx.write_ws("s2.zig", "pub fn gamma() void {}\n");
    const r_syms = try execute(arena, &c, .{
        .path = "s1.zig",
        .symbols = &.{ "alpha", "beta" },
    });
    try testing.expect(std.mem.find(u8, r_syms.text, "alpha") != null);
    try testing.expect(std.mem.find(u8, r_syms.text, "beta") != null);

    const r_bout = try execute(arena, &c, .{
        .paths = &.{ "s1.zig", "s2.zig" },
        .outline = true,
    });
    try testing.expectEqual(ReadMode.batch, r_bout.mode);
    try testing.expectEqual(@as(usize, 2), r_bout.entries.len);
    try testing.expectEqual(@as(usize, 2), r_bout.entries[0].payload.outline.len);
    try testing.expectEqual(@as(usize, 1), r_bout.entries[1].payload.outline.len);
}

test "unified_read: ReadHistory untouched invalidation, written_ranges, and external change" {
    const gpa = testing.allocator;
    var hist: ReadHistory = .{};
    defer hist.deinit(gpa);

    const v1 = "l1\nl2\nl3\nl4\nl5\nl6\n";
    try hist.record_shown(gpa, "/ws/a.zig", v1, 100, 6, 1, &.{.{ .first = 1, .last = 6 }});

    // invalidate_all on an untouched file on disk must never falsely report .changed.
    hist.invalidate_all();
    try testing.expectEqual(
        EditRangeResolution.not_shown,
        hist.resolve_edit_range("/ws/a.zig", v1, 100, 2, 3),
    );
    // Real external disk change after invalidation must still report .changed.
    const v_ext = "l1\nEXT\nl3\nl4\nl5\nl6\n";
    try testing.expectEqual(
        EditRangeResolution.changed,
        hist.resolve_edit_range("/ws/a.zig", v_ext, 101, 2, 3),
    );

    // Re-read and apply a tool edit replacing lines 2-3 (2 lines) with 4 lines (2-5).
    try hist.record_shown(gpa, "/ws/a.zig", v1, 100, 6, 2, &.{.{ .first = 1, .last = 6 }});
    const v2 = "l1\nn1\nn2\nn3\nn4\nl4\nl5\nl6\n";
    try hist.record_tool_edit(
        gpa,
        "/ws/a.zig",
        v1,
        v2,
        102,
        &.{.{ .old_start = 2, .old_count = 2, .new_count = 4 }},
    );
    try testing.expectEqual(
        EditRangeResolution{ .exact = .{ .first = 3, .last = 4 } },
        hist.resolve_edit_range("/ws/a.zig", v2, 102, 3, 4),
    );
    // Untouched range below the edit still maps through edit_hunks.
    try testing.expectEqual(
        EditRangeResolution{ .mapped = .{
            .orig = .{ .first = 5, .last = 6 },
            .mapped = .{ .first = 7, .last = 8 },
        } },
        hist.resolve_edit_range("/ws/a.zig", v2, 102, 5, 6),
    );
    // Range straddling the edit boundary into untouched lines still returns .touched.
    try testing.expectEqual(
        EditRangeResolution.touched,
        hist.resolve_edit_range("/ws/a.zig", v2, 102, 3, 6),
    );
    // External disk change after tool edit still returns .changed.
    try testing.expectEqual(
        EditRangeResolution.changed,
        hist.resolve_edit_range("/ws/a.zig", v_ext, 103, 3, 4),
    );
}

test "unified_read: ReadHistory allows edit when changes occur after requested lines" {
    const gpa = testing.allocator;
    var hist: ReadHistory = .{};
    defer hist.deinit(gpa);

    const v1 = "l1\nl2\nl3\nl4\nl5\nl6\n";
    try hist.record_shown(gpa, "/ws/a.zig", v1, 100, 6, 1, &.{.{ .first = 1, .last = 6 }});

    // External change on line 5 leaves lines 1-4 byte-for-byte identical.
    const v_tail_changed = "l1\nl2\nl3\nl4\nCHANGED5\nl6\n";
    try testing.expectEqual(
        EditRangeResolution{ .exact = .{ .first = 2, .last = 4 } },
        hist.resolve_edit_range("/ws/a.zig", v_tail_changed, 101, 2, 4),
    );
    // Requesting line 5 (at the changed line) or line 6 (after it) still refuses with .changed.
    try testing.expectEqual(
        EditRangeResolution.changed,
        hist.resolve_edit_range("/ws/a.zig", v_tail_changed, 101, 5, 5),
    );

    // Changing line 2's terminator (EOF vs \n) invalidates line 2, while line 1 remains safe.
    const no_nl = "l1\nl2";
    const with_nl = "l1\nl2\nl3\n";
    try hist.record_shown(gpa, "/ws/b.zig", no_nl, 200, 2, 2, &.{.{ .first = 1, .last = 2 }});
    try testing.expectEqual(
        EditRangeResolution{ .exact = .{ .first = 1, .last = 1 } },
        hist.resolve_edit_range("/ws/b.zig", with_nl, 201, 1, 1),
    );
    try testing.expectEqual(
        EditRangeResolution.changed,
        hist.resolve_edit_range("/ws/b.zig", with_nl, 201, 2, 2),
    );

    // After a tool edit + later external formatting below the target, editing above succeeds,
    // and record_tool_edit trims lines past the external change so they cannot be authorized later.
    try hist.record_shown(gpa, "/ws/c.zig", v1, 300, 6, 3, &.{.{ .first = 1, .last = 6 }});
    const c_after_ext = "l1\nl2\nl3\nl4\nFMT5\nl6\n";
    try testing.expectEqual(
        EditRangeResolution{ .exact = .{ .first = 1, .last = 2 } },
        hist.resolve_edit_range("/ws/c.zig", c_after_ext, 301, 1, 2),
    );
    const c_after_edit = "L1\nL2\nl3\nl4\nFMT5\nl6\n";
    try hist.record_tool_edit(
        gpa,
        "/ws/c.zig",
        c_after_ext,
        c_after_edit,
        302,
        &.{.{ .old_start = 1, .old_count = 2, .new_count = 2 }},
    );
    // Line 3-4 (still before FMT5) stay exact; line 5-6 (at/after FMT5) were trimmed to .not_shown.
    try testing.expectEqual(
        EditRangeResolution{ .exact = .{ .first = 3, .last = 4 } },
        hist.resolve_edit_range("/ws/c.zig", c_after_edit, 302, 3, 4),
    );
    try testing.expectEqual(
        EditRangeResolution.not_shown,
        hist.resolve_edit_range("/ws/c.zig", c_after_edit, 302, 5, 5),
    );
}

test "unified_read: edit_only grep scope does not dedup read and invalidate_dedup_call rolls back" {
    const gpa = testing.allocator;
    var hist: ReadHistory = .{};
    defer hist.deinit(gpa);

    const v1 = "l1\nl2\nl3\nl4\nl5\nl6\n";
    // Sparse grep hits record edit authorization without polluting read dedup.
    try hist.record_shown_scoped(
        gpa,
        "/ws/a.zig",
        v1,
        100,
        6,
        1,
        &.{ .{ .first = 2, .last = 2 }, .{ .first = 5, .last = 5 } },
        .edit_only,
    );
    try testing.expect(hist.check_unchanged("/ws/a.zig", v1, 100) == null);
    try testing.expectEqual(
        RangeStatus.ok,
        hist.has_shown_range("/ws/a.zig", v1, 100, 2, 2),
    );

    // Call 2 reads lines 1-3 (kept); call 3 reads lines 4-6 (later truncated/spilled).
    try hist.record_shown(gpa, "/ws/a.zig", v1, 100, 6, 2, &.{.{ .first = 1, .last = 3 }});
    try hist.record_shown(gpa, "/ws/a.zig", v1, 100, 6, 3, &.{.{ .first = 4, .last = 6 }});
    try hist.record_shown(gpa, "/ws/b.zig", v1, 100, 6, 3, &.{.{ .first = 1, .last = 6 }});

    // Rolling back call 3 preserves call 2 on a.zig and clears b.zig dedup completely.
    hist.invalidate_dedup_call(3);
    const info_a = hist.check_unchanged("/ws/a.zig", v1, 100).?;
    try testing.expectEqual(@as(u32, 2), info_a.call_num);
    try testing.expectEqual(@as(usize, 1), info_a.shown.len);
    try testing.expectEqual(@as(u32, 1), info_a.shown[0].first);
    try testing.expectEqual(@as(u32, 3), info_a.shown[0].last);
    try testing.expect(hist.check_unchanged("/ws/b.zig", v1, 100) == null);
}

test "unified_read: standalone match without tail and specific InvalidCombination errors" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws(
        "build.log",
        "info: start\nFAIL: test_a\nok: test_b\nerror: bad token\nFAIL: test_c\n",
    );
    const c = fx.ctx();

    // 1. Standalone literal match without tail filters matching lines across the file.
    const r_lit = try execute(arena, &c, .{ .path = "build.log", .match = "FAIL" });
    try testing.expectEqual(ReadMode.match, r_lit.mode);
    try testing.expect(!r_lit.truncated);
    const fail_a = try std.fmt.allocPrint(
        arena,
        "2#{s}\tFAIL: test_a\n",
        .{model_text.line_tag("FAIL: test_a")},
    );
    const fail_c = try std.fmt.allocPrint(
        arena,
        "5#{s}\tFAIL: test_c\n",
        .{model_text.line_tag("FAIL: test_c")},
    );
    try testing.expect(std.mem.find(u8, r_lit.text, fail_a) != null);
    try testing.expect(std.mem.find(u8, r_lit.text, fail_c) != null);
    try testing.expect(std.mem.find(u8, r_lit.text, "ok: test_b") == null);

    // 2. Standalone regex match with offset + limit.
    const r_re = try execute(arena, &c, .{
        .path = "build.log",
        .match = "FAIL|error:",
        .match_regex = true,
        .offset = 3,
        .limit = 1,
    });
    try testing.expectEqual(ReadMode.match, r_re.mode);
    try testing.expect(r_re.truncated);
    const err_tok = try std.fmt.allocPrint(
        arena,
        "4#{s}\terror: bad token\n",
        .{model_text.line_tag("error: bad token")},
    );
    try testing.expect(std.mem.find(u8, r_re.text, err_tok) != null);
    try testing.expect(std.mem.find(u8, r_re.text, fail_c) == null);

    // 3. Specific InvalidCombination error messages name the exact conflicting options.
    const e_modes = try format_request_error(
        arena,
        error.InvalidCombination,
        .{ .path = "build.log", .whole = true, .ranges = &.{.{ .first = 1, .last = 2 }} },
        "build.log",
    );
    try testing.expect(std.mem.find(u8, e_modes, "whole") != null);
    try testing.expect(std.mem.find(u8, e_modes, "lines={...}") != null);

    const e_batch = try format_request_error(
        arena,
        error.InvalidCombination,
        .{ .paths = &.{"build.log"}, .whole = true },
        "",
    );
    try testing.expect(std.mem.find(u8, e_batch, "paths/qid") != null);
    try testing.expect(std.mem.find(u8, e_batch, "whole") != null);
    const e_regex = try format_request_error(
        arena,
        error.InvalidCombination,
        .{ .path = "build.log", .match_regex = true },
        "build.log",
    );
    try testing.expect(std.mem.find(u8, e_regex, "match_regex=true requires match=") != null);

    const e_range = try format_request_error(
        arena,
        error.InvalidCombination,
        .{ .path = "build.log", .ranges = &.{.{ .first = 10, .last = 5 }} },
        "build.log",
    );
    try testing.expect(std.mem.find(u8, e_range, "{10, 5}") != null);
}

test "unified_read: cut_note names a range that the byte limit cut, not a short or capped one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    var content: Io.Writer.Allocating = .init(arena);
    for (1..2001) |i| {
        try content.writer.print(
            "const line_{d} = \"0123456789abcdefghijklmnopqrstuvwxyz\";\n",
            .{i},
        );
    }
    try fx.write_ws("big.zig", content.written());
    const c = fx.ctx();

    const long: ReadRequest = .{ .path = "big.zig", .ranges = &.{.{ .first = 1, .last = 2000 }} };
    const long_res = try execute(arena, &c, long);
    const last = long_res.entries[0].last;
    try testing.expect(last < 2000);
    const note = (try cut_note(arena, long, long_res)) orelse return error.TestUnexpectedResult;
    const wanted = try arena.print("cut big.zig at line {d} of 2000", .{last});
    try testing.expect(std.mem.find(u8, note, wanted) != null);

    const short: ReadRequest = .{ .path = "big.zig", .ranges = &.{.{ .first = 1, .last = 3 }} };
    try testing.expectEqual(null, try cut_note(arena, short, try execute(arena, &c, short)));

    var capped = long;
    capped.max_bytes = 2000;
    const capped_res = try execute(arena, &c, capped);
    try testing.expect(capped_res.truncated);
    try testing.expectEqual(null, try cut_note(arena, capped, capped_res));
}

test "unified_read: clamped transport cap limits output and records only emitted lines" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var content: Io.Writer.Allocating = .init(arena);
    for (1..301) |i| {
        try content.writer.print(
            "const line_{d:0>3}_payload = \"0123456789abcdefghijklmnopqrstuvwxyz0123456789\";\n",
            .{i},
        );
    }
    const content_bytes = content.written();
    try fx.write_ws("big.zig", content_bytes);
    const c = fx.ctx();

    const guard = context_budget.WindowGuard.enter_with_transport(1_048_576, 9_200);
    defer guard.exit();

    // 1. Slice mode stops within clamped budget (~8_400 B) and emits Next step:.
    const next_prefix = "Next step: read{path=\"big.zig\", lines={";
    const r_slice = try execute(arena, &c, .{ .path = "big.zig", .offset = 1, .limit = 300 });
    try testing.expect(r_slice.truncated);
    try testing.expect(r_slice.text.len <= 8_400);
    try testing.expect(r_slice.entries[0].last < 300);
    try testing.expect(std.mem.find(u8, r_slice.text, next_prefix) != null);

    // 2. Lines mode records only actual emitted lines, not the requested target_last.
    const r_lines = try execute(arena, &c, .{
        .path = "big.zig",
        .lines = true,
        .offset = 1,
        .limit = 300,
    });
    try testing.expect(r_lines.truncated);
    try testing.expect(r_lines.text.len <= 8_400);
    try testing.expect(r_lines.entries[0].last < 300);
    try testing.expectEqual(
        @as(usize, r_lines.entries[0].last),
        r_lines.entries[0].payload.lines.len,
    );

    // 3. Ranges mode stops within clamped budget and emits Next step:.
    const r_ranges = try execute(arena, &c, .{
        .path = "big.zig",
        .ranges = &.{.{ .first = 1, .last = 300 }},
    });
    try testing.expect(r_ranges.truncated);
    try testing.expect(r_ranges.text.len <= 9_200);
    try testing.expect(r_ranges.entries[0].last < 300);
    try testing.expect(std.mem.find(u8, r_ranges.text, next_prefix) != null);
    // Lua data view uses pre-transport read_data_bytes (40 KiB) so scripts do not lose lines.
    const r_ld = r_ranges.entries[0].lua_data.?;
    try testing.expect(!r_ld.truncated);
    const all_lines: ReadRequest = .{
        .path = "big.zig",
        .ranges = &.{.{ .first = 1, .last = 300 }},
    };
    try testing.expectEqual(null, try cut_note(arena, all_lines, r_ranges));
    try testing.expectEqual(@as(u32, 300), r_ld.last);
    try testing.expectEqual(@as(usize, 300), r_ld.lines.?.len);
    var hist: ReadHistory = .{};
    defer hist.deinit(gpa);
    const emitted_last = r_lines.entries[0].last;

    try hist.record_shown(
        gpa,
        "/ws/big.zig",
        content_bytes,
        100,
        300,
        1,
        &.{.{ .first = r_lines.entries[0].first, .last = emitted_last }},
    );
    try testing.expectEqual(
        RangeStatus.ok,
        hist.has_shown_range("/ws/big.zig", content_bytes, 100, 1, emitted_last),
    );
    try testing.expectEqual(
        RangeStatus.not_shown,
        hist.has_shown_range("/ws/big.zig", content_bytes, 100, emitted_last + 1, 300),
    );
}

test "unified_read: full alias is accepted without altering canonical REQUEST_FIELDS" {
    try testing.expect(is_alias("full"));
    try testing.expect(!is_alias("whole"));
    try testing.expect(!is_alias("bogus"));
    try testing.expectEqual(REQUEST_FIELDS.len + REQUEST_ALIASES.len, ACCEPTED_FIELDS.len);
}
test "unified_read: missing file surfaces missing.zig hints and recovers moved symbol" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws(".git/HEAD", "ref: refs/heads/main\n");
    try fx.write_ws(
        "src/alpha.zig",
        "pub fn moved_helper(x: u32) u32 {\n    return x + 42;\n}\n",
    );

    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = fx.ctx();
    c.finder = trees.finder();

    try testing.expectError(error.MissingFile, execute(arena, &c, .{ .path = "src/alpa.zig" }));
    const err_text = try format_error(arena, error.MissingFile, "src/alpa.zig");
    try testing.expect(std.mem.find(u8, err_text, "Nearest folder that exists: src") != null);
    try testing.expect(std.mem.find(u8, err_text, "Close names there: alpha.zig") != null);
    try testing.expect(std.mem.find(u8, err_text, fx.root_path) == null);

    // Missing file with symbol= recovers moved definition via read_defs.recover.
    const rec = try execute(arena, &c, .{
        .path = "src/old_location.zig",
        .symbol = "moved_helper",
    });
    try testing.expectEqual(ReadMode.symbol, rec.mode);
    try testing.expect(std.mem.find(u8, rec.text, "moved_helper") != null);
    try testing.expect(std.mem.find(u8, rec.text, "alpha.zig") != null);
    try testing.expect(std.mem.find(u8, rec.text, fx.root_path) == null);
}

test "unified_read: directory returns IsDir with query guidance; images report mime and size" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("src/sub/item.zig", "pub const x = 1;\n");
    try fx.write_ws("pic.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR");
    try fx.write_ws("photo.jpg", "\xff\xd8\xff\xe0\x00\x10JFIF");
    try fx.write_ws("anim.webp", "RIFF\x00\x00\x00\x00WEBP");
    try fx.write_ws("icon.gif", "GIF89a\x01\x00");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    try testing.expectError(error.IsDir, execute(arena, &c, .{ .path = "src/sub" }));
    const dir_err = try format_error(arena, error.IsDir, "src/sub");
    try testing.expect(
        std.mem.find(u8, dir_err, "files{path=\"src/sub\", depth=1}") != null,
    );

    const Cases = [_]struct { path: []const u8, want: []const u8 }{
        .{ .path = "pic.png", .want = "pic.png is an image (image/png, 16 bytes)" },
        .{ .path = "photo.jpg", .want = "photo.jpg is an image (image/jpeg, 10 bytes)" },
        .{ .path = "anim.webp", .want = "anim.webp is an image (image/webp, 12 bytes)" },
        .{ .path = "icon.gif", .want = "icon.gif is an image (image/gif, 8 bytes)" },
    };
    for (Cases) |tc| {
        try testing.expectError(error.BinaryFile, execute(arena, &c, .{ .path = tc.path }));
        const img_err = try format_error(arena, error.BinaryFile, tc.path);
        try testing.expectEqualStrings(tc.want, img_err);
    }
}

test "unified_read: numbered range, tail, and match emit line#tag" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("lines.txt", "alpha\nbeta needle\ngamma\ndelta needle\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    const t_beta = model_text.line_tag("beta needle");
    const t_delta = model_text.line_tag("delta needle");
    const want_beta = try std.fmt.allocPrint(arena, "2#{s}\tbeta needle\n", .{&t_beta});
    const want_delta = try std.fmt.allocPrint(arena, "4#{s}\tdelta needle\n", .{&t_delta});

    const ranged = try execute(arena, &c, .{ .path = "lines.txt", .offset = 2, .limit = 2 });
    try testing.expect(std.mem.find(u8, ranged.text, want_beta) != null);

    const tailed = try execute(arena, &c, .{ .path = "lines.txt", .tail = 2 });
    try testing.expect(std.mem.find(u8, tailed.text, want_delta) != null);

    const matched = try execute(arena, &c, .{ .path = "lines.txt", .match = "needle" });
    try testing.expect(std.mem.find(u8, matched.text, want_beta) != null);
    try testing.expect(std.mem.find(u8, matched.text, want_delta) != null);
}

fn expect_same_payload(want: Payload, got: Payload) !void {
    try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .text => |text| try testing.expectEqualStrings(text, got.text),
        .lines => |lines| {
            try testing.expectEqual(lines.len, got.lines.len);
            for (lines, got.lines) |a, b| try testing.expectEqualStrings(a, b);
        },
        .outline => |items| {
            try testing.expectEqual(items.len, got.outline.len);
            for (items, got.outline) |a, b| {
                try testing.expectEqualStrings(a.name, b.name);
                try testing.expectEqualStrings(a.signature, b.signature);
                try testing.expectEqual(a.first, b.first);
                try testing.expectEqual(a.last, b.last);
            }
        },
        .json_value, .jsonl_values => {},
    }
}

fn expect_same_result(want: ReadResult, got: ReadResult) !void {
    try testing.expectEqualStrings(want.text, got.text);
    try testing.expectEqual(want.mode, got.mode);
    try testing.expectEqual(want.truncated, got.truncated);
    try testing.expectEqual(want.entries.len, got.entries.len);
    for (want.entries, got.entries) |a, b| {
        try testing.expectEqualStrings(a.path, b.path);
        try testing.expectEqual(a.first, b.first);
        try testing.expectEqual(a.last, b.last);
        try testing.expectEqual(a.total, b.total);
        try testing.expectEqual(a.truncated, b.truncated);
        try expect_same_payload(a.payload, b.payload);
    }
}

fn expect_window_matches(arena: Allocator, bytes: []const u8, want: LineWant) !void {
    const full = try line_finder.split_lines(arena, bytes);
    const loaded = try split_loaded(arena, "f.txt", bytes, want);
    try testing.expectEqual(full.len, loaded.total);
    if (want == .all) try testing.expect(loaded.is_whole());
    const window = want_window(want, loaded.total);
    if (window.first == 0 or window.last < window.first) {
        try testing.expectEqual(0, loaded.lines.len);
        return;
    }
    try testing.expectEqual(window.last - window.first + 1, loaded.lines.len);
    try testing.expectEqual(window.first - 1, loaded.base);
    for (loaded.lines, full[window.first - 1 .. window.last]) |got, line| {
        try testing.expectEqualStrings(line, got);
    }
}

test "unified_read: windowed line load matches the full split" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixed = [_][]const u8{
        "",       "\n",         "\r\n",          "a",           "a\n", "a\r\nb\r\n",
        "a\nb",   "\n\n\n",     "\r\n\r\nx\r\n", "x\n\ny\r\nz", "\r",  "a\r\r\n",
        "a\n\rb", "one\ntwo\n",
    };
    var random_bufs: [200][48]u8 = undefined;
    var inputs: [fixed.len + random_bufs.len][]const u8 = undefined;
    @memcpy(inputs[0..fixed.len], &fixed);
    var prng: std.Random.DefaultPrng = .init(0x5eed_1008);
    const alphabet = "ab\r\n\n";
    for (&random_bufs, inputs[fixed.len..]) |*buf, *input| {
        const len = prng.random().uintAtMost(usize, buf.len);
        for (buf[0..len]) |*byte| {
            byte.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        }
        input.* = buf[0..len];
    }
    for (inputs) |bytes| {
        _ = arena_state.reset(.retain_capacity);
        const total = count_file_lines(bytes);
        try expect_window_matches(arena, bytes, .all);
        try expect_window_matches(arena, bytes, .count);
        for (0..total + 3) |n| {
            const n_u32: u32 = @intCast(n);
            try expect_window_matches(arena, bytes, .{ .tail = n_u32 });
            try expect_window_matches(arena, bytes, .{
                .span = .{ .first = n_u32, .count = std.math.maxInt(u32) },
            });
            for (0..total + 3) |count| {
                try expect_window_matches(arena, bytes, .{
                    .span = .{ .first = n_u32, .count = @intCast(count) },
                });
            }
        }
    }
}

test "unified_read: windowed modes render the same bytes as a full split" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();
    const sources = [_][]const u8{
        "const a = 1;\r\n\r\npub fn f() void {}\r\n// tail\r\nlast",
        "fn g() void {}\nconst b = 2;\n\n",
        "",
        "x\n",
    };
    const head: []const LineRange = &.{.{ .first = 1, .last = 2 }};
    const spread: []const LineRange = &.{ .{ .first = 3, .last = 3 }, .{ .first = 1, .last = 1 } };
    const past: []const LineRange = &.{ .{ .first = 2, .last = 4 }, .{ .first = 6, .last = 9 } };
    const gone: []const LineRange = &.{.{ .first = 9, .last = 12 }};
    const reqs = [_]ReadRequest{
        .{ .path = "f.zig" },
        .{ .path = "f.zig", .offset = 2, .limit = 2 },
        .{ .path = "f.zig", .offset = 5, .limit = 100 },
        .{ .path = "f.zig", .offset = 9 },
        .{ .path = "f.zig", .lines = true },
        .{ .path = "f.zig", .lines = true, .offset = 3, .limit = 1 },
        .{ .path = "f.zig", .ranges = head },
        .{ .path = "f.zig", .ranges = spread },
        .{ .path = "f.zig", .ranges = past },
        .{ .path = "f.zig", .ranges = gone },
        .{ .path = "f.zig", .tail = 1 },
        .{ .path = "f.zig", .tail = 3 },
        .{ .path = "f.zig", .tail = 100 },
        .{ .path = "f.zig", .whole = true },
        .{ .path = "f.zig", .outline = true },
    };
    var compared: u32 = 0;
    for (sources) |bytes| {
        for (reqs) |req| {
            const mode = try req.resolve_mode();
            for ([_]usize{ 1 << 20, 200, 40 }) |budget| {
                const whole = try split_loaded(arena, "f.zig", bytes, .all);
                const window = try split_loaded(arena, "f.zig", bytes, line_want(mode, req));
                const want = try run_mode(arena, &c, whole, mode, req, budget, budget);
                const got = try run_mode(arena, &c, window, mode, req, budget, budget);
                try expect_same_result(want, got);
                compared += 1;
            }
        }
    }
    try testing.expectEqual(sources.len * reqs.len * 3, compared);
    const json_bytes = "{\"a\": [1, 2]}\r\n";
    const json_req: ReadRequest = .{ .path = "f.json", .json = true };
    const json_mode = try json_req.resolve_mode();
    const json_whole = try split_loaded(arena, "f.json", json_bytes, .all);
    const json_want = line_want(json_mode, json_req);
    const json_window = try split_loaded(arena, "f.json", json_bytes, json_want);
    try testing.expectEqual(0, json_window.lines.len);
    try expect_same_result(
        try run_mode(arena, &c, json_whole, json_mode, json_req, 1 << 20, 1 << 20),
        try run_mode(arena, &c, json_window, json_mode, json_req, 1 << 20, 1 << 20),
    );
}

const BatchOutcome = struct {
    result: ?ReadResult,
    err: ?ReadError,
    detail_valid: bool,
    target: []const u8,
    detail: []const u8,
};

fn batch_outcome(
    arena: Allocator,
    c: *const ReadContext,
    root_dir: Io.Dir,
    req: ReadRequest,
    budget: usize,
    load: BatchLoad,
) Allocator.Error!BatchOutcome {
    last_error_detail.clear();
    const result = run_batch(arena, c, root_dir, req, budget, load);
    const detail = &last_error_detail;
    return .{
        .result = result catch null,
        .err = if (result) |_| null else |err| err,
        .detail_valid = detail.valid,
        .target = try arena.dupe(u8, detail.target_buf[0..detail.target_len]),
        .detail = try arena.dupe(u8, detail.detail_buf[0..detail.detail_len]),
    };
}

fn expect_same_batch(
    arena: Allocator,
    c: *const ReadContext,
    root_dir: Io.Dir,
    req: ReadRequest,
    budget: usize,
) !?ReadError {
    const serial = try batch_outcome(arena, c, root_dir, req, budget, .serial);
    const parallel = try batch_outcome(arena, c, root_dir, req, budget, .parallel);
    try testing.expectEqual(serial.err, parallel.err);
    try testing.expectEqual(serial.detail_valid, parallel.detail_valid);
    if (serial.detail_valid) {
        try testing.expectEqualStrings(serial.target, parallel.target);
        try testing.expectEqualStrings(serial.detail, parallel.detail);
    }
    if (serial.result) |want| try expect_same_result(want, parallel.result.?);
    return serial.err;
}

test "unified_read: parallel batch matches the serial batch" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write_ws("a.txt", "one\r\ntwo\r\nthree\r\n");
    try fx.write_ws("b.txt", "");
    try fx.write_ws("c.txt", "no end\nline");
    try fx.write_ws("d.zig", "const a = 1;\npub fn f() void {}\n\nfn g() void {}\n");
    try fx.write_ws("bin.dat", "ab\x00cd");
    var many_bufs: [9][16]u8 = undefined;
    var many: [9][]const u8 = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..30) |i| try body.print(testing.allocator, "row {d} of the file\n", .{i});
    for (&many_bufs, &many, 0..) |*buf, *name, i| {
        name.* = try std.fmt.bufPrint(buf, "m{d}.txt", .{i});
        try fx.write_ws(name.*, body.items);
    }
    const good = [_][]const u8{ "a.txt", "b.txt", "c.txt", "d.zig" } ++ many;
    const missing_mid = [_][]const u8{
        "a.txt", "b.txt", "c.txt", "d.zig", "m0.txt", "m1.txt", "nope.txt", "m2.txt",
    };
    const missing_last = [_][]const u8{
        "a.txt", "m0.txt", "m1.txt", "m2.txt", "m3.txt", "m4.txt", "nope.txt",
    };
    const binary = [_][]const u8{ "a.txt", "b.txt", "bin.dat", "c.txt", "d.zig" };
    const folder = [_][]const u8{ "a.txt", "b.txt", "c.txt", ".", "d.zig" };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_dir = try Io.Dir.openDirAbsolute(testing.io, fx.root_path, .{});
    defer root_dir.close(testing.io);
    var c = fx.ctx();
    c.file_lease = file_cache.Lease.acquire(testing.io);
    defer c.file_lease.release(testing.io);

    const ranges: []const LineRange = &.{.{ .first = 2, .last = 4 }};
    const shapes = [_]ReadRequest{
        .{ .paths = &good },
        .{ .paths = &good, .ranges = ranges },
        .{ .paths = &good, .tail = 3 },
        .{ .paths = &good, .offset = 5, .limit = 3 },
        .{ .paths = &good, .outline = true },
    };
    // The lease makes the second round read from the file cache.
    for (0..2) |_| {
        for (shapes) |req| {
            for ([_]usize{ 1 << 20, 2000, 300 }) |budget| {
                const err = try expect_same_batch(arena, &c, root_dir, req, budget);
                try testing.expectEqual(null, err);
            }
        }
    }
    const mid: ReadRequest = .{ .paths = &missing_mid };
    const mid_err = try expect_same_batch(arena, &c, root_dir, mid, 1 << 20);
    try testing.expectEqual(@as(?ReadError, error.MissingFile), mid_err);
    const last: ReadRequest = .{ .paths = &missing_last };
    const last_err = try expect_same_batch(arena, &c, root_dir, last, 1 << 20);
    try testing.expectEqual(@as(?ReadError, error.MissingFile), last_err);
    // The budget stops the batch before the missing file, so neither load reports it.
    try testing.expectEqual(null, try expect_same_batch(arena, &c, root_dir, last, 300));
    const bin: ReadRequest = .{ .paths = &binary };
    const bin_err = try expect_same_batch(arena, &c, root_dir, bin, 1 << 20);
    try testing.expectEqual(@as(?ReadError, error.BinaryFile), bin_err);
    const dir: ReadRequest = .{ .paths = &folder };
    const dir_err = try expect_same_batch(arena, &c, root_dir, dir, 1 << 20);
    try testing.expectEqual(@as(?ReadError, error.IsDir), dir_err);
}

test "unified_read: valid 0-hit qid returns empty batch instead of MissingTarget" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var handles = query_session.VirtualHandleStore.init(testing.allocator);
    defer handles.deinit();
    _ = try handles.save_with_id(
        "q0-empty",
        .repo,
        "{}",
        "zero hits",
        "{}",
        0,
        0,
        0,
        false,
        &.{},
    );

    const ctx: ReadContext = .{
        .io = io,
        .root_path = root_path,
        .handles = &handles,
    };
    const res = try execute(arena, &ctx, .{ .qid = "q0-empty" });
    try testing.expectEqual(ReadMode.batch, res.mode);
    try testing.expectEqual(@as(usize, 0), res.entries.len);
    try testing.expect(!res.truncated);
}
