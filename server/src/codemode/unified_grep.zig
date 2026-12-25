//! Unified composable native Zig `grep{}` engine: content search, file finding and listing.
//! Runs entirely in-process (zero subprocess spawning): prefers in-process `libfff_c` via
//! `Searcher` when indexed, and falls back to a native Zig directory walk
//! with `search/ignore.zig` rules, `regex/regex.zig`, and `line_finder.zig` / `read_defs.zig`
//! enclosing symbol enrichment.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const confine = @import("../search/confine.zig");
const Ignore = @import("../search/ignore.zig");
const Searcher = @import("../search/backends.zig");
const Stop = @import("../search/stop.zig");
const fff = @import("../search/fff.zig");
const glob_util = @import("../platform/glob.zig");
const regex = @import("../regex/regex.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const repo_query = @import("../scout/repo_query.zig");
const file_query = @import("../scout/file_query.zig");
const harness_files = @import("../harness/files.zig");
const missing_path = @import("../harness/missing.zig");
const read_defs = @import("../harness/read_defs.zig");
const hit_role = @import("../harness/hit_role.zig");
const model_text = @import("../harness/model_text.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const TestBlocks = @import("../syntax/test_blocks.zig");
const FileStamp = @import("../scout/tree.zig").FileStamp;
const universal = @import("../syntax/universal.zig");
const ts = @import("../syntax/ts.zig");
const context_budget = @import("context_budget.zig");
const surface = @import("surface.zig");
const GREP_FIELDS_TEXT = @import("tool_fields.zig").GREP_FIELDS_TEXT;
const file_helpers = @import("file_helpers.zig");
const huge_file = @import("huge_file.zig");
const unified_edit = @import("unified_edit.zig");
const SyntaxKind = file_helpers.Kind;
const TreeClassifier = unified_edit.TreeClassifier;
const query_session = @import("../runner/query_session.zig");

/// Maximum results returned in a single explicit-limit unified `grep{}` call.
pub const MAX_RESULTS_CAP: u32 = 2000;
/// Default Lua `.rows` working-set cap when `limit`/`max` is omitted (`.text` stays bounded to
/// `context_budget.query_default_rows` and `query_inline_bytes`).
pub const LUA_DEFAULT_ROWS: u32 = 4096;
/// The longest JSON text of the rows that a scan gives to a script.
pub const DETAILS_MAX_MIB: u32 = 64;
/// Maximum rows that one scan holds for the steps of a script or for `:all()`. A `tally` holds no
/// rows and has no such limit.
pub const AGG_SCAN_CAP: u32 = 50_000;
/// Files that a `tally` searches before it counts and drops their rows.
const TALLY_BATCH_FILES: usize = 256;
/// Most groups and distinct values that one `tally` holds together.
const TALLY_VALUES_MAX: u32 = 1 << 20;
/// Maximum `exclude` glob patterns in one request.
pub const EXCLUDE_MAX: usize = 32;
/// The matches of one run of the regex engine; a text with more takes more runs.
const REGEX_PASS_MATCHES: usize = 512;
/// Default max rows in `.content` / `.count` modes when `max` is omitted.
pub const DEFAULT_MAX_CONTENT: u32 = 100;
/// Default max rows in `.files` mode when `max` is omitted.
pub const DEFAULT_MAX_FILES: u32 = 250;
/// Maximum context lines before/after each content hit.
pub const CONTEXT_MAX: u32 = 20;
/// Maximum patterns in a single `grep{patterns={...}}` call.
pub const PATTERNS_MAX: usize = 256;
/// Maximum paths in a single `grep{paths={...}}` call.
pub const PATHS_MAX: usize = 16_384;
/// Maximum file size that a content grep takes whole; `HugeScan` searches a larger one.
pub const FILE_BYTES_MAX: usize = huge_file.NORMAL_BYTES_MAX;
/// A file over this size never leaves a search on the word of the fff index alone: the library
/// leaves large files out of its own grep.
const FFF_FILE_BYTES_MAX: usize = 4 << 20;
/// A longer line is not kept in a row: the row holds an excerpt around the match.
const ROW_LINE_BYTES_MAX: usize = 64 << 10;
/// Most text that the rows of the huge files of one search hold together.
const HUGE_ROW_BYTES_MAX: usize = 8 << 20;
/// Most bytes read before and after a match in a huge file for its context lines.
const HUGE_CONTEXT_BYTES: usize = 64 << 10;
/// Maximum bytes probed for binary NUL detection.
pub const BINARY_PROBE_BYTES: usize = 8192;
/// Bytes a search of a binary or large file holds at a time.
const BINARY_WINDOW_BYTES: usize = 1 << 20;
/// Bytes that the next window searches again of a run longer than a window: a match that starts
/// there and ends past the window.
const BINARY_CARRY_BYTES: usize = BINARY_WINDOW_BYTES / 16;
/// Bytes before and after a match that can decide it (`\b`, a lookbehind, a lookahead) when a
/// run is searched in parts.
const BINARY_CONTEXT_BYTES: usize = 4096;
/// The smallest part of a run that one pass of the matcher reads.
const BINARY_PART_BYTES_MIN: usize = 16 << 10;
/// Most matches of one pass over a run; the next pass goes on after them. With every capture
/// group they stay under `regex.INTS_MAX`.
const BINARY_PASS_MATCHES: usize = 512;
comptime {
    assert(BINARY_PASS_MATCHES * 2 * 33 <= regex.INTS_MAX);
    assert(BINARY_PART_BYTES_MIN > 2 * BINARY_CONTEXT_BYTES);
}
/// Most bytes of one match in a binary or large file that a row holds.
const BINARY_MATCH_BYTES_MAX: usize = 4096;
/// Maximum directories visited during a single walk.
pub const WALK_DIRS_MAX: u32 = 131_072;
/// Maximum candidate files visited during a single walk.
pub const WALK_FILES_MAX: u32 = 500_000;
/// Default rendered text byte budget when no `ContextBudget` is active.
pub const DEFAULT_OUTPUT_BYTES: usize = 16 * 1024;
/// Maximum snippet bytes rendered per matching line.
pub const LINE_PREVIEW_BYTES_MAX: usize = 240;
/// Maximum entries requested from in-process `libfff_c` file search.
const FFF_FILES_FETCH_MAX: u32 = 4096;
/// Default deadline for in-process `libfff_c` queries (ms).
const FFF_DEADLINE_MS: u64 = 5_000;
/// Most files of fff's index listed for one content prefilter: a larger index narrows nothing.
const FFF_PREFILTER_INDEX_MAX: u32 = 50_000;
/// Most matched files (one hit a file) of one fff content prefilter: more narrows nothing.
const FFF_PREFILTER_HITS_MAX: u32 = 50_000;
/// Shortest required literal worth an fff prefilter: shorter ones are in nearly every file.
const FFF_PREFILTER_LITERAL_MIN: usize = 2;
/// Seconds a file's mtime must lie in the past before fff's content of it may drop it: a write
/// in the second fff read the file would keep the same mtime second as fff's copy.
const FFF_SETTLE_S: i64 = 2;
/// Minimum candidate files before splitting content/count scans across concurrent workers.
const PARALLEL_FILES_MIN: usize = 16;
/// Maximum concurrent worker tasks per `grep{}` scan.
const PARALLEL_WORKERS_MAX: usize = 8;
pub const GrepMode = enum {
    content,
    files,
    count,

    /// Parses a closed `GrepMode` from text, rejecting unknown values.
    pub fn parse(raw: []const u8) error{InvalidEnum}!GrepMode {
        return std.meta.stringToEnum(GrepMode, raw) orelse error.InvalidEnum;
    }
};

/// Closed case-sensitivity mode enum for content matching.
pub const CaseMode = enum {
    sensitive,
    insensitive,
    smart,

    /// Parses a closed `CaseMode` from text, rejecting unknown values.
    pub fn parse(raw: []const u8) error{InvalidEnum}!CaseMode {
        return std.meta.stringToEnum(CaseMode, raw) orelse error.InvalidEnum;
    }
};

/// The fields of a grep{} request in the order an error lists them: the names of `RequestField`
/// without the call options.
pub const REQUEST_FIELDS = surface.GREP_REQUEST_FIELDS;

comptime {
    for (REQUEST_FIELDS) |name| assert(@hasField(RequestField, name));
    // RequestField adds `literal` (alias for `regex=false`) plus call options `expect`/`always`.
    assert(REQUEST_FIELDS.len + 3 == @typeInfo(RequestField).@"enum".field_names.len);
}

const RequestField = enum {
    pattern,
    patterns,
    path,
    paths,
    glob,
    ext,
    regex,
    literal,
    case,
    icase,
    count,
    depth,
    max,
    limit,
    context,
    lines,
    extract,
    multiline,
    kinds,
    binary,
    huge,
    exclude,
    expect,
    always,
};

/// Bitmask of syntax kinds accepted when `kinds={...}` is specified on `grep{}`.
pub const KindMask = struct {
    code: bool = true,
    comment: bool = true,
    string: bool = true,

    pub fn is_all(self: KindMask) bool {
        return self.code and self.comment and self.string;
    }

    pub fn allows(self: KindMask, k: SyntaxKind) bool {
        return switch (k) {
            .code => self.code,
            .comment => self.comment,
            .string => self.string,
        };
    }
};

/// Inclusive 1-based line range filter (`lines={first, last}`).
pub const LineRange = struct {
    first: u32,
    last: u32,

    pub fn contains(self: LineRange, line_num: u32) bool {
        return line_num >= self.first and line_num <= self.last;
    }
};
/// Typed error set for unified `grep{}` execution and request parsing.
pub const GrepError = Allocator.Error || error{
    InvalidRequest,
    InvalidEnum,
    InvalidRegex,
    MissingPath,
    Canceled,
    Timeout,
    IoError,
    /// The path is a binary file, which the search leaves out.
    SkippedFile,
    /// The pattern needs too much work even on the smallest part of a long run of text.
    RegexTooLarge,
    /// The pattern is over a limit of the regex engine, so it cannot be compiled.
    PatternTooLarge,
};

/// Typed request for unified `grep{}` (content search, file finding and listing).
pub const GrepRequest = struct {
    pattern: ?[]const u8 = null,
    patterns: []const []const u8 = &.{},
    path: []const u8 = "",
    paths: []const []const u8 = &.{},
    glob: ?[]const u8 = null,
    ext: ?[]const u8 = null,
    regex: bool = true,
    /// True when the caller explicitly requested regex/literal mode (or constructed in Zig).
    /// When false, an invalid regex falls back to literal search with a one-line note.
    regex_explicit: bool = true,
    case: CaseMode = .smart,
    count: bool = false,
    depth: ?u32 = null,
    max: ?u32 = null,
    context: u32 = 0,
    lines: ?LineRange = null,
    extract: bool = false,
    multiline: ?bool = null,
    kinds: KindMask = .{},
    /// Also search binary files, one excerpt for each match.
    binary: bool = false,
    /// Also search text files over FILE_BYTES_MAX, a window at a time.
    huge: bool = false,
    exclude: []const []const u8 = &.{},
    /// Optional internal cap override (used by `group`/`agg`/Lua working set to scan past `MAX_RESULTS_CAP`).
    scan_max: ?u32 = null,
    /// Optional `.text` display row cap (keeps model-visible `.text` lean while `.rows` holds full Lua data).
    text_max_rows: ?u32 = null,
    /// Count the rows of a `.content` search in groups and return no rows.
    tally: ?TallySpec = null,
    /// Resolves the closed `GrepMode` from the request fields.
    pub fn resolve_mode(self: GrepRequest) GrepMode {
        if (self.patterns.len > 0) return if (self.count) .count else .content;
        const pat = self.pattern orelse return .files;
        if (pat.len == 0) return .files;
        return if (self.count) .count else .content;
    }
};

/// Runtime context for executing a unified `grep{}` call.
pub const GrepContext = struct {
    io: Io,
    root_path: []const u8,
    searcher: ?*Searcher = null,
    finder: ?Finder = null,
    stop: ?*const std.atomic.Value(bool) = null,
    deadline_ms: ?i64 = null,
    max_output_bytes: ?usize = null,
    /// Backing GPA for per-file scratch arenas and regex VM allocations (falls back to `arena`).
    scratch_gpa: ?Allocator = null,
    /// Per-file read check (policy rules, `.env*`, the sandbox hide list, the home secret
    /// floor); null: every candidate is read (policy and sandbox both off).
    allows_read: ?ReadGate = null,
    /// Set by `execute` for its own scans.
    skips: ?*SkipLog = null,
    /// Takes the state of each file at its read; null: no caller compares it later.
    stamps: ?*StampLog = null,
    walk_dirs_max: u32 = WALK_DIRS_MAX,
    walk_files_max: u32 = WALK_FILES_MAX,
};

/// The read check of one absolute candidate path; false skips the file.
pub const ReadGate = struct {
    context: *const anyopaque,
    allows_fn: *const fn (
        context: *const anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!bool,

    pub fn allows(gate: ReadGate, arena: Allocator, path: []const u8) Allocator.Error!bool {
        return gate.allows_fn(gate.context, arena, path);
    }
};

/// Why a content search left out a file that it may read.
pub const SkipReason = enum {
    binary,
    too_large,
    /// The file could not be read to its end.
    unreadable,

    pub fn label(reason: SkipReason) []const u8 {
        comptime assert(FILE_BYTES_MAX == 8 << 20);
        return switch (reason) {
            .binary => "binary",
            .too_large => "over 8 MiB",
            .unreadable => "unreadable",
        };
    }
};

/// The number of files a content search left out, for each reason.
pub const SkipCounts = struct {
    binary: u32 = 0,
    too_large: u32 = 0,
    unreadable: u32 = 0,
    /// The largest of the `too_large` files, the largest first.
    largest: []const LargeFile = &.{},
    /// The huge files that the call did search, the largest first.
    searched: []const LargeFile = &.{},

    pub const LargeFile = struct { path: []const u8, bytes: u64 };
    const LARGEST_MAX: usize = 3;

    pub fn total(counts: SkipCounts) u32 {
        return counts.binary + counts.too_large + counts.unreadable;
    }
};

/// The state of each file at its read in one call. The scan workers add to it at the same time.
/// It holds only files of a language with a test form: `test_block` of the others needs no read.
pub const StampLog = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    files: std.hash_map.String(FileStamp) = .empty,
    /// Each read takes the state again after the text: a file that changed between has no stamp.
    checks_after: bool = false,

    pub fn deinit(log: *StampLog) void {
        log.files.deinit(log.gpa);
    }

    /// `path` must live as long as the log. The first read of a file counts.
    fn add(log: *StampLog, io: Io, path: []const u8, st: Io.File.Stat) Allocator.Error!void {
        if (!has_test_form(path)) return;
        log.mutex.lockUncancelable(io);
        defer log.mutex.unlock(io);
        const entry = try log.files.getOrPut(log.gpa, path);
        if (!entry.found_existing) entry.value_ptr.* = stamp_of(st);
    }

    /// `st` is the state of the file after its text was read; null: it is not known.
    fn check_after(log: *StampLog, io: Io, path: []const u8, st: ?Io.File.Stat) void {
        log.mutex.lockUncancelable(io);
        defer log.mutex.unlock(io);
        const before = log.files.get(path) orelse return;
        if (st) |after| if (std.meta.eql(before, stamp_of(after))) return;
        _ = log.files.remove(path);
    }

    fn stamp_of(st: Io.File.Stat) FileStamp {
        return .{
            .size = st.size,
            .mtime = st.mtime.nanoseconds,
            .ctime = st.ctime.nanoseconds,
            .inode = st.inode,
        };
    }
};

/// A file with rows in one grep{} result: the count of its rows and its stamp at the search.
pub const RowFile = struct { rows: u32 = 0, stamp: ?FileStamp = null };
pub const RowFiles = std.array_hash_map.String(RowFile);

/// The files one call left out, each once. The scan workers add to it at the same time. Only
/// candidates that passed `allows_read` come here, so it names no denied file.
const SkipLog = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    files: std.hash_map.String(LeftOut) = .empty,
    /// The files with a text that needs more regex work than a run may do: their matches are not
    /// known, so the call fails and names them.
    over_limit: std.hash_map.String(void) = .empty,

    const LeftOut = struct { reason: SkipReason, bytes: u64 };

    fn deinit(log: *SkipLog) void {
        log.over_limit.deinit(log.gpa);
        log.files.deinit(log.gpa);
    }

    /// `path` must live as long as the log.
    fn add(log: *SkipLog, io: Io, path: []const u8, file: LeftOut) Allocator.Error!void {
        log.mutex.lockUncancelable(io);
        defer log.mutex.unlock(io);
        try log.files.put(log.gpa, path, file);
    }

    fn add_over_limit(log: *SkipLog, io: Io, path: []const u8) Allocator.Error!void {
        log.mutex.lockUncancelable(io);
        defer log.mutex.unlock(io);
        try log.over_limit.put(log.gpa, path, {});
    }

    /// The first path in `over_limit`, with the count of the others; null when it is empty.
    fn over_limit_text(log: *const SkipLog, arena: Allocator) Allocator.Error!?[]const u8 {
        var paths = log.over_limit.keyIterator();
        var first = (paths.next() orelse return null).*;
        while (paths.next()) |path| {
            if (path_less({}, path.*, first)) first = path.*;
        }
        const others = log.over_limit.count() - 1;
        if (others == 0) return first;
        return try arena.print("{s} and {d} more files", .{ first, others });
    }

    /// The files that stay without a search after `add_left_out`.
    fn counts(log: *const SkipLog, arena: Allocator, req: GrepRequest) Allocator.Error!SkipCounts {
        var out: SkipCounts = .{};
        var large: std.ArrayList(SkipCounts.LargeFile) = .empty;
        var searched: std.ArrayList(SkipCounts.LargeFile) = .empty;
        var files = log.files.iterator();
        while (files.next()) |entry| {
            const file = entry.value_ptr.*;
            if (searches_left_out(req, entry.key_ptr.*, file.reason)) {
                if (file.reason == .too_large) {
                    try searched.append(arena, .{ .path = entry.key_ptr.*, .bytes = file.bytes });
                }
                continue;
            }
            switch (file.reason) {
                .binary => out.binary += 1,
                .too_large => {
                    out.too_large += 1;
                    try large.append(arena, .{ .path = entry.key_ptr.*, .bytes = file.bytes });
                },
                .unreadable => out.unreadable += 1,
            }
        }
        std.mem.sortUnstable(SkipCounts.LargeFile, large.items, {}, larger);
        out.largest = large.items[0..@min(large.items.len, SkipCounts.LARGEST_MAX)];
        std.mem.sortUnstable(SkipCounts.LargeFile, searched.items, {}, larger);
        out.searched = searched.items;
        return out;
    }

    fn larger(_: void, a: SkipCounts.LargeFile, b: SkipCounts.LargeFile) bool {
        if (a.bytes != b.bytes) return a.bytes > b.bytes;
        return path_less({}, a.path, b.path);
    }

    /// The left out files that `req` asks for, in path order.
    fn wanted_paths(
        log: *const SkipLog,
        arena: Allocator,
        req: GrepRequest,
    ) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var files = log.files.iterator();
        while (files.next()) |entry| {
            const path = entry.key_ptr.*;
            if (!searches_left_out(req, path, entry.value_ptr.reason)) continue;
            try out.append(arena, path);
        }
        std.mem.sortUnstable([]const u8, out.items, {}, path_less);
        return out.items;
    }

    fn path_less(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }
};

/// Whether `req` asks for the search of a file that the text scan left out: `binary` and `huge`
/// ask for each file of their kind, and a huge file that the caller names needs no flag.
fn searches_left_out(req: GrepRequest, path: []const u8, reason: SkipReason) bool {
    return switch (reason) {
        .binary => req.binary,
        .too_large => req.huge or is_named(req, path),
        .unreadable => false,
    };
}

fn is_named(req: GrepRequest, path: []const u8) bool {
    if (std.mem.eql(u8, normalize_base_path(req.path), path)) return true;
    for (req.paths) |named| {
        if (std.mem.eql(u8, normalize_base_path(named), path)) return true;
    }
    return false;
}

/// The candidates `ctx.allows_read` admits; all of them when it is null.
fn filter_readable(
    arena: Allocator,
    ctx: *const GrepContext,
    candidates: []const CandidateFile,
) GrepError![]const CandidateFile {
    const gate = ctx.allows_read orelse return candidates;
    var kept: std.ArrayList(CandidateFile) = try .initCapacity(arena, candidates.len);
    for (candidates) |cand| {
        try check_limits(ctx);
        const abs = if (std.fs.path.isAbsolute(cand.rel_path))
            cand.rel_path
        else
            try std.fs.path.join(arena, &.{ ctx.root_path, cand.rel_path });
        if (try gate.allows(arena, abs)) kept.appendAssumeCapacity(cand);
    }
    return kept.items;
}

/// Context line attached before or after a content match.
pub const ContextLine = struct {
    line: u32,
    text: []const u8,
};

/// One content match row with enclosing symbol and kind metadata.
pub const ContentRow = struct {
    path: []const u8,
    line: u32,
    end_line: u32 = 0,
    col: u32,
    text: []const u8,
    match: []const u8 = "",
    captures: []const ?[]const u8 = &.{},
    /// The pattern of the match, an index into `GrepResult.names`.
    pattern_index: u32 = 0,
    symbol: ?[]const u8 = null,
    enclosing_type: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    /// The tag of the whole line when `text` is an excerpt of it.
    tag: ?[2]u8 = null,
    /// How the match uses the pattern's word: a definition, a call, a use, and so on.
    role: hit_role.Role,
    before: []const ContextLine = &.{},
    after: []const ContextLine = &.{},
    /// The text fields of a row under the names a script reads. `role` and `enclosing` are the
    /// columns of the printed row `{line,role,enclosing,text}` (docs/architecture/model-text.md),
    /// so a script reads a row by the names it sees; `symbol` and `kind` keep their meaning.
    pub const Field = enum { symbol, kind, role, enclosing, enclosing_type };

    /// The text of `field`; null for `symbol` and `kind` when no definition encloses the hit.
    /// `enclosing` is `symbol` or "", as the printed column.
    pub fn field_text(row: ContentRow, field: Field) ?[]const u8 {
        return switch (field) {
            .symbol => row.symbol,
            .kind => row.kind,
            .role => @tagName(row.role),
            .enclosing => row.symbol orelse "",
            .enclosing_type => row.enclosing_type orelse "",
        };
    }
};

/// One matched file row in `.files` mode (file finding and listing).
pub const FileRow = struct {
    path: []const u8,
    size: u64,
    ext: []const u8,
};

/// One per-file hit count row in `.count` mode.
pub const CountRow = struct {
    path: []const u8,
    count: u32,
};

/// Mode-tagged rows returned by unified `grep{}`.
pub const Rows = union(GrepMode) {
    content: []const ContentRow,
    files: []const FileRow,
    count: []const CountRow,

    /// Returns the number of rows in the active variant.
    pub fn len(self: Rows) usize {
        return switch (self) {
            .content => |items| items.len,
            .files => |items| items.len,
            .count => |items| items.len,
        };
    }
};

/// The columns that a content row has without a named group.
const RowColumn = enum {
    path,
    dir,
    line,
    end_line,
    test_block,
    col,
    text,
    match,
    captures,
    cap1,
    cap2,
    cap3,
    cap4,
    cap5,
    cap6,
    cap7,
    cap8,
    cap9,
    symbol,
    kind,
    role,
    enclosing,
    enclosing_type,
    before,
    after,
};

/// The named groups of one pattern; a row has a column for each.
pub const PatternNames = struct {
    by_group: regex.GroupNames = @splat(null),
    has_named: bool = false,

    /// Refuses a group with the name of a row column: the row cannot keep both values.
    fn of(
        gpa: Allocator,
        pattern: []const u8,
        is_regex: bool,
        ignore_case: bool,
    ) GrepError!PatternNames {
        if (!is_regex) return .{};
        const flags: []const u8 = if (ignore_case) "i" else "";
        const found = regex.extract_group_names(gpa, pattern, flags, .{
            .hash_comments = false,
        }) catch return .{};
        for (found.names) |group| {
            const name = group orelse continue;
            if (std.meta.stringToEnum(RowColumn, name)) |column| {
                return fail_invalid(.{ .group_is_column = column });
            }
        }
        return .{ .by_group = found.names, .has_named = found.has_named };
    }
};

/// One pattern's slice inside a multi-pattern `grep{patterns={...}}` result.
pub const PatternGroup = struct {
    pattern: []const u8,
    rows: Rows,
    unique_paths: []const []const u8,
    total: u32,
    truncated: bool,
    text: []const u8,
};

/// Structured result of a unified `grep{}` call.
pub const GrepResult = struct {
    mode: GrepMode,
    rows: Rows,
    unique_paths: []const []const u8,
    total: u32,
    truncated: bool,
    /// True only when `.rows` dropped matches (`rows.len() < total`), distinct from `.text` display clipping.
    rows_truncated: bool = false,
    text: []const u8,
    groups: []const PatternGroup = &.{},
    /// The named groups of each pattern.
    names: []const PatternNames = &.{.{}},
    /// The groups of the `tally` of the request, in the order of the first match of each.
    /// `truncated` says that a limit left some matches out of them.
    tally: []const TallyGroup = &.{},
    /// The files with no search: they may hold matches.
    skipped: SkipCounts = .{},
    unentered: Unentered = .{},
    /// Registers `unique_paths` and summary text into `VirtualHandleStore` as `qid`.
    pub fn register_handle(
        self: *const GrepResult,
        store: *query_session.VirtualHandleStore,
        qid: []const u8,
        spec_json: []const u8,
    ) Allocator.Error![]const u8 {
        const returned: u32 = @intCast(@min(self.rows.len(), std.math.maxInt(u32)));
        return store.save_with_id(
            qid,
            .repo,
            spec_json,
            self.text,
            "{}",
            0,
            returned,
            returned,
            self.truncated,
            self.unique_paths,
        );
    }
};

/// Expected JSON value type for a `grep{}` request field.
const ValueKind = enum {
    string,
    array,
    boolean,
    integer,

    fn label(self: ValueKind) []const u8 {
        return switch (self) {
            .string => "a string",
            .array => "an array of non-empty strings",
            .boolean => "a boolean",
            .integer => "an integer",
        };
    }
};

/// Closed description of why a `grep{}` request failed validation (`error.InvalidRequest`).
const InvalidRequestDetail = union(enum) {
    invalid_json,
    not_object,
    unknown_field: []const u8,
    wrong_type: struct { field: RequestField, expected: ValueKind },
    empty_array: RequestField,
    empty_string: RequestField,
    too_many_items: struct { field: RequestField, max: usize, got: usize },
    invalid_array_item: struct { field: RequestField, index: usize },
    out_of_range: struct { field: RequestField, min: u32, max: u32, got: i64 },
    mutually_exclusive: struct { a: RequestField, b: RequestField },
    count_without_pattern,
    invalid_lines,
    group_is_column: RowColumn,
    /// The field needs the whole text of a file that is searched a window at a time.
    needs_whole_file: struct { field: RequestField, path: []const u8 },
    fn format(self: InvalidRequestDetail, buf: []u8) []const u8 {
        return switch (self) {
            .invalid_json => "malformed JSON",
            .not_object => "request must be a JSON object",
            .unknown_field => |name| std.fmt.bufPrint(
                buf,
                "unknown field '{s}'",
                .{name},
            ) catch "unknown field",
            .wrong_type => |wt| std.fmt.bufPrint(
                buf,
                "{s} must be {s}",
                .{ @tagName(wt.field), wt.expected.label() },
            ) catch "invalid field type",
            .empty_array => |field| std.fmt.bufPrint(
                buf,
                "{s} must not be empty",
                .{@tagName(field)},
            ) catch "empty array field",
            .empty_string => |field| std.fmt.bufPrint(
                buf,
                "{s} must not be empty",
                .{@tagName(field)},
            ) catch "empty string field",
            .too_many_items => |tm| std.fmt.bufPrint(
                buf,
                "{s} exceeds max {d} (got {d})",
                .{ @tagName(tm.field), tm.max, tm.got },
            ) catch "array exceeds maximum length",
            .invalid_array_item => |ia| std.fmt.bufPrint(
                buf,
                "{s}[{d}] must be a non-empty string",
                .{ @tagName(ia.field), ia.index },
            ) catch "invalid array item",
            .out_of_range => |or_| std.fmt.bufPrint(
                buf,
                "{s} must be between {d} and {d} (got {d})",
                .{ @tagName(or_.field), or_.min, or_.max, or_.got },
            ) catch "integer field out of range",
            .mutually_exclusive => |me| std.fmt.bufPrint(
                buf,
                "{s} and {s} cannot both be set",
                .{ @tagName(me.a), @tagName(me.b) },
            ) catch "mutually exclusive fields",
            .count_without_pattern => "count=true requires pattern or patterns",
            .invalid_lines => "lines must be {first, last} with 1 <= first <= last",
            .group_is_column => |column| std.fmt.bufPrint(
                buf,
                "the group (?<{t}>...) has the name of a row column, " ++
                    "and a row cannot keep both. " ++
                    "Next step: give the group another name, for example (?<{t}_>...)",
                .{ column, column },
            ) catch "a named group has the name of a row column; give it another name",
            .needs_whole_file => |nw| switch (nw.field) {
                .multiline => std.fmt.bufPrint(
                    buf,
                    "a match over several lines does not work in a file {s} ({s}); search " ++
                        "for one line of it, then read{{path=, lines={{a,b}}}}",
                    .{ SkipReason.too_large.label(), nw.path },
                ),
                else => std.fmt.bufPrint(
                    buf,
                    "{s} does not work in a file {s} ({s}); remove {s}",
                    .{
                        @tagName(nw.field),
                        SkipReason.too_large.label(),
                        nw.path,
                        @tagName(nw.field),
                    },
                ),
            } catch "multiline and kinds do not work in a file over 8 MiB",
        };
    }
};

fn fail_invalid(detail: InvalidRequestDetail) GrepError {
    var buf: [256]u8 = undefined;
    const msg = detail.format(&buf);
    last_error_detail.set(error.InvalidRequest, "", msg);
    return error.InvalidRequest;
}

fn fail_type(field: RequestField, expected: ValueKind) GrepError {
    return fail_invalid(.{ .wrong_type = .{ .field = field, .expected = expected } });
}

/// Parses a `GrepRequest` from a raw JSON object string, rejecting unknown keys and enum values.
pub fn parse_request_json(arena: Allocator, raw_json: []const u8) GrepError!GrepRequest {
    last_error_detail.clear();
    const parsed = std.json.parseFromSliceLeaky(JsonValue, arena, raw_json, .{
        .allocate = .alloc_if_needed,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_invalid(.invalid_json),
    };
    return parse_request_value(arena, parsed);
}

/// Parses a `GrepRequest` from a decoded `std.json.Value` object.
pub fn parse_request_value(arena: Allocator, val: JsonValue) GrepError!GrepRequest {
    last_error_detail.clear();
    if (val != .object) return fail_invalid(.not_object);
    var req: GrepRequest = .{};
    var saw_regex = false;
    var saw_literal: ?bool = null;
    var it = val.object.iterator();
    while (it.next()) |entry| {
        const field = std.meta.stringToEnum(RequestField, entry.key_ptr.*) orelse {
            return fail_invalid(.{ .unknown_field = entry.key_ptr.* });
        };
        const v = entry.value_ptr.*;
        if (v == .null) continue;
        switch (field) {
            .pattern => {
                if (v != .string) return fail_type(.pattern, .string);
                if (v.string.len == 0) return fail_invalid(.{ .empty_string = .pattern });
                req.pattern = v.string;
            },
            .patterns => {
                if (v != .array) return fail_type(.patterns, .array);
                const items = v.array.items;
                if (items.len == 0) return fail_invalid(.{ .empty_array = .patterns });
                if (items.len > PATTERNS_MAX) return fail_invalid(.{ .too_many_items = .{
                    .field = .patterns,
                    .max = PATTERNS_MAX,
                    .got = items.len,
                } });
                const list = try arena.alloc([]const u8, items.len);
                for (items, 0..) |item, idx| {
                    if (item != .string or item.string.len == 0) {
                        return fail_invalid(.{ .invalid_array_item = .{
                            .field = .patterns,
                            .index = idx,
                        } });
                    }
                    list[idx] = item.string;
                }
                req.patterns = list;
            },
            .path => {
                if (v != .string) return fail_type(.path, .string);
                req.path = v.string;
            },
            .paths => {
                if (v != .array) return fail_type(.paths, .array);
                const items = v.array.items;
                if (items.len == 0) return fail_invalid(.{ .empty_array = .paths });
                if (items.len > PATHS_MAX) return fail_invalid(.{ .too_many_items = .{
                    .field = .paths,
                    .max = PATHS_MAX,
                    .got = items.len,
                } });
                const list = try arena.alloc([]const u8, items.len);
                for (items, 0..) |item, idx| {
                    if (item != .string or item.string.len == 0) {
                        return fail_invalid(.{ .invalid_array_item = .{
                            .field = .paths,
                            .index = idx,
                        } });
                    }
                    list[idx] = item.string;
                }
                req.paths = list;
            },
            .glob => {
                if (v != .string) return fail_type(.glob, .string);
                req.glob = v.string;
            },
            .ext => {
                if (v != .string) return fail_type(.ext, .string);
                req.ext = v.string;
            },
            .regex => {
                if (v != .bool) return fail_type(.regex, .boolean);
                req.regex = v.bool;
                saw_regex = true;
            },
            .literal => {
                if (v != .bool) return fail_type(.literal, .boolean);
                saw_literal = v.bool;
            },
            .case => {
                if (v != .string) return error.InvalidEnum;
                req.case = try CaseMode.parse(v.string);
            },
            .icase => {
                if (v != .bool) return fail_type(.icase, .boolean);
                req.case = if (v.bool) .insensitive else .sensitive;
            },
            .count => {
                if (v != .bool) return fail_type(.count, .boolean);
                req.count = v.bool;
            },
            .depth => {
                req.depth = try parse_u32(.depth, v, 0, 256);
            },
            .max, .limit => {
                if (v != .integer) return fail_type(field, .integer);
                if (v.integer < 1) return fail_invalid(.{ .out_of_range = .{
                    .field = field,
                    .min = 1,
                    .max = MAX_RESULTS_CAP,
                    .got = v.integer,
                } });
                req.max = if (v.integer > MAX_RESULTS_CAP)
                    MAX_RESULTS_CAP
                else
                    @intCast(v.integer);
            },
            .context => {
                if (v != .integer) return fail_type(.context, .integer);
                if (v.integer < 0) return fail_invalid(.{ .out_of_range = .{
                    .field = .context,
                    .min = 0,
                    .max = CONTEXT_MAX,
                    .got = v.integer,
                } });
                req.context = if (v.integer > CONTEXT_MAX)
                    CONTEXT_MAX
                else
                    @intCast(v.integer);
            },
            .lines => {
                if (v != .array) return fail_invalid(.invalid_lines);
                const items = v.array.items;
                if (items.len != 1 and items.len != 2) return fail_invalid(.invalid_lines);
                if (items[0] != .integer) return fail_invalid(.invalid_lines);
                const raw_first = items[0].integer;
                const raw_last = if (items.len == 2) blk: {
                    if (items[1] != .integer) return fail_invalid(.invalid_lines);
                    break :blk items[1].integer;
                } else raw_first;
                if (raw_first < 1 or raw_last < raw_first or raw_last > std.math.maxInt(u32)) {
                    return fail_invalid(.invalid_lines);
                }
                req.lines = .{
                    .first = @intCast(raw_first),
                    .last = @intCast(raw_last),
                };
            },
            .extract => {
                if (v != .bool) return fail_type(.extract, .boolean);
                req.extract = v.bool;
            },
            .multiline => {
                if (v != .bool) return fail_type(.multiline, .boolean);
                req.multiline = v.bool;
            },
            .binary => {
                if (v != .bool) return fail_type(.binary, .boolean);
                req.binary = v.bool;
            },
            .huge => {
                if (v != .bool) return fail_type(.huge, .boolean);
                req.huge = v.bool;
            },
            .kinds => {
                var mask: KindMask = .{ .code = false, .comment = false, .string = false };
                if (v == .string) {
                    const k = std.meta.stringToEnum(SyntaxKind, v.string) orelse
                        return error.InvalidEnum;
                    switch (k) {
                        .code => mask.code = true,
                        .comment => mask.comment = true,
                        .string => mask.string = true,
                    }
                } else if (v == .array) {
                    const items = v.array.items;
                    if (items.len == 0) return fail_invalid(.{ .empty_array = .kinds });
                    for (items, 0..) |item, idx| {
                        if (item != .string or item.string.len == 0) {
                            return fail_invalid(.{ .invalid_array_item = .{
                                .field = .kinds,
                                .index = idx,
                            } });
                        }
                        const k = std.meta.stringToEnum(SyntaxKind, item.string) orelse
                            return error.InvalidEnum;
                        switch (k) {
                            .code => mask.code = true,
                            .comment => mask.comment = true,
                            .string => mask.string = true,
                        }
                    }
                } else return fail_type(.kinds, .array);
                req.kinds = mask;
            },
            .exclude => {
                if (v == .string) {
                    if (v.string.len > 0) {
                        const one = try arena.alloc([]const u8, 1);
                        one[0] = v.string;
                        req.exclude = one;
                    }
                } else if (v == .array) {
                    const items = v.array.items;
                    if (items.len > EXCLUDE_MAX) return fail_invalid(.{ .too_many_items = .{
                        .field = .exclude,
                        .max = EXCLUDE_MAX,
                        .got = items.len,
                    } });
                    const list = try arena.alloc([]const u8, items.len);
                    for (items, 0..) |item, idx| {
                        if (item != .string or item.string.len == 0) {
                            return fail_invalid(.{ .invalid_array_item = .{
                                .field = .exclude,
                                .index = idx,
                            } });
                        }
                        list[idx] = item.string;
                    }
                    req.exclude = list;
                } else return fail_type(.exclude, .array);
            },
            .expect, .always => {},
        }
    }
    if (saw_literal) |lit| {
        req.regex = !lit;
    }
    req.regex_explicit = saw_regex or (saw_literal != null);
    if (req.patterns.len > 0) {
        if (req.pattern) |p| if (p.len > 0) return fail_invalid(.{ .mutually_exclusive = .{
            .a = .pattern,
            .b = .patterns,
        } });
    }
    if (req.paths.len > 0 and req.path.len > 0) return fail_invalid(.{ .mutually_exclusive = .{
        .a = .path,
        .b = .paths,
    } });
    return req;
}

fn parse_u32(field: RequestField, v: JsonValue, min_val: u32, max_val: u32) GrepError!u32 {
    if (v != .integer) return fail_type(field, .integer);
    if (v.integer < min_val or v.integer > max_val) {
        return fail_invalid(.{ .out_of_range = .{
            .field = field,
            .min = min_val,
            .max = max_val,
            .got = v.integer,
        } });
    }
    return @intCast(v.integer);
}
const LastErrorDetail = struct {
    valid: bool = false,
    err: GrepError = error.MissingPath,
    target_len: usize = 0,
    target_buf: [256]u8 = undefined,
    detail_len: usize = 0,
    detail_buf: [4096]u8 = undefined,

    fn clear(self: *LastErrorDetail) void {
        self.valid = false;
        self.target_len = 0;
        self.detail_len = 0;
    }

    fn set(self: *LastErrorDetail, err: GrepError, target: []const u8, detail: []const u8) void {
        if (detail.len == 0 and !(err == error.MissingPath and target.len > 0)) {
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

    const MissingDetail = struct {
        target: []const u8,
        detail: []const u8,
    };

    fn take_missing(self: *LastErrorDetail) ?MissingDetail {
        if (!self.valid or self.err != error.MissingPath) return null;
        self.valid = false;
        return .{
            .target = self.target_buf[0..self.target_len],
            .detail = self.detail_buf[0..self.detail_len],
        };
    }

    fn take(self: *LastErrorDetail, err: GrepError, target: []const u8) ?[]const u8 {
        if (!self.valid or self.err != err) return null;
        if (err != error.InvalidRequest and err != error.InvalidRegex and
            err != error.SkippedFile and err != error.RegexTooLarge)
        {
            const tlen = @min(target.len, self.target_buf.len);
            if (self.target_len != tlen) return null;
            if (!std.mem.eql(u8, self.target_buf[0..tlen], target[0..tlen])) return null;
        }
        self.valid = false;
        return self.detail_buf[0..self.detail_len];
    }
};

threadlocal var last_error_detail: LastErrorDetail = .{};

fn compute_missing_hint(
    arena: Allocator,
    io: Io,
    root_path: []const u8,
    raw_path: []const u8,
) Allocator.Error![]const u8 {
    if (root_path.len == 0 or raw_path.len == 0) return "";
    if (std.mem.findScalar(u8, raw_path, 0) != null) return "";
    const files_ctx: harness_files.Context = .{
        .io = io,
        .root = root_path,
    };
    const full = try harness_files.resolve(arena, &files_ctx, raw_path);
    const raw_hint = try missing_path.hint(arena, &files_ctx, full);
    if (raw_hint.len == 0) return "";
    const root_prefix = try std.mem.concat(arena, u8, &.{ root_path, "/" });
    return std.mem.replaceOwned(u8, arena, raw_hint, root_prefix, "");
}

/// Formats an actionable `Error:` / `Next step:` message with workspace-aware `missing.zig` hints.
pub fn format_error_with_context(
    arena: Allocator,
    ctx: *const GrepContext,
    err: GrepError,
    target_path: []const u8,
) Allocator.Error![]const u8 {
    if (err == error.MissingPath and (!last_error_detail.valid or last_error_detail.err != error.MissingPath)) {
        const hint = try compute_missing_hint(arena, ctx.io, ctx.root_path, target_path);
        last_error_detail.set(error.MissingPath, target_path, hint);
    }
    return format_error(arena, err, target_path);
}

const MissingHintKind = enum {
    none,
    list_query,
    names,
};

fn classify_missing_hint(hint: []const u8) MissingHintKind {
    if (hint.len == 0) return .none;
    if (std.mem.find(u8, hint, "files{") != null) return .list_query;
    return .names;
}

/// Formats an actionable `Error:` / `Next step:` message for a `GrepError` without leaking roots.
pub fn format_error(
    arena: Allocator,
    err: GrepError,
    target_path: []const u8,
) Allocator.Error![]const u8 {
    return switch (err) {
        error.MissingPath => blk: {
            const missing = last_error_detail.take_missing();
            const reported_path = if (missing) |m|
                (if (m.target.len > 0) m.target else target_path)
            else
                target_path;
            const hint = if (missing) |m| m.detail else "";
            const next_step = switch (classify_missing_hint(hint)) {
                .list_query => "pass the existing folder above to grep{pattern=..., path=...} " ++
                    "or run the query above to list it; never guess filenames.",
                .names => "pass the existing folder above to grep{pattern=..., path=...} " ++
                    "or use a confirmed name above; never guess filenames.",
                .none => "run files{depth=1} to list workspace folders, " ++
                    "or omit path= to search the workspace; never guess filenames.",
            };
            break :blk std.fmt.allocPrint(
                arena,
                "Error: path not found: {s}{s}\nNext step: {s}",
                .{ reported_path, hint, next_step },
            );
        },
        error.InvalidEnum => std.fmt.allocPrint(
            arena,
            "Error: invalid enum value in grep request.\n" ++
                "Next step: use case=\"sensitive\"|\"insensitive\"|\"smart\".",
            .{},
        ),
        error.InvalidRegex => blk: {
            if (last_error_detail.take(error.InvalidRegex, target_path)) |msg| {
                break :blk std.fmt.allocPrint(
                    arena,
                    "Error: invalid regex pattern ({s}).\n" ++
                        "Next step: fix the pattern or pass regex=false for literal matching.",
                    .{msg},
                );
            }
            break :blk std.fmt.allocPrint(
                arena,
                "Error: invalid regex pattern.\n" ++
                    "Next step: fix the pattern or pass regex=false for literal matching.",
                .{},
            );
        },
        error.InvalidRequest => blk: {
            if (last_error_detail.take(error.InvalidRequest, target_path)) |msg| {
                break :blk std.fmt.allocPrint(
                    arena,
                    "Error: invalid grep request arguments. {s}.\n" ++
                        "Next step: pass only " ++ GREP_FIELDS_TEXT ++ ".",
                    .{msg},
                );
            }
            break :blk std.fmt.allocPrint(
                arena,
                "Error: invalid grep request arguments.\n" ++
                    "Next step: pass only " ++ GREP_FIELDS_TEXT ++ ".",
                .{},
            );
        },
        error.Canceled => std.fmt.allocPrint(
            arena,
            "Error: grep canceled.\nNext step: retry with a narrower path= or glob=.",
            .{},
        ),
        error.Timeout => std.fmt.allocPrint(
            arena,
            "Error: grep deadline exceeded.\n" ++
                "Next step: narrow scope with path=, glob=, or ext=.",
            .{},
        ),
        error.IoError => std.fmt.allocPrint(
            arena,
            "Error: I/O failure reading {s}.\n" ++
                "Next step: verify permissions and retry on a narrower path=.",
            .{target_path},
        ),
        error.SkippedFile => std.fmt.allocPrint(
            arena,
            "Error: grep{{}} did not search {s}: the file is {s}.\n" ++
                "Next step: add binary=true to search it; each match gives a short excerpt.",
            .{ target_path, last_error_detail.take(err, target_path) orelse "binary" },
        ),
        error.RegexTooLarge => std.fmt.allocPrint(
            arena,
            "Error: the pattern is too large to search the long text in {s}.\n" ++
                "Next step: use a shorter pattern, or patterns={{...}} for the alternatives.",
            .{last_error_detail.take(err, target_path) orelse target_path},
        ),
        error.PatternTooLarge => arena.print(
            "Error: the pattern is over a regex limit ({d} bytes, {d} groups).\n" ++
                "Next step: split the alternatives over pattern={{...}}, or use fewer groups.",
            .{ regex.PATTERN_MAX, regex.GROUPS_MAX },
        ),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Refuses the options a search of binary files cannot obey: they need the lines of a text.
fn check_binary_request(req: GrepRequest) GrepError!void {
    const multiline = if (req.patterns.len > 0) for (req.patterns) |pattern| {
        if (resolve_multiline(req, pattern)) break true;
    } else false else if (req.pattern) |pattern| resolve_multiline(req, pattern) else false;
    const other: RequestField = if (multiline)
        .multiline
    else if (req.lines != null)
        .lines
    else if (req.context > 0)
        .context
    else if (!req.kinds.is_all())
        .kinds
    else
        return;
    return fail_invalid(.{ .mutually_exclusive = .{ .a = .binary, .b = other } });
}

/// The file that the request names as its only path, when it is the only candidate.
fn direct_file(req: GrepRequest, candidates: []const CandidateFile) ?[]const u8 {
    const raw_path = if (req.paths.len == 1) req.paths[0] else req.path;
    if (candidates.len != 1 or req.paths.len > 1) return null;
    const path = candidates[0].rel_path;
    return if (std.mem.eql(u8, path, normalize_base_path(raw_path))) path else null;
}

/// `a.log 412 MiB, b.log 9.1 MiB`.
fn large_names(arena: Allocator, files: []const SkipCounts.LargeFile) Allocator.Error![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    for (files, 0..) |file, index| try names.print(
        arena,
        "{s}{s} {s}",
        .{ if (index > 0) ", " else "", file.path, try huge_file.size_text(arena, file.bytes) },
    );
    return names.items;
}

/// The line that counts the files a search left out.
pub fn skip_note(arena: Allocator, skipped: SkipCounts) Allocator.Error![]const u8 {
    assert(skipped.total() > 0);
    var parts: std.ArrayList([]const u8) = .empty;
    if (skipped.binary > 0) try parts.append(arena, try arena.print(
        "{d} {s} (binary=true searches them)",
        .{ skipped.binary, SkipReason.binary.label() },
    ));
    if (skipped.too_large > 0) {
        try parts.append(arena, try arena.print(
            "{d} {s}: {s}{s} (huge=true searches them)",
            .{
                skipped.too_large,
                SkipReason.too_large.label(),
                try large_names(arena, skipped.largest),
                if (skipped.too_large > skipped.largest.len) ", ..." else "",
            },
        ));
    }
    if (skipped.unreadable > 0) try parts.append(arena, try arena.print(
        "{d} {s}",
        .{ skipped.unreadable, SkipReason.unreadable.label() },
    ));
    return arena.print("skipped: {s}\n", .{try std.mem.join(arena, ", ", parts.items)});
}

/// A column of a content row that a `tally` groups by or counts.
pub const TallyColumn = enum {
    path,
    dir,
    text,
    match,
    symbol,
    kind,
    role,
    enclosing,
    enclosing_type,

    fn cell(column: TallyColumn, row: *const ContentRow) ?[]const u8 {
        return switch (column) {
            .path => row.path,
            .dir => std.fs.path.dirnamePosix(row.path) orelse ".",
            .text => row.text,
            .match => row.match,
            inline .symbol, .kind, .role, .enclosing, .enclosing_type => |field| //
            row.field_text(@field(ContentRow.Field, @tagName(field))),
        };
    }
};

/// What a `tally` counts: the rows of each group, and the distinct values of columns in it.
pub const TallySpec = struct {
    group: []const TallyColumn = &.{},
    distinct: []const TallyColumn = &.{},
};

pub const TallyGroup = struct {
    /// The value of each `group` column.
    cells: []const ?[]const u8,
    count: u64 = 0,
    /// The values of each `distinct` column; a null cell is none.
    distinct: []std.hash_map.String(void),
};

/// Counts rows in groups as a search gives them, so that no row stays.
const Tally = struct {
    arena: Allocator,
    spec: TallySpec,
    values_max: u32 = TALLY_VALUES_MAX,
    groups: std.array_hash_map.String(TallyGroup) = .empty,
    paths: std.array_hash_map.String(void) = .empty,
    key: std.ArrayList(u8) = .empty,
    values: u32 = 0,
    total: u32 = 0,
    is_cut: bool = false,

    /// Takes the rows of `found`, whose memory the caller then frees.
    fn take(tally: *Tally, found: *const GrepResult) Allocator.Error!void {
        tally.total +|= found.total;
        if (found.rows_truncated) tally.is_cut = true;
        for (found.unique_paths) |path| {
            const slot = try tally.paths.getOrPut(tally.arena, path);
            if (!slot.found_existing) slot.key_ptr.* = try tally.arena.dupe(u8, path);
        }
        for (found.rows.content) |*row| try tally.add(row);
    }

    fn add(tally: *Tally, row: *const ContentRow) Allocator.Error!void {
        const arena = tally.arena;
        tally.key.clearRetainingCapacity();
        for (tally.spec.group) |column| {
            // The length keeps two cells apart, and a null cell apart from an empty one.
            const text = column.cell(row);
            const len: usize = if (text) |known| known.len + 1 else 0;
            try tally.key.appendSlice(arena, std.mem.asBytes(&len));
            try tally.key.appendSlice(arena, text orelse "");
        }
        const group = tally.groups.getPtr(tally.key.items) orelse try tally.open(row) orelse return;
        group.count += 1;
        for (tally.spec.distinct, group.distinct) |column, *set| {
            const text = column.cell(row) orelse continue;
            if (set.contains(text)) continue;
            if (!tally.has_room()) continue;
            try set.put(arena, try arena.dupe(u8, text), {});
        }
    }

    /// The new group of `row`, whose key is in `key`; null at the limit.
    fn open(tally: *Tally, row: *const ContentRow) Allocator.Error!?*TallyGroup {
        if (!tally.has_room()) return null;
        const arena = tally.arena;
        const cells = try arena.alloc(?[]const u8, tally.spec.group.len);
        for (tally.spec.group, cells) |column, *cell| {
            cell.* = if (column.cell(row)) |text| try arena.dupe(u8, text) else null;
        }
        const distinct = try arena.alloc(std.hash_map.String(void), tally.spec.distinct.len);
        @memset(distinct, .empty);
        const slot = try tally.groups.getOrPutValue(
            arena,
            try arena.dupe(u8, tally.key.items),
            .{ .cells = cells, .distinct = distinct },
        );
        return slot.value_ptr;
    }

    fn has_room(tally: *Tally) bool {
        if (tally.values >= tally.values_max) {
            tally.is_cut = true;
            return false;
        }
        tally.values += 1;
        return true;
    }
};

/// Searches the candidates a batch at a time and counts the rows of each batch in the groups of
/// `spec`. The memory in use is that of one batch and the groups.
fn run_tally(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    req: GrepRequest,
    spec: TallySpec,
    regex_cache: *regex.Cache,
    out_budget: usize,
) GrepError!GrepResult {
    const rows_max = std.math.maxInt(u32);
    var tally: Tally = .{ .arena = arena, .spec = spec };
    var batch_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer batch_state.deinit();
    const batch_arena = batch_state.allocator();
    const single = [_][]const u8{req.pattern orelse ""};
    for (if (req.patterns.len > 0) req.patterns else &single) |pattern| {
        var one_req = req;
        one_req.pattern = pattern;
        one_req.patterns = &.{};
        one_req.context = 0;
        const ignore_case = resolve_ignore_case(req.case, pattern);
        const matcher = try matcher_of(arena, pattern, req.regex);
        const files = if (resolve_multiline(one_req, pattern))
            candidates
        else
            try fff_prefilter(arena, ctx, root_dir, candidates, matcher, ignore_case);
        var at: usize = 0;
        while (at < files.len) {
            defer _ = batch_state.reset(.retain_capacity);
            const batch = files[at..][0..@min(files.len - at, TALLY_BATCH_FILES)];
            at += batch.len;
            const found = try run_content_mode(
                batch_arena,
                scratch_gpa,
                ctx,
                root_dir,
                batch,
                one_req,
                matcher,
                ignore_case,
                regex_cache,
                rows_max,
                0,
                out_budget,
            );
            try tally.take(&found);
        }
        defer _ = batch_state.reset(.retain_capacity);
        var left_out: GrepResult = .{
            .mode = .content,
            .rows = .{ .content = &.{} },
            .unique_paths = &.{},
            .total = 0,
            .truncated = false,
            .text = "",
        };
        try add_left_out(
            batch_arena,
            scratch_gpa,
            ctx,
            root_dir,
            one_req,
            pattern,
            matcher,
            ignore_case,
            regex_cache,
            rows_max,
            0,
            out_budget,
            &left_out,
        );
        try tally.take(&left_out);
    }
    return .{
        .mode = .content,
        .rows = .{ .content = &.{} },
        .unique_paths = tally.paths.keys(),
        .total = tally.total,
        .truncated = tally.is_cut,
        .rows_truncated = tally.is_cut,
        .tally = tally.groups.values(),
        .text = try arena.print("summary: {d} occurrences in {d} files, {d} groups\n", .{
            tally.total,
            tally.paths.count(),
            tally.groups.count(),
        }),
    };
}

/// Executes a unified `grep{}` request over `ctx` using in-process search (zero subprocesses).
pub fn execute(
    arena: Allocator,
    given_ctx: *const GrepContext,
    req: GrepRequest,
) GrepError!GrepResult {
    assert(given_ctx.root_path.len > 0);
    last_error_detail.clear();
    var skips: SkipLog = .{ .gpa = given_ctx.scratch_gpa orelse arena };
    defer skips.deinit();
    var scan_ctx = given_ctx.*;
    scan_ctx.skips = &skips;
    const ctx: *const GrepContext = &scan_ctx;
    try check_limits(ctx);
    if (req.patterns.len > 0) {
        if (req.pattern) |p| if (p.len > 0) return fail_invalid(.{ .mutually_exclusive = .{
            .a = .pattern,
            .b = .patterns,
        } });
        if (req.patterns.len > PATTERNS_MAX) return fail_invalid(.{ .too_many_items = .{
            .field = .patterns,
            .max = PATTERNS_MAX,
            .got = req.patterns.len,
        } });
        for (req.patterns, 0..) |p, idx| {
            if (p.len == 0) return fail_invalid(.{ .invalid_array_item = .{
                .field = .patterns,
                .index = idx,
            } });
        }
    }
    if (req.paths.len > 0) {
        if (req.path.len > 0) return fail_invalid(.{ .mutually_exclusive = .{
            .a = .path,
            .b = .paths,
        } });
        if (req.paths.len > PATHS_MAX) return fail_invalid(.{ .too_many_items = .{
            .field = .paths,
            .max = PATHS_MAX,
            .got = req.paths.len,
        } });
        for (req.paths, 0..) |p, idx| {
            if (p.len == 0) return fail_invalid(.{ .invalid_array_item = .{
                .field = .paths,
                .index = idx,
            } });
        }
    }
    const mode = req.resolve_mode();
    if (req.count and mode == .files) return fail_invalid(.count_without_pattern);
    if (req.binary) try check_binary_request(req);

    var root_dir = Io.Dir.openDirAbsolute(ctx.io, ctx.root_path, .{}) catch {
        return error.IoError;
    };
    defer root_dir.close(ctx.io);

    const max_rows = if (req.scan_max) |cap|
        @min(cap, AGG_SCAN_CAP)
    else
        resolve_max_rows(mode, req.max);
    const text_max_rows = if (req.text_max_rows) |cap|
        @min(cap, max_rows)
    else
        max_rows;
    const out_budget = resolve_output_budget(ctx);
    // Pre-validate regex before walking so an invalid explicit regex fails fast on empty trees.
    // When `regex` was omitted (implicit default), fall back to literal matching with a note.
    const scratch_gpa = ctx.scratch_gpa orelse arena;
    var regex_cache: regex.Cache = .init(scratch_gpa);
    defer regex_cache.deinit();
    var effective_req = req;
    var regex_fallback = false;
    var fallback_pattern: []const u8 = "";
    if (effective_req.patterns.len > 0) {
        if (effective_req.regex) {
            for (effective_req.patterns) |pat| {
                const ic = resolve_ignore_case(effective_req.case, pat);
                validate_regex(scratch_gpa, pat, ic, &regex_cache) catch |err| switch (err) {
                    error.InvalidRegex => if (!effective_req.regex_explicit) {
                        effective_req.regex = false;
                        regex_fallback = true;
                        fallback_pattern = pat;
                        last_error_detail.clear();
                        break;
                    } else return error.InvalidRegex,
                    else => return err,
                };
            }
        }
    } else if (mode != .files and effective_req.regex) {
        const ic = resolve_ignore_case(effective_req.case, effective_req.pattern.?);
        validate_regex(
            scratch_gpa,
            effective_req.pattern.?,
            ic,
            &regex_cache,
        ) catch |err| switch (err) {
            error.InvalidRegex => if (!effective_req.regex_explicit) {
                effective_req.regex = false;
                regex_fallback = true;
                fallback_pattern = effective_req.pattern.?;
                last_error_detail.clear();
            } else return error.InvalidRegex,
            else => return err,
        };
    }
    var unentered: Unentered = .{};
    const candidates = try filter_readable(arena, ctx, if (effective_req.paths.len > 0)
        try collect_candidates_multi(arena, ctx, root_dir, effective_req, &unentered)
    else
        try collect_candidates_single(
            arena,
            ctx,
            root_dir,
            effective_req.path,
            effective_req,
            &unentered,
        ));
    const tally: ?TallySpec = if (mode == .content) effective_req.tally else null;
    var result: GrepResult = if (tally) |spec|
        try run_tally(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            candidates,
            effective_req,
            spec,
            &regex_cache,
            out_budget,
        )
    else if (effective_req.patterns.len > 0)
        try run_multi_pattern(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            candidates,
            effective_req,
            mode,
            &regex_cache,
            max_rows,
            text_max_rows,
            out_budget,
        )
    else blk: {
        const ignore_case = if (effective_req.pattern) |pat|
            resolve_ignore_case(effective_req.case, pat)
        else
            false;
        break :blk switch (mode) {
            .files => try run_files_mode(arena, candidates, max_rows, text_max_rows, out_budget),
            .content => content: {
                const pattern = effective_req.pattern.?;
                const matcher = try matcher_of(arena, pattern, effective_req.regex);
                const names = try arena.alloc(PatternNames, 1);
                names[0] = try .of(scratch_gpa, pattern, effective_req.regex, ignore_case);
                const use_fff = !resolve_multiline(effective_req, pattern);
                const filtered_cands = if (use_fff)
                    try fff_prefilter(arena, ctx, root_dir, candidates, matcher, ignore_case)
                else
                    candidates;
                var res = try run_content_mode(
                    arena,
                    scratch_gpa,
                    ctx,
                    root_dir,
                    filtered_cands,
                    effective_req,
                    matcher,
                    ignore_case,
                    &regex_cache,
                    max_rows,
                    text_max_rows,
                    out_budget,
                );
                try add_left_out(
                    arena,
                    scratch_gpa,
                    ctx,
                    root_dir,
                    effective_req,
                    pattern,
                    matcher,
                    ignore_case,
                    &regex_cache,
                    max_rows,
                    text_max_rows,
                    out_budget,
                    &res,
                );
                res.names = names;
                break :content res;
            },
            .count => count: {
                const pattern = effective_req.pattern.?;
                const matcher = try matcher_of(arena, pattern, effective_req.regex);
                var res = try run_count_mode(
                    arena,
                    scratch_gpa,
                    ctx,
                    root_dir,
                    try fff_prefilter(arena, ctx, root_dir, candidates, matcher, ignore_case),
                    matcher,
                    ignore_case,
                    effective_req.lines,
                    &regex_cache,
                    max_rows,
                    text_max_rows,
                    out_budget,
                );
                try add_left_out(
                    arena,
                    scratch_gpa,
                    ctx,
                    root_dir,
                    effective_req,
                    pattern,
                    matcher,
                    ignore_case,
                    &regex_cache,
                    max_rows,
                    text_max_rows,
                    out_budget,
                    &res,
                );
                break :count res;
            },
        };
    };
    result.unentered = unentered;
    // A literal `a|b` that matches nothing: the caller meant the names, not the bar.
    if (mode == .content and result.total == 0 and !effective_req.regex and !regex_fallback and
        effective_req.patterns.len == 0)
    {
        if (try split_literal_alternatives(arena, effective_req.pattern.?)) |alternatives| {
            var alt_req = effective_req;
            alt_req.pattern = null;
            alt_req.patterns = alternatives;
            var alt_result = if (tally) |spec| try run_tally(
                arena,
                scratch_gpa,
                ctx,
                root_dir,
                candidates,
                alt_req,
                spec,
                &regex_cache,
                out_budget,
            ) else try run_multi_pattern(
                arena,
                scratch_gpa,
                ctx,
                root_dir,
                candidates,
                alt_req,
                mode,
                &regex_cache,
                max_rows,
                text_max_rows,
                out_budget,
            );
            if (alt_result.total > 0) {
                alt_result.unentered = unentered;
                alt_result.text = try std.mem.concat(
                    arena,
                    u8,
                    &.{ LITERAL_ALTERNATIVES_NOTE, alt_result.text },
                );
                result = alt_result;
            }
        }
    }
    if (regex_fallback) {
        const hint = if (result.total == 0) regex.pattern_mistake_hint(fallback_pattern) else null;
        result.text = if (hint) |given| try std.mem.concat(arena, u8, &.{
            "note: invalid regex, searched literally\nhint: ",
            given,
            "; or pass regex=false with unescaped text\n",
            result.text,
        }) else try std.mem.concat(
            arena,
            u8,
            &.{ "note: invalid regex, searched literally\n", result.text },
        );
    }
    if (try skips.over_limit_text(arena)) |files| {
        last_error_detail.set(error.RegexTooLarge, "", files);
        return error.RegexTooLarge;
    }
    if (try unentered.partial_note(arena)) |note| {
        result.text = try std.mem.concat(arena, u8, &.{
            std.mem.trimEnd(u8, result.text, "\n"), "\n", note, "\n",
        });
    }
    const skipped = try skips.counts(arena, effective_req);
    if (skipped.searched.len > 0) result.text = try arena.print("{s}\nhuge file: {s}{s}\n", .{
        std.mem.trimEnd(u8, result.text, "\n"),
        try large_names(arena, skipped.searched[0..@min(
            skipped.searched.len,
            SkipCounts.LARGEST_MAX,
        )]),
        if (skipped.searched.len > SkipCounts.LARGEST_MAX) ", ..." else "",
    });
    if (skipped.total() > 0) {
        if (direct_file(effective_req, candidates)) |path| {
            if (skipped.unreadable > 0) return error.IoError;
            last_error_detail.set(error.SkippedFile, path, SkipReason.binary.label());
            return error.SkippedFile;
        }
        result.skipped = skipped;
        if (result.total == 0 and skipped.too_large > 0) result.text = try std.mem.replaceOwned(
            u8,
            arena,
            result.text,
            "No matches.",
            "No matches in the files searched.",
        );
        result.text = try std.mem.concat(arena, u8, &.{
            std.mem.trimEnd(u8, result.text, "\n"),
            "\n",
            try skip_note(arena, skipped),
        });
    }
    return result;
}

/// The first line of a result that came from the `|` alternatives of a literal pattern.
pub const LITERAL_ALTERNATIVES_NOTE =
    "note: the literal pattern matched nothing; searched its | alternatives as literals\n";

/// The `|` alternatives of a literal pattern, for the search after the whole pattern matched
/// nothing. Null when the pattern has fewer than two alternatives or more than the limit.
fn split_literal_alternatives(
    arena: Allocator,
    pattern: []const u8,
) Allocator.Error!?[]const []const u8 {
    if (std.mem.findScalar(u8, pattern, '|') == null) return null;
    var alternatives: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, pattern, '|');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (alternatives.items.len == PATTERNS_MAX) return null;
        try alternatives.append(arena, part);
    }
    if (alternatives.items.len < 2) return null;
    return alternatives.items;
}

fn collect_candidates_single(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    raw_path: []const u8,
    req: GrepRequest,
    unentered: *Unentered,
) GrepError![]const CandidateFile {
    if (std.mem.findScalar(u8, raw_path, 0) != null) return error.MissingPath;
    const norm_base = normalize_base_path(raw_path);
    const opened = confine.open_entry_path(ctx.io, root_dir, norm_base) catch |err| switch (err) {
        error.Missing, error.NulByte => {
            const hint = try compute_missing_hint(arena, ctx.io, ctx.root_path, raw_path);
            last_error_detail.set(error.MissingPath, raw_path, hint);
            return error.MissingPath;
        },
        error.Canceled => return error.Canceled,
        else => return error.IoError,
    };
    return switch (opened) {
        .file => |file| blk: {
            var f = file;
            const st = f.stat(ctx.io) catch {
                f.close(ctx.io);
                return error.IoError;
            };
            f.close(ctx.io);
            if (!matches_filters(norm_base, req.glob, req.ext, req.exclude)) {
                break :blk &[_]CandidateFile{};
            }
            const one = try arena.alloc(CandidateFile, 1);
            one[0] = .{ .rel_path = norm_base, .size = st.size };
            break :blk one;
        },
        .folder => |dir| blk: {
            var d = dir;
            d.close(ctx.io);
            var scoped = req;
            if (req.glob) |glob| {
                scoped.glob = try repo_query.scope_glob(arena, &.{norm_base}, glob);
            }
            break :blk try discover_files(arena, ctx, root_dir, norm_base, scoped, unentered);
        },
    };
}

fn collect_candidates_multi(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    req: GrepRequest,
    unentered: *Unentered,
) GrepError![]const CandidateFile {
    var out: std.ArrayList(CandidateFile) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    for (req.paths) |raw_path| {
        try check_limits(ctx);
        const batch = try collect_candidates_single(
            arena,
            ctx,
            root_dir,
            raw_path,
            req,
            unentered,
        );
        for (batch) |cand| {
            const gop = try seen.getOrPut(arena, cand.rel_path);
            if (!gop.found_existing) try out.append(arena, cand);
        }
    }
    std.mem.sortUnstable(CandidateFile, out.items, {}, candidate_less);
    return out.items;
}
fn run_multi_pattern(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    req: GrepRequest,
    mode: GrepMode,
    regex_cache: *regex.Cache,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    assert(req.patterns.len > 0);
    assert(mode == .content or mode == .count);
    const groups = try arena.alloc(PatternGroup, req.patterns.len);
    const names = try arena.alloc(PatternNames, req.patterns.len);
    for (req.patterns, names) |pattern, *own| own.* = if (mode == .content)
        try .of(scratch_gpa, pattern, req.regex, resolve_ignore_case(req.case, pattern))
    else
        .{};
    var combined_content: std.ArrayList(ContentRow) = .empty;
    var combined_count: std.ArrayList(CountRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var seen_paths: std.hash_map.String(void) = .empty;
    var out_text: std.ArrayList(u8) = .empty;
    var total_hits: u32 = 0;
    var any_truncated = false;
    var any_rows_truncated = false;
    const per_budget = @max(out_budget / req.patterns.len, 512);
    for (req.patterns, 0..) |pat, idx| {
        const ic = resolve_ignore_case(req.case, pat);
        var sub_req = req;
        sub_req.pattern = pat;
        sub_req.patterns = &.{};
        const matcher = try matcher_of(arena, pat, req.regex);
        const narrowed = try fff_prefilter(arena, ctx, root_dir, candidates, matcher, ic);
        var sub = switch (mode) {
            .content => try run_content_mode(
                arena,
                scratch_gpa,
                ctx,
                root_dir,
                narrowed,
                sub_req,
                matcher,
                ic,
                regex_cache,
                max_rows,
                text_max_rows,
                per_budget,
            ),
            .count => try run_count_mode(
                arena,
                scratch_gpa,
                ctx,
                root_dir,
                narrowed,
                matcher,
                ic,
                sub_req.lines,
                regex_cache,
                max_rows,
                text_max_rows,
                per_budget,
            ),
            .files => unreachable,
        };
        try add_left_out(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            sub_req,
            pat,
            matcher,
            ic,
            regex_cache,
            max_rows,
            text_max_rows,
            per_budget,
            &sub,
        );
        const group_text = if (sub.total == 0)
            try std.fmt.allocPrint(
                arena,
                "summary: 0 occurrences of {s} in 0 files\nshown: none\n",
                .{pat},
            )
        else if (mode == .count)
            try std.fmt.allocPrint(
                arena,
                "summary: {d} {s} of {s} in {d} {s}\n{s}",
                .{
                    sub.total,
                    if (sub.total == 1) "occurrence" else "occurrences",
                    pat,
                    sub.unique_paths.len,
                    if (sub.unique_paths.len == 1) "file" else "files",
                    sub.text,
                },
            )
        else
            sub.text;

        groups[idx] = .{
            .pattern = pat,
            .rows = sub.rows,
            .unique_paths = sub.unique_paths,
            .total = sub.total,
            .truncated = sub.truncated,
            .text = group_text,
        };
        if (idx > 0) try out_text.append(arena, '\n');
        try out_text.appendSlice(arena, group_text);
        total_hits +|= sub.total;
        if (sub.truncated) any_truncated = true;
        if (sub.rows_truncated) any_rows_truncated = true;
        for (sub.unique_paths) |p| {
            const seen = try seen_paths.getOrPut(arena, p);
            if (!seen.found_existing) try unique.append(arena, p);
        }
        switch (sub.rows) {
            .content => |items| {
                const first = combined_content.items.len;
                try combined_content.appendSlice(arena, items);
                for (combined_content.items[first..]) |*row| row.pattern_index = @intCast(idx);
            },
            .count => |items| try combined_count.appendSlice(arena, items),
            .files => unreachable,
        }
    }

    const rows: Rows = switch (mode) {
        .content => .{ .content = combined_content.items },
        .count => .{ .count = combined_count.items },
        .files => unreachable,
    };
    return .{
        .mode = mode,
        .rows = rows,
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = any_truncated,
        .rows_truncated = any_rows_truncated,
        .text = out_text.items,
        .groups = groups,
        .names = names,
    };
}

const CandidateFile = struct {
    rel_path: []const u8,
    size: u64,
};

fn check_limits(ctx: *const GrepContext) GrepError!void {
    if (ctx.stop) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }
    if (ctx.deadline_ms) |limit_ms| {
        const now_ms = Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
        if (now_ms > limit_ms) return error.Timeout;
    }
}

fn make_stop(ctx: *const GrepContext) Stop {
    const limit_ms = ctx.deadline_ms orelse return Stop.after_ms(
        ctx.io,
        ctx.stop,
        FFF_DEADLINE_MS,
    );
    const now_ms = Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
    const remaining = limit_ms -| now_ms;
    if (remaining <= 0) {
        return .{
            .io = ctx.io,
            .flag = ctx.stop,
            .deadline = .fromNow(ctx.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
        };
    }
    return Stop.after_ms(
        ctx.io,
        ctx.stop,
        @min(FFF_DEADLINE_MS, @as(u64, @intCast(remaining))),
    );
}

fn resolve_max_rows(mode: GrepMode, requested: ?u32) u32 {
    if (requested) |n| return std.math.clamp(n, 1, MAX_RESULTS_CAP);
    if (context_budget.active()) |budget| {
        return switch (mode) {
            .files => @min(budget.query_default_rows * 4, MAX_RESULTS_CAP),
            .content, .count => @min(budget.query_default_rows, MAX_RESULTS_CAP),
        };
    }
    return switch (mode) {
        .files => DEFAULT_MAX_FILES,
        .content, .count => DEFAULT_MAX_CONTENT,
    };
}

/// Default `.text` preview row cap for `mode` from the active context budget.
pub fn default_text_rows(mode: GrepMode) u32 {
    return resolve_max_rows(mode, null);
}

fn resolve_output_budget(ctx: *const GrepContext) usize {
    if (ctx.max_output_bytes) |b| return @max(b, 256);
    if (context_budget.active()) |budget| return budget.query_inline_bytes;
    return DEFAULT_OUTPUT_BYTES;
}

/// The letter case of a search for `pattern`: smart ignores the case of a pattern with no
/// upper-case ASCII letter.
pub fn resolve_ignore_case(mode: CaseMode, pattern: []const u8) bool {
    return switch (mode) {
        .sensitive => false,
        .insensitive => true,
        .smart => !has_ascii_upper(pattern),
    };
}

fn has_ascii_upper(text: []const u8) bool {
    for (text) |ch| {
        if (std.ascii.isUpper(ch)) return true;
    }
    return false;
}
/// A note when a hit is one only because smart case ignored the case of the pattern.
pub fn case_note(req: GrepRequest, res: GrepResult) ?[]const u8 {
    if (req.case != .smart) return null;
    const hit = if (req.pattern) |pattern|
        case_decided(pattern, res.rows)
    else for (res.groups) |group| {
        if (case_decided(group.pattern, group.rows)) break true;
    } else false;
    if (!hit) return null;
    return "note: grep{} ignored letter case (a pattern with no capital letter does); " ++
        "pass icase=false for exact case";
}

/// The pattern sets the case flag itself: `(?i)`, `(?si:...)`, `(?-i)`.
fn names_case_flag(pattern: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, pattern, at, "(?")) |open| {
        at = open + 2;
        while (at < pattern.len and (std.ascii.isLower(pattern[at]) or pattern[at] == '-')) {
            if (pattern[at] == 'i') return true;
            at += 1;
        }
    }
    return false;
}

/// A word of `pattern` is in a match only in another letter case.
fn case_decided(pattern: []const u8, rows: Rows) bool {
    if (has_ascii_upper(pattern) or names_case_flag(pattern)) return false;
    const hits = switch (rows) {
        .content => |items| items,
        .files, .count => return false,
    };
    for (hits) |row| {
        if (!has_ascii_upper(row.match)) continue;
        var at: usize = 0;
        while (at < pattern.len) {
            if (pattern[at] == '\\') {
                at += 2;
                continue;
            }
            const start = at;
            while (at < pattern.len and std.ascii.isLower(pattern[at])) at += 1;
            const word = pattern[start..at];
            if (word.len >= 2 and std.mem.find(u8, row.match, word) == null and
                std.ascii.findIgnoreCase(row.match, word) != null) return true;
            if (word.len == 0) at += 1;
        }
    }
    return false;
}

/// Returns a concrete hint for a recognized regex mistake, or null.
pub fn pattern_mistake_hint(pattern: []const u8) ?[]const u8 {
    return regex.pattern_mistake_hint(pattern);
}

/// Returns true when `pattern` compiles as a grep regex (with literal `#`).
pub fn is_valid_regex(
    arena: Allocator,
    pattern: []const u8,
    ignore_case: bool,
) (Allocator.Error || error{PatternTooLarge})!bool {
    var cache: regex.Cache = .init(arena);
    defer cache.deinit();
    var offsets: std.ArrayList(i64) = .empty;
    defer offsets.deinit(arena);
    _ = regex.exec_cached_options(
        arena,
        "",
        pattern,
        if (ignore_case) "i" else "",
        0,
        1,
        &offsets,
        false,
        regex.INTS_MAX,
        -1,
        &cache,
        .{ .hash_comments = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong, error.TooManyGroups, error.NestTooDeep, error.ProgramTooBig => {
            return error.PatternTooLarge;
        },
        else => return false,
    };
    return true;
}

fn validate_regex(
    arena: Allocator,
    pattern: []const u8,
    ignore_case: bool,
    cache: *regex.Cache,
) GrepError!void {
    var offsets: std.ArrayList(i64) = .empty;
    defer offsets.deinit(arena);
    _ = regex.exec_cached_options(
        arena,
        "",
        pattern,
        if (ignore_case) "i" else "",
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
        error.PatternTooLong, error.TooManyGroups, error.NestTooDeep, error.ProgramTooBig => {
            return error.PatternTooLarge;
        },
        else => {
            if (regex.pattern_mistake_hint(pattern)) |hint| {
                last_error_detail.set(error.InvalidRegex, "", hint);
            }
            return error.InvalidRegex;
        },
    };
}

fn normalize_base_path(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, &std.ascii.whitespace);
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (s.len > 1) s = std.mem.trimEnd(u8, s, "/\\");
    if (std.mem.eql(u8, s, ".")) return "";
    return s;
}

fn is_workspace_relative(path: []const u8) bool {
    if (path.len == 0) return true;
    if (std.fs.path.isAbsolute(path)) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn join_rel(arena: Allocator, base: []const u8, child: []const u8) Allocator.Error![]const u8 {
    if (base.len == 0) return arena.dupe(u8, child);
    if (child.len == 0) return arena.dupe(u8, base);
    return std.mem.concat(arena, u8, &.{ base, "/", child });
}

fn relative_depth(base: []const u8, rel_path: []const u8) u32 {
    const sub = if (base.len > 0 and std.mem.startsWith(u8, rel_path, base) and
        rel_path.len > base.len and rel_path[base.len] == '/')
        rel_path[base.len + 1 ..]
    else
        rel_path;
    var depth: u32 = 1;
    for (sub) |ch| {
        if (ch == '/') depth += 1;
    }
    return depth;
}

/// Matches `rel_path` against `ext`, `glob` (supporting comma-separated includes and `!excludes`
/// outside `{a,b}` brace groups), and explicit `exclude` patterns.
fn matches_filters(
    rel_path: []const u8,
    glob_opt: ?[]const u8,
    ext_opt: ?[]const u8,
    exclude_list: []const []const u8,
) bool {
    if (ext_opt) |ext_pat| {
        if (ext_pat.len > 0 and !glob_util.extension_matches(rel_path, ext_pat)) return false;
    }
    for (exclude_list) |ex| {
        if (ex.len > 0 and repo_query.glob_match(ex, rel_path)) return false;
    }
    if (glob_opt) |glob_pat| {
        if (glob_pat.len > 0) {
            if (!repo_query.glob_match(glob_pat, rel_path)) return false;
        }
    }
    return true;
}

fn discover_files(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    norm_base: []const u8,
    req: GrepRequest,
    unentered: *Unentered,
) GrepError![]const CandidateFile {
    if (ctx.searcher) |searcher| {
        if (try try_fff_discover(arena, ctx, searcher, norm_base, req, unentered)) |found| {
            return found;
        }
    }
    return walk_dir(arena, ctx, root_dir, norm_base, req, unentered);
}

/// The folders that a search did not enter: dependencies, and what is over a walk limit.
pub const Unentered = struct {
    shown: std.ArrayList([]const u8) = .empty,
    total: u32 = 0,
    /// The folders that the walk did not reach before its limit, in path order: a search with
    /// them as `path` goes on where this one stopped.
    cut: []const []const u8 = &.{},
    /// The files found before the walk stopped at its limit.
    cut_files: usize = 0,
    /// The folders that did not open.
    unreadable: u32 = 0,

    const SHOWN_MAX: u32 = 3;

    fn cut_at(
        unentered: *Unentered,
        arena: Allocator,
        frames: []const WalkFrame,
        files: usize,
    ) Allocator.Error!void {
        assert(frames.len > 0);
        const folders = try arena.alloc([]const u8, unentered.cut.len + frames.len);
        @memcpy(folders[0..unentered.cut.len], unentered.cut);
        for (folders[unentered.cut.len..], 0..) |*folder, index| {
            const path = frames[frames.len - 1 - index].rel_dir;
            folder.* = if (path.len == 0) "." else path;
        }
        unentered.cut = folders;
        unentered.cut_files += files;
    }

    /// The note of a search that did not see each file; null: it saw them all.
    pub fn partial_note(unentered: Unentered, arena: Allocator) Allocator.Error!?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (unentered.cut.len > 0) {
            const shown = unentered.cut[0..@min(unentered.cut.len, SHOWN_MAX)];
            try out.print(
                arena,
                "partial: stopped after {d} files; {d} folders not searched ({s}{s}): {s}",
                .{
                    unentered.cut_files,
                    unentered.cut.len,
                    try std.mem.join(arena, ", ", shown),
                    if (shown.len < unentered.cut.len) ", ..." else "",
                    if (unentered.cut.len <= PATHS_MAX)
                        "search them with path=r.not_searched (r is this result)"
                    else
                        "search one folder at a time with path=",
                },
            );
        }
        if (unentered.unreadable > 0) {
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.print(arena, "partial: {d} unreadable folders not searched", .{
                unentered.unreadable,
            });
        }
        return if (out.items.len > 0) out.items else null;
    }

    /// `partial_note` in a few words, for a caller that has a note of its own.
    pub fn partial_reason(unentered: Unentered, arena: Allocator) Allocator.Error![]const u8 {
        assert(unentered.is_partial());
        if (unentered.cut.len == 0) return arena.print("{d} unreadable folders", .{
            unentered.unreadable,
        });
        return arena.print("the walk stopped after {d} files, {d} folders not searched", .{
            unentered.cut_files,
            unentered.cut.len,
        });
    }

    pub fn is_partial(unentered: Unentered) bool {
        return unentered.cut.len > 0 or unentered.unreadable > 0;
    }

    fn add(unentered: *Unentered, arena: Allocator, folder: []const u8) Allocator.Error!void {
        for (unentered.shown.items) |known| if (std.mem.eql(u8, known, folder)) return;
        unentered.total += 1;
        if (unentered.shown.items.len == SHOWN_MAX) return;
        try unentered.shown.append(arena, try arena.dupe(u8, folder));
    }

    /// The note for the caller; null: the search entered each folder that it could.
    pub fn note(unentered: Unentered, arena: Allocator) Allocator.Error!?[]const u8 {
        if (unentered.total == 0) return null;
        const names = try std.mem.join(arena, ", ", unentered.shown.items);
        const rest = unentered.total - unentered.shown.items.len;
        const more = if (rest > 0) try arena.print(" and {d} more", .{rest}) else "";
        return try arena.print(
            "note: did not enter dependency folders ({s}{s}); name one in path= to include it",
            .{ names, more },
        );
    }
};

/// What the common rule (`Ignore.leaves_out`) says of an fff hit. fff applies the ignore files
/// and lists hidden names, so only the names of the folders and the file are left to decide.
const HitRule = struct {
    ctx: *const GrepContext,
    ignore: Ignore = .{},
    /// Each hidden path that was decided: does the walk show it?
    hidden: std.hash_map.String(bool) = .empty,

    fn keeps(
        rule: *HitRule,
        arena: Allocator,
        base: []const u8,
        path: []const u8,
        unentered: *Unentered,
    ) Allocator.Error!bool {
        var from: usize = if (base.len == 0) 0 else base.len + 1;
        while (from < path.len) {
            const end = std.mem.findScalarPos(u8, path, from, '/') orelse path.len;
            const folder = end < path.len;
            const name = path[from..end];
            if (folder and Ignore.is_dependency(name)) {
                try unentered.add(arena, path[0..end]);
                return false;
            }
            if (std.mem.startsWith(u8, name, ".") and
                !try rule.shows(arena, path[0..end], folder)) return false;
            from = end + 1;
        }
        return true;
    }

    fn shows(
        rule: *HitRule,
        arena: Allocator,
        path: []const u8,
        folder: bool,
    ) Allocator.Error!bool {
        const known = try rule.hidden.getOrPut(arena, path);
        if (known.found_existing) return known.value_ptr.*;
        known.value_ptr.* = false;
        const above = try rule.ignore.above_levels(
            arena,
            rule.ctx.io,
            rule.ctx.root_path,
            path,
            .file,
        );
        const shown = rule.ignore.leaves_out(above.levels, path, folder) == null;
        known.value_ptr.* = shown;
        return shown;
    }
};

/// Fast path over in-process `libfff_c` (`Searcher.search_files`). Zero subprocesses.
fn try_fff_discover(
    arena: Allocator,
    ctx: *const GrepContext,
    searcher: *Searcher,
    norm_base: []const u8,
    req: GrepRequest,
    unentered: *Unentered,
) GrepError!?[]const CandidateFile {
    if (!is_workspace_relative(norm_base)) return null;
    const start_abs = if (norm_base.len == 0)
        ctx.root_path
    else
        try std.fs.path.join(arena, &.{ ctx.root_path, norm_base });
    const stop = make_stop(ctx);
    const found = (searcher.search_files(
        arena,
        start_abs,
        "",
        FFF_FILES_FETCH_MAX,
        stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.Timeout => return error.Timeout,
    }) orelse return null;

    if (found.total_matched > found.files.len) return null;
    if (found.files.len == 0 or found.files.len >= FFF_FILES_FETCH_MAX) return null;

    var out: std.ArrayList(CandidateFile) = .empty;
    var rule: HitRule = .{ .ctx = ctx };
    for (found.files) |hit| {
        const rel = try join_rel(arena, norm_base, hit.relative_path);
        if (req.depth) |max_depth| {
            if (relative_depth(norm_base, rel) > max_depth) continue;
        }
        if (!matches_filters(rel, req.glob, req.ext, req.exclude)) continue;
        if (!try rule.keeps(arena, norm_base, rel, unentered)) continue;
        try out.append(arena, .{ .rel_path = rel, .size = hit.size });
    }
    std.mem.sortUnstable(CandidateFile, out.items, {}, candidate_less);
    return out.items;
}

/// The candidates that may hold a match of `matcher`: a subset of `candidates`, in their order.
/// fff's content index only narrows the list; the scan still opens each kept file through
/// `confine` and the read gate, and reads its live bytes. A candidate is left out only when
/// fff's index of the root lists it as a text file, a complete fff grep of literals that
/// every match holds found no line in it, and the live file still has the size and mtime of
/// fff's copy (see `fff_copy_current`). A path fff spells another way, a file fff calls binary,
/// has not indexed yet, or holds an older copy of, stays. fff not ready, another root, no
/// provable literal (see `prefilter_literals`), an index or answer past its limit, or a failed
/// call keeps every candidate.
fn fff_prefilter(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
) GrepError![]const CandidateFile {
    // Below the parallel cut a scan costs less than the index calls.
    if (candidates.len < PARALLEL_FILES_MIN) return candidates;
    const searcher = ctx.searcher orelse return candidates;
    const literals = try prefilter_literals(arena, matcher, ignore_case) orelse
        return candidates;
    assert(literals.len > 0);
    // A scope under fff's root goes through fff's path grammar: only the root itself is sound.
    if (!std.mem.eql(u8, searcher.root, ctx.root_path)) return candidates;
    // A scan or a rescan still running (or a tool's write not yet rescanned) has no full index.
    if (!searcher.fff_ready()) return candidates;
    const stop = make_stop(ctx);
    // An empty query at the root lists every indexed file with the size and mtime fff read.
    const indexed = (searcher.search_files(
        arena,
        ctx.root_path,
        "",
        FFF_PREFILTER_INDEX_MAX,
        stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // fff's own deadline: the full scan answers; check_limits keeps the call's deadline.
        error.Timeout => return candidates,
    }) orelse return candidates;
    if (indexed.total_matched > indexed.files.len) return candidates;
    const options: fff.GrepOptions = .{
        .mode = .plain,
        .limit = FFF_PREFILTER_HITS_MAX,
        .per_file = 1,
        // The literals are in lower case when the case is ignored: smart case then folds.
        .smart_case = ignore_case,
    };
    const found_or_error = if (literals.len == 1)
        searcher.grep_ex(arena, ctx.root_path, literals[0], options, stop)
    else
        searcher.multi_grep(arena, ctx.root_path, literals, null, options, stop);
    const found = (found_or_error catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.Timeout => return candidates,
    }) orelse return candidates;
    if (!found.complete or found.regex_error != null) return candidates;
    const now_s = Io.Timestamp.now(ctx.io, .real).toSeconds();
    return narrow_candidates(
        arena,
        ctx.io,
        root_dir,
        candidates,
        indexed.files,
        found.hits,
        now_s,
    );
}

/// The literals of which every line that `matcher` matches holds one; null when none is
/// provable, one is too short or spans lines, or the case is ignored on a regex or on a
/// literal with a non-ASCII byte. Under ignored case each literal comes back in ASCII lower
/// case: fff's smart case then ignores the case, a fold at least as wide as the scan's ASCII
/// fold. A regex's own fold is not proved ASCII-only, so it gets no prefilter then.
fn prefilter_literals(
    arena: Allocator,
    matcher: Matcher,
    ignore_case: bool,
) Allocator.Error!?[]const []const u8 {
    const literals: []const []const u8 = switch (matcher) {
        .literal, .word => |literal| try arena.dupe([]const u8, &.{literal}),
        .literals => |literals| literals,
        .regex => |pattern| if (!ignore_case and pattern.prefilter.len > 0)
            try arena.dupe([]const u8, &.{pattern.prefilter})
        else
            return null,
    };
    if (literals.len == 0 or literals.len > LITERALS_MAX) return null;
    for (literals) |literal| {
        if (literal.len < FFF_PREFILTER_LITERAL_MIN) return null;
        if (!single_line_literal(literal) or !Searcher.fff_multi_literal(literal)) return null;
    }
    if (!ignore_case) return literals;
    const lowered = try arena.alloc([]const u8, literals.len);
    for (literals, lowered) |literal, *out| {
        for (literal) |byte| {
            if (!std.ascii.isAscii(byte)) return null;
        }
        out.* = try lower_copy(arena, literal);
    }
    return lowered;
}

/// `candidates` without each one that `indexed` lists as a text file, no hit names, and whose
/// live file is still fff's copy at `now_s`. Only removes: a hit or an indexed path that is
/// not a candidate adds nothing.
fn narrow_candidates(
    arena: Allocator,
    io: Io,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    indexed: []const fff.FileHit,
    hits: []const fff.Hit,
    now_s: i64,
) GrepError![]const CandidateFile {
    assert(indexed.len <= FFF_PREFILTER_INDEX_MAX);
    var text_files: std.hash_map.String(FffCopy) = .empty;
    try text_files.ensureTotalCapacity(arena, @intCast(indexed.len));
    for (indexed) |file| {
        if (!file.is_binary and file.size <= FFF_FILE_BYTES_MAX) text_files.putAssumeCapacity(
            file.relative_path,
            .{ .size = file.size, .modified_s = file.modified },
        );
    }
    var matched: std.hash_map.String(void) = .empty;
    try matched.ensureTotalCapacity(arena, @intCast(hits.len));
    for (hits) |hit| matched.putAssumeCapacity(hit.path, {});
    var kept: std.ArrayList(CandidateFile) = try .initCapacity(arena, candidates.len);
    for (candidates) |cand| {
        if (!matched.contains(cand.rel_path)) {
            if (text_files.get(cand.rel_path)) |copy| {
                if (try fff_copy_current(io, root_dir, cand.rel_path, copy, now_s)) continue;
            }
        }
        kept.appendAssumeCapacity(cand);
    }
    assert(kept.items.len <= candidates.len);
    return kept.items;
}

/// The size and the mtime second of the file content fff's index holds.
const FffCopy = struct { size: u64, modified_s: u64 };

/// True when the live file at `rel_path` has the size and mtime second of fff's copy and that
/// second ended FFF_SETTLE_S ago: a write fff's watcher has not read yet changes the mtime (or
/// lands in the settle window), so its file stays a candidate. Only metadata is read here;
/// the scan opens a kept file through `confine` and the read gate. A failed stat keeps it.
fn fff_copy_current(
    io: Io,
    root_dir: Io.Dir,
    rel_path: []const u8,
    copy: FffCopy,
    now_s: i64,
) GrepError!bool {
    const stat = root_dir.statFile(io, rel_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    if (stat.kind != .file or stat.size != copy.size) return false;
    const mtime_s = stat.mtime.toSeconds();
    if (mtime_s < 0 or mtime_s > now_s - FFF_SETTLE_S) return false;
    return @as(u64, @intCast(mtime_s)) == copy.modified_s;
}

const WalkFrame = struct {
    rel_dir: []const u8,
    depth: u32,
    folder: Ignore.Folder,
};

fn walk_dir(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    norm_base: []const u8,
    req: GrepRequest,
    unentered: *Unentered,
) GrepError![]const CandidateFile {
    var ignore: Ignore = .{};

    const start_abs = if (norm_base.len == 0)
        ctx.root_path
    else if (std.fs.path.isAbsolute(norm_base))
        norm_base
    else
        try std.fs.path.join(arena, &.{ ctx.root_path, norm_base });
    const in_git = try Ignore.in_repository(arena, ctx.io, start_abs);
    // The ignore files of the folders above the start apply under it, as in rg and the harness
    // walk: a search under `src` keeps out what the top `.gitignore` hides.
    var outer: Ignore.Folder = if (is_workspace_relative(norm_base))
        try ignore.above_levels(arena, ctx.io, ctx.root_path, norm_base, .folder)
    else
        .{};
    outer.git = in_git;

    var stack: std.ArrayList(WalkFrame) = .empty;
    try stack.append(arena, .{
        .rel_dir = norm_base,
        .depth = 0,
        .folder = outer,
    });

    var out: std.ArrayList(CandidateFile) = .empty;
    var dirs_visited: u32 = 0;

    while (stack.items.len > 0) {
        try check_limits(ctx);
        // A folder is walked whole or not at all, so the folders left on the stack are exactly
        // what the walk did not reach.
        if (dirs_visited >= ctx.walk_dirs_max or out.items.len >= ctx.walk_files_max) {
            try unentered.cut_at(arena, stack.items, out.items.len);
            break;
        }
        dirs_visited += 1;

        const frame = stack.pop().?;
        const target_dir = if (frame.rel_dir.len == 0) "." else frame.rel_dir;
        var dir = root_dir.openDir(ctx.io, target_dir, .{ .iterate = true }) catch |err|
            switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound => continue,
                else => {
                    unentered.unreadable += 1;
                    continue;
                },
            };
        defer dir.close(ctx.io);

        const folder = try file_query.enter_ignores(
            ctx.io,
            arena,
            &ignore,
            dir,
            frame.rel_dir,
            frame.folder,
        );

        var child_dirs: std.ArrayList([]const u8) = .empty;
        var child_files: std.ArrayList(CandidateFile) = .empty;

        var iter = dir.iterate();
        while (iter.next(ctx.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => failed: {
                unentered.unreadable += 1;
                break :failed null;
            },
        }) |entry| {
            if (entry.kind == .sym_link) continue;
            const child_rel = try join_rel(arena, frame.rel_dir, entry.name);
            const is_dir = entry.kind == .directory;

            if (ignore.leaves_out(folder.levels, child_rel, is_dir)) |why| {
                if (why == .dependency) try unentered.add(arena, child_rel);
                continue;
            }

            if (is_dir) {
                if (req.depth) |max_depth| {
                    if (frame.depth + 1 >= max_depth) continue;
                }
                try child_dirs.append(arena, child_rel);
            } else if (entry.kind == .file) {
                if (!matches_filters(child_rel, req.glob, req.ext, req.exclude)) continue;
                const file_size: u64 = if (req.resolve_mode() == .files)
                    (dir.statFile(ctx.io, entry.name, .{}) catch continue).size
                else
                    0;
                try child_files.append(arena, .{ .rel_path = child_rel, .size = file_size });
            }
        }

        std.mem.sortUnstable(CandidateFile, child_files.items, {}, candidate_less);
        try out.appendSlice(arena, child_files.items);

        std.mem.sortUnstable([]const u8, child_dirs.items, {}, path_desc);
        for (child_dirs.items) |sub_dir| {
            try stack.append(arena, .{
                .rel_dir = sub_dir,
                .depth = frame.depth + 1,
                .folder = folder,
            });
        }
    }

    std.mem.sortUnstable(CandidateFile, out.items, {}, candidate_less);
    return out.items;
}

fn candidate_less(_: void, a: CandidateFile, b: CandidateFile) bool {
    return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
}

fn path_desc(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .gt;
}

fn run_files_mode(
    arena: Allocator,
    candidates: []const CandidateFile,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) Allocator.Error!GrepResult {
    const total: u32 = @intCast(@min(candidates.len, std.math.maxInt(u32)));
    const keep = @min(candidates.len, @as(usize, max_rows));
    var rows: std.ArrayList(FileRow) = try .initCapacity(arena, keep);
    var paths: std.ArrayList([]const u8) = try .initCapacity(arena, keep);
    assert(keep <= candidates.len);

    for (candidates[0..keep]) |cand| {
        const ext = try lower_copy(arena, glob_util.extension_of(cand.rel_path));
        rows.appendAssumeCapacity(.{
            .path = cand.rel_path,
            .size = cand.size,
            .ext = ext,
        });
        paths.appendAssumeCapacity(cand.rel_path);
    }

    const rows_truncated = candidates.len > keep;
    var truncated = rows_truncated;
    const text_keep = @min(paths.items.len, @as(usize, text_max_rows));
    const text = try format_files_text(arena, paths.items[0..text_keep], total, out_budget, &truncated);
    return .{
        .mode = .files,
        .rows = .{ .files = rows.items },
        .unique_paths = paths.items,
        .total = total,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

fn lower_copy(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0) return "";
    const out = try arena.alloc(u8, text.len);
    for (text, out) |ch, *dst| dst.* = std.ascii.toLower(ch);
    return out;
}

const RawContentHit = struct {
    line: u32,
    col: u32,
    text: []const u8,
    match: []const u8,
    tag: ?[2]u8,
    before: []const ContextLine,
    after: []const ContextLine,
};

const RawFileMatches = struct {
    rel_path: []const u8,
    hit_count: u32,
    bytes: ?[]const u8,
    hits: []const RawContentHit,
};

const ContentShard = struct {
    keep_arena: std.heap.ArenaAllocator,
    files: std.ArrayList(RawFileMatches) = .empty,
    err: ?GrepError = null,

    fn init(gpa: Allocator) ContentShard {
        return .{ .keep_arena = .init(gpa) };
    }

    fn deinit(self: *ContentShard) void {
        self.keep_arena.deinit();
    }
};

fn dupe_context_lines(
    arena: Allocator,
    src: []const ContextLine,
) Allocator.Error![]const ContextLine {
    if (src.len == 0) return &.{};
    const out = try arena.alloc(ContextLine, src.len);
    for (src, 0..) |cl, i| {
        out[i] = .{ .line = cl.line, .text = try arena.dupe(u8, cl.text) };
    }
    return out;
}

fn scan_content_shard(
    shard: *ContentShard,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    slice: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    ctx_lines: u32,
    line_range: ?LineRange,
    max_rows: u32,
) void {
    scan_content_shard_inner(
        shard,
        scratch_gpa,
        ctx,
        root_dir,
        slice,
        matcher,
        ignore_case,
        ctx_lines,
        line_range,
        max_rows,
    ) catch |err| {
        shard.err = err;
    };
}

fn scan_content_shard_inner(
    shard: *ContentShard,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    slice: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    ctx_lines: u32,
    line_range: ?LineRange,
    max_rows: u32,
) GrepError!void {
    const keep = shard.keep_arena.allocator();
    var file_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer file_arena_state.deinit();
    var match_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer match_arena_state.deinit();
    var local_cache: regex.Cache = .init(scratch_gpa);
    defer local_cache.deinit();
    var collected_hits: u32 = 0;

    for (slice) |cand| {
        defer _ = file_arena_state.reset(.retain_capacity);
        const file_arena = file_arena_state.allocator();
        try check_limits(ctx);
        const bytes = (read_text(file_arena, ctx, root_dir, cand.rel_path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }) orelse continue;

        var file_hits_count: u32 = 0;
        var file_raw: std.ArrayList(RawContentHit) = .empty;

        if (matcher.can_scan_file()) {
            var scanner = FileLiteralScanner.init(bytes, matcher, ignore_case);
            var line_num: u32 = 1;
            var counted_to: usize = 0;
            while (scanner.next()) |hit| {
                line_num += @intCast(std.mem.count(u8, bytes[counted_to..hit.line_start], "\n"));
                counted_to = hit.line_start;
                if (line_range) |range| {
                    if (line_num < range.first) continue;
                    if (line_num > range.last) break;
                }
                file_hits_count +|= 1;
                if (collected_hits >= max_rows) continue;
                collected_hits += 1;
                const before = if (ctx_lines > 0)
                    try collect_context_around(
                        keep,
                        bytes,
                        hit.line_start,
                        hit.raw_end,
                        line_num,
                        ctx_lines,
                        true,
                    )
                else
                    &[_]ContextLine{};
                const after = if (ctx_lines > 0)
                    try collect_context_around(
                        keep,
                        bytes,
                        hit.line_start,
                        hit.raw_end,
                        line_num,
                        ctx_lines,
                        false,
                    )
                else
                    &[_]ContextLine{};
                const kept: KeptLine = try .of(keep, hit.line_text, hit.col - 1, hit.match_len);
                try file_raw.append(keep, .{
                    .line = line_num,
                    .col = hit.col,
                    .text = kept.text,
                    .match = kept.match,
                    .tag = kept.tag,
                    .before = before,
                    .after = after,
                });
            }
        } else {
            if (!matcher.may_match(bytes, ignore_case)) continue;
            const lines = try line_finder.split_lines(file_arena, bytes);
            const start_idx: usize = if (line_range) |r|
                @min(lines.len, @as(usize, r.first - 1))
            else
                0;
            const end_idx: usize = if (line_range) |r| @min(lines.len, @as(usize, r.last)) else lines.len;
            for (start_idx..end_idx) |idx| {
                const line_text = lines[idx];
                if ((idx & 255) == 0) try check_limits(ctx);
                defer _ = match_arena_state.reset(.retain_capacity);
                const hit_opt = match_line_first(
                    match_arena_state.allocator(),
                    line_text,
                    matcher,
                    ignore_case,
                    &local_cache,
                ) catch |err| switch (err) {
                    error.RegexTooLarge => {
                        try add_over_limit(ctx, cand.rel_path);
                        break;
                    },
                    else => |rest| return rest,
                };
                const lm = hit_opt orelse continue;
                file_hits_count +|= 1;
                if (collected_hits >= max_rows) continue;
                collected_hits += 1;
                const before = if (ctx_lines > 0)
                    try collect_context(keep, lines, idx, ctx_lines, true)
                else
                    &[_]ContextLine{};
                const after = if (ctx_lines > 0)
                    try collect_context(keep, lines, idx, ctx_lines, false)
                else
                    &[_]ContextLine{};
                const kept: KeptLine = try .of(keep, line_text, lm.col - 1, lm.match.len);
                try file_raw.append(keep, .{
                    .line = @intCast(idx + 1),
                    .col = lm.col,
                    .text = kept.text,
                    .match = kept.match,
                    .tag = kept.tag,
                    .before = before,
                    .after = after,
                });
            }
        }
        if (file_hits_count == 0) continue;
        const kept_bytes: ?[]const u8 = if (file_raw.items.len > 0)
            try keep.dupe(u8, bytes)
        else
            null;
        try shard.files.append(keep, .{
            .rel_path = cand.rel_path,
            .hit_count = file_hits_count,
            .bytes = kept_bytes,
            .hits = file_raw.items,
        });
    }
}

fn run_content_mode_parallel(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    pattern: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    ctx_lines: u32,
    line_range: ?LineRange,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    const worker_count: usize = @min(PARALLEL_WORKERS_MAX, @max(@as(usize, 2), candidates.len / 8));
    var shards: [PARALLEL_WORKERS_MAX]ContentShard = undefined;
    var inited: usize = 0;
    defer for (shards[0..inited]) |*s| s.deinit();
    for (0..worker_count) |i| {
        shards[i] = .init(scratch_gpa);
        inited += 1;
    }

    var jobs: Io.Group = .init;
    const base_chunk = candidates.len / worker_count;
    const rem = candidates.len % worker_count;
    var offset: usize = base_chunk + @intFromBool(0 < rem);
    const first_slice = candidates[0..offset];
    for (1..worker_count) |i| {
        const len = base_chunk + @intFromBool(i < rem);
        const slice = candidates[offset .. offset + len];
        offset += len;
        jobs.concurrent(ctx.io, scan_content_shard, .{
            &shards[i],
            scratch_gpa,
            ctx,
            root_dir,
            slice,
            matcher,
            ignore_case,
            ctx_lines,
            line_range,
            max_rows,
        }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => {
                scan_content_shard(
                    &shards[i],
                    scratch_gpa,
                    ctx,
                    root_dir,
                    slice,
                    matcher,
                    ignore_case,
                    ctx_lines,
                    line_range,
                    max_rows,
                );
                continue;
            },
        };
    }
    scan_content_shard(
        &shards[0],
        scratch_gpa,
        ctx,
        root_dir,
        first_slice,
        matcher,
        ignore_case,
        ctx_lines,
        line_range,
        max_rows,
    );
    jobs.await(ctx.io) catch |err| switch (err) {
        error.Canceled => {
            ctx.io.recancel();
            return error.Canceled;
        },
    };
    for (shards[0..worker_count]) |s| {
        if (s.err) |e| return e;
    }

    var rows: std.ArrayList(ContentRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var total_hits: u32 = 0;
    var truncated = false;
    var defs_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer defs_arena_state.deinit();

    for (shards[0..worker_count]) |*s| {
        for (s.files.items) |fm| {
            total_hits +|= fm.hit_count;
            try unique.append(arena, fm.rel_path);
            if (rows.items.len >= max_rows) {
                truncated = true;
                continue;
            }
            defer _ = defs_arena_state.reset(.retain_capacity);
            const entries: []const read_defs.Entry = if (fm.bytes) |b|
                (try extract_entries(
                    defs_arena_state.allocator(),
                    ctx.finder,
                    fm.rel_path,
                    b,
                )) orelse &.{}
            else
                &.{};
            for (fm.hits) |h| {
                if (rows.items.len >= max_rows) {
                    truncated = true;
                    break;
                }
                var sym_name: ?[]const u8 = null;
                var enc_type: ?[]const u8 = null;
                var sym_kind: ?[]const u8 = null;
                if (read_defs.innermost(entries, h.line, false)) |enc| {
                    sym_name = try arena.dupe(u8, enc.name);
                    sym_kind = @tagName(enc.kind);
                    if (enclosing_type_of(entries, h.line, enc)) |et| {
                        enc_type = try arena.dupe(u8, et);
                    }
                }
                assert(h.col >= 1);
                const role = hit_role.of(
                    fm.rel_path,
                    h.text,
                    match_offset(h.text, h.match) orelse (h.col - 1),
                    entries,
                    sym_name orelse "",
                    h.line,
                );
                const dup_text = try arena.dupe(u8, h.text);
                const m_start = match_offset(h.text, h.match) orelse dup_text.len;
                const m_end = @min(dup_text.len, m_start + h.match.len);
                try rows.append(arena, .{
                    .path = fm.rel_path,
                    .line = h.line,
                    .col = h.col,
                    .text = dup_text,
                    .match = dup_text[m_start..m_end],
                    .tag = h.tag,
                    .symbol = sym_name,
                    .enclosing_type = enc_type,
                    .kind = sym_kind,
                    .role = role,
                    .before = try dupe_context_lines(arena, h.before),
                    .after = try dupe_context_lines(arena, h.after),
                });
            }
            if (fm.hit_count > fm.hits.len) truncated = true;
        }
    }

    const rows_truncated = truncated or rows.items.len < total_hits;
    const text_keep = @min(rows.items.len, @as(usize, text_max_rows));
    const text = try format_content_text(
        arena,
        pattern,
        rows.items[0..text_keep],
        total_hits,
        unique.items.len,
        ctx_lines,
        out_budget,
        &truncated,
    );
    return .{
        .mode = .content,
        .rows = .{ .content = rows.items },
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

fn run_content_mode(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    req: GrepRequest,
    matcher: Matcher,
    ignore_case: bool,
    regex_cache: *regex.Cache,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    const pattern = req.pattern.?;
    const ctx_lines = @min(req.context, CONTEXT_MAX);
    const line_range = req.lines;
    if (resolve_multiline(req, pattern)) {
        return run_multiline_mode(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            candidates,
            req,
            ignore_case,
            regex_cache,
            max_rows,
            text_max_rows,
            out_budget,
        );
    }
    const has_captures = req.regex and pattern_has_capture_group(pattern);
    if (!req.extract and req.kinds.is_all() and !has_captures and
        candidates.len >= PARALLEL_FILES_MIN)
    {
        return run_content_mode_parallel(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            candidates,
            pattern,
            matcher,
            ignore_case,
            ctx_lines,
            line_range,
            max_rows,
            text_max_rows,
            out_budget,
        );
    }
    var rows: std.ArrayList(ContentRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var seen_paths: std.hash_map.String(void) = .empty;
    var total_hits: u32 = 0;
    var truncated = false;
    var file_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer file_arena_state.deinit();
    var match_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer match_arena_state.deinit();
    for (candidates) |cand| {
        defer _ = file_arena_state.reset(.retain_capacity);
        const file_arena = file_arena_state.allocator();
        try check_limits(ctx);
        const bytes = (read_text(file_arena, ctx, root_dir, cand.rel_path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }) orelse continue;
        var entries_opt: ?[]const read_defs.Entry = null;
        var defs_computed = false;
        var classifier: TreeClassifier = .{};
        var tree_built = false;
        defer classifier.deinit();

        if (!req.extract and req.kinds.is_all() and !has_captures and matcher.can_scan_file()) {
            var scanner = FileLiteralScanner.init(bytes, matcher, ignore_case);
            var line_num: u32 = 1;
            var counted_to: usize = 0;
            while (scanner.next()) |hit| {
                line_num += @intCast(std.mem.count(u8, bytes[counted_to..hit.line_start], "\n"));
                counted_to = hit.line_start;
                if (line_range) |range| {
                    if (line_num < range.first) continue;
                    if (line_num > range.last) break;
                }
                total_hits +|= 1;
                const seen = try seen_paths.getOrPut(arena, cand.rel_path);
                if (!seen.found_existing) {
                    try unique.append(arena, cand.rel_path);
                }
                if (rows.items.len >= max_rows) {
                    truncated = true;
                    continue;
                }
                if (!defs_computed) {
                    defs_computed = true;
                    entries_opt = try extract_entries(file_arena, ctx.finder, cand.rel_path, bytes);
                }
                var sym_name: ?[]const u8 = null;
                var enc_type: ?[]const u8 = null;
                var sym_kind: ?[]const u8 = null;
                const entries = entries_opt orelse &.{};
                if (read_defs.innermost(entries, line_num, false)) |enc| {
                    sym_name = try arena.dupe(u8, enc.name);
                    sym_kind = @tagName(enc.kind);
                    if (enclosing_type_of(entries, line_num, enc)) |et| {
                        enc_type = try arena.dupe(u8, et);
                    }
                }
                assert(hit.col >= 1);
                const role = hit_role.of(
                    cand.rel_path,
                    hit.line_text,
                    hit.col - 1,
                    entries,
                    sym_name orelse "",
                    line_num,
                );
                const before = if (ctx_lines > 0)
                    try collect_context_around(
                        arena,
                        bytes,
                        hit.line_start,
                        hit.raw_end,
                        line_num,
                        ctx_lines,
                        true,
                    )
                else
                    &[_]ContextLine{};
                const after = if (ctx_lines > 0)
                    try collect_context_around(
                        arena,
                        bytes,
                        hit.line_start,
                        hit.raw_end,
                        line_num,
                        ctx_lines,
                        false,
                    )
                else
                    &[_]ContextLine{};
                const kept: KeptLine = try .of(arena, hit.line_text, hit.col - 1, hit.match_len);
                try rows.append(arena, .{
                    .path = cand.rel_path,
                    .line = line_num,
                    .col = hit.col,
                    .text = kept.text,
                    .match = kept.match,
                    .tag = kept.tag,
                    .symbol = sym_name,
                    .enclosing_type = enc_type,
                    .kind = sym_kind,
                    .role = role,
                    .before = before,
                    .after = after,
                });
            }
            continue;
        }

        if (!matcher.may_match(bytes, ignore_case)) continue;
        const lines = try line_finder.split_lines(file_arena, bytes);
        const start_idx: usize = if (line_range) |r|
            @min(lines.len, @as(usize, r.first - 1))
        else
            0;
        const end_idx: usize = if (line_range) |r| @min(lines.len, @as(usize, r.last)) else lines.len;
        for (start_idx..end_idx) |idx| {
            const line_text = lines[idx];
            if ((idx & 255) == 0) try check_limits(ctx);
            defer _ = match_arena_state.reset(.retain_capacity);
            var line_matches: std.ArrayList(LineMatch) = .empty;
            match_line_rich(
                match_arena_state.allocator(),
                line_text,
                matcher,
                ignore_case,
                regex_cache,
                req.extract,
                &line_matches,
            ) catch |err| switch (err) {
                error.RegexTooLarge => {
                    try add_over_limit(ctx, cand.rel_path);
                    break;
                },
                else => |rest| return rest,
            };
            if (line_matches.items.len == 0) continue;

            const line_num: u32 = @intCast(idx + 1);
            const line_byte_off: usize = if (line_text.len > 0)
                @intFromPtr(line_text.ptr) - @intFromPtr(bytes.ptr)
            else
                0;
            if (!req.kinds.is_all() and !tree_built) {
                tree_built = true;
                classifier = TreeClassifier.init(cand.rel_path, bytes);
            }

            for (line_matches.items) |lm| {
                if (!defs_computed) {
                    defs_computed = true;
                    entries_opt = try extract_entries(file_arena, ctx.finder, cand.rel_path, bytes);
                }
                var sym_name: ?[]const u8 = null;
                var enc_type: ?[]const u8 = null;
                var sym_kind: ?[]const u8 = null;
                const entries = entries_opt orelse &.{};
                if (read_defs.innermost(entries, line_num, false)) |enc| {
                    sym_name = try arena.dupe(u8, enc.name);
                    sym_kind = @tagName(enc.kind);
                    if (enclosing_type_of(entries, line_num, enc)) |et| {
                        enc_type = try arena.dupe(u8, et);
                    }
                }
                assert(lm.col >= 1);
                const role = hit_role.of(
                    cand.rel_path,
                    line_text,
                    lm.col - 1,
                    entries,
                    sym_name orelse "",
                    line_num,
                );
                if (!req.kinds.is_all()) {
                    const syntax_kind = classifier.classify(line_byte_off + (lm.col - 1)) orelse
                        role_to_syntax_kind(role);
                    if (!req.kinds.allows(syntax_kind)) continue;
                }

                total_hits +|= 1;
                const seen = try seen_paths.getOrPut(arena, cand.rel_path);
                if (!seen.found_existing) {
                    try unique.append(arena, cand.rel_path);
                }
                if (rows.items.len >= max_rows) {
                    truncated = true;
                    continue;
                }
                const before = if (ctx_lines > 0)
                    try collect_context(arena, lines, idx, ctx_lines, true)
                else
                    &[_]ContextLine{};
                const after = if (ctx_lines > 0)
                    try collect_context(arena, lines, idx, ctx_lines, false)
                else
                    &[_]ContextLine{};
                const kept: KeptLine = try .of(arena, line_text, lm.col - 1, lm.match.len);
                const dup_caps = try dupe_captures(arena, lm.captures);
                try rows.append(arena, .{
                    .path = cand.rel_path,
                    .line = line_num,
                    .col = lm.col,
                    .text = kept.text,
                    .match = kept.match,
                    .tag = kept.tag,
                    .captures = dup_caps,
                    .symbol = sym_name,
                    .enclosing_type = enc_type,
                    .kind = sym_kind,
                    .role = role,
                    .before = before,
                    .after = after,
                });
            }
        }
    }
    const rows_truncated = truncated or rows.items.len < total_hits;
    const text_keep = @min(rows.items.len, @as(usize, text_max_rows));
    const text = try format_content_text(
        arena,
        pattern,
        rows.items[0..text_keep],
        total_hits,
        unique.items.len,
        ctx_lines,
        out_budget,
        &truncated,
    );
    return .{
        .mode = .content,
        .rows = .{ .content = rows.items },
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

const CountShard = struct {
    keep_arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(CountRow) = .empty,
    total_hits: u32 = 0,
    err: ?GrepError = null,

    fn init(gpa: Allocator) CountShard {
        return .{ .keep_arena = .init(gpa) };
    }

    fn deinit(self: *CountShard) void {
        self.keep_arena.deinit();
    }
};

fn scan_count_shard(
    shard: *CountShard,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    slice: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    line_range: ?LineRange,
) void {
    scan_count_shard_inner(
        shard,
        scratch_gpa,
        ctx,
        root_dir,
        slice,
        matcher,
        ignore_case,
        line_range,
    ) catch |err| {
        shard.err = err;
    };
}

fn scan_count_shard_inner(
    shard: *CountShard,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    slice: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    line_range: ?LineRange,
) GrepError!void {
    const keep = shard.keep_arena.allocator();
    var file_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer file_arena_state.deinit();
    var match_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer match_arena_state.deinit();
    var local_cache: regex.Cache = .init(scratch_gpa);
    defer local_cache.deinit();

    for (slice) |cand| {
        defer _ = file_arena_state.reset(.retain_capacity);
        const file_arena = file_arena_state.allocator();
        try check_limits(ctx);
        const bytes = (read_text(file_arena, ctx, root_dir, cand.rel_path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }) orelse continue;
        var file_hits: u32 = 0;
        if (matcher.can_scan_file()) {
            var scanner = FileLiteralScanner.init(bytes, matcher, ignore_case);
            if (line_range) |range| {
                var line_num: u32 = 1;
                var counted_to: usize = 0;
                while (scanner.next()) |hit| {
                    line_num += @intCast(
                        std.mem.count(u8, bytes[counted_to..hit.line_start], "\n"),
                    );
                    counted_to = hit.line_start;
                    if (line_num < range.first) continue;
                    if (line_num > range.last) break;
                    file_hits += 1;
                }
            } else {
                while (scanner.next() != null) file_hits += 1;
            }
        } else {
            if (!matcher.may_match(bytes, ignore_case)) continue;
            const lines = try line_finder.split_lines(file_arena, bytes);
            const start_idx: usize = if (line_range) |r|
                @min(lines.len, @as(usize, r.first - 1))
            else
                0;
            const end_idx: usize = if (line_range) |r| @min(lines.len, @as(usize, r.last)) else lines.len;
            for (start_idx..end_idx) |idx| {
                const line_text = lines[idx];
                if ((idx & 255) == 0) try check_limits(ctx);
                defer _ = match_arena_state.reset(.retain_capacity);
                const col_opt = match_line(
                    match_arena_state.allocator(),
                    line_text,
                    matcher,
                    ignore_case,
                    &local_cache,
                ) catch |err| switch (err) {
                    error.RegexTooLarge => {
                        try add_over_limit(ctx, cand.rel_path);
                        break;
                    },
                    else => |rest| return rest,
                };
                if (col_opt != null) file_hits += 1;
            }
        }
        if (file_hits == 0) continue;
        shard.total_hits +|= file_hits;
        try shard.rows.append(keep, .{ .path = cand.rel_path, .count = file_hits });
    }
}

fn run_count_mode_parallel(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    line_range: ?LineRange,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    const worker_count: usize = @min(PARALLEL_WORKERS_MAX, @max(@as(usize, 2), candidates.len / 8));
    var shards: [PARALLEL_WORKERS_MAX]CountShard = undefined;
    var inited: usize = 0;
    defer for (shards[0..inited]) |*s| s.deinit();
    for (0..worker_count) |i| {
        shards[i] = .init(scratch_gpa);
        inited += 1;
    }

    var jobs: Io.Group = .init;
    const base_chunk = candidates.len / worker_count;
    const rem = candidates.len % worker_count;
    var offset: usize = base_chunk + @intFromBool(0 < rem);
    const first_slice = candidates[0..offset];
    for (1..worker_count) |i| {
        const len = base_chunk + @intFromBool(i < rem);
        const slice = candidates[offset .. offset + len];
        offset += len;
        jobs.concurrent(ctx.io, scan_count_shard, .{
            &shards[i],
            scratch_gpa,
            ctx,
            root_dir,
            slice,
            matcher,
            ignore_case,
            line_range,
        }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => {
                scan_count_shard(
                    &shards[i],
                    scratch_gpa,
                    ctx,
                    root_dir,
                    slice,
                    matcher,
                    ignore_case,
                    line_range,
                );
                continue;
            },
        };
    }
    scan_count_shard(
        &shards[0],
        scratch_gpa,
        ctx,
        root_dir,
        first_slice,
        matcher,
        ignore_case,
        line_range,
    );
    jobs.await(ctx.io) catch |err| switch (err) {
        error.Canceled => {
            ctx.io.recancel();
            return error.Canceled;
        },
    };
    for (shards[0..worker_count]) |s| {
        if (s.err) |e| return e;
    }

    var rows: std.ArrayList(CountRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var total_hits: u32 = 0;
    var truncated = false;
    for (shards[0..worker_count]) |s| {
        total_hits +|= s.total_hits;
        for (s.rows.items) |row| {
            try unique.append(arena, row.path);
            if (rows.items.len < max_rows) {
                try rows.append(arena, row);
            } else {
                truncated = true;
            }
        }
    }

    const rows_truncated = truncated;
    const text_keep = @min(rows.items.len, @as(usize, text_max_rows));
    const text = try format_count_text(
        arena,
        rows.items[0..text_keep],
        total_hits,
        unique.items.len,
        out_budget,
        &truncated,
    );
    return .{
        .mode = .count,
        .rows = .{ .count = rows.items },
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

fn run_count_mode(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    matcher: Matcher,
    ignore_case: bool,
    line_range: ?LineRange,
    regex_cache: *regex.Cache,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    if (candidates.len >= PARALLEL_FILES_MIN) {
        return run_count_mode_parallel(
            arena,
            scratch_gpa,
            ctx,
            root_dir,
            candidates,
            matcher,
            ignore_case,
            line_range,
            max_rows,
            text_max_rows,
            out_budget,
        );
    }
    var rows: std.ArrayList(CountRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var total_hits: u32 = 0;
    var truncated = false;
    var file_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer file_arena_state.deinit();
    var match_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer match_arena_state.deinit();
    for (candidates) |cand| {
        const file_arena = file_arena_state.allocator();
        try check_limits(ctx);
        const bytes = (read_text(file_arena, ctx, root_dir, cand.rel_path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }) orelse continue;
        var file_hits: u32 = 0;
        if (matcher.can_scan_file()) {
            var scanner = FileLiteralScanner.init(bytes, matcher, ignore_case);
            if (line_range) |range| {
                var line_num: u32 = 1;
                var counted_to: usize = 0;
                while (scanner.next()) |hit| {
                    line_num += @intCast(
                        std.mem.count(u8, bytes[counted_to..hit.line_start], "\n"),
                    );
                    counted_to = hit.line_start;
                    if (line_num < range.first) continue;
                    if (line_num > range.last) break;
                    file_hits += 1;
                }
            } else {
                while (scanner.next() != null) file_hits += 1;
            }
        } else {
            // A file with none of the literals has no matching line: skip the split and the lines.
            if (!matcher.may_match(bytes, ignore_case)) continue;

            const lines = try line_finder.split_lines(file_arena, bytes);
            const start_idx: usize = if (line_range) |r|
                @min(lines.len, @as(usize, r.first - 1))
            else
                0;
            const end_idx: usize = if (line_range) |r| @min(lines.len, @as(usize, r.last)) else lines.len;
            for (start_idx..end_idx) |idx| {
                const line_text = lines[idx];
                if ((idx & 255) == 0) try check_limits(ctx);
                defer _ = match_arena_state.reset(.retain_capacity);
                const col_opt = match_line(
                    match_arena_state.allocator(),
                    line_text,
                    matcher,
                    ignore_case,
                    regex_cache,
                ) catch |err| switch (err) {
                    error.RegexTooLarge => {
                        try add_over_limit(ctx, cand.rel_path);
                        break;
                    },
                    else => |rest| return rest,
                };
                if (col_opt != null) file_hits += 1;
            }
        }
        if (file_hits == 0) continue;

        total_hits +|= file_hits;
        try unique.append(arena, cand.rel_path);
        if (rows.items.len < max_rows) {
            try rows.append(arena, .{ .path = cand.rel_path, .count = file_hits });
        } else {
            truncated = true;
        }
    }

    const rows_truncated = truncated;
    const text_keep = @min(rows.items.len, @as(usize, text_max_rows));
    const text = try format_count_text(
        arena,
        rows.items[0..text_keep],
        total_hits,
        unique.items.len,
        out_budget,
        &truncated,
    );
    return .{
        .mode = .count,
        .rows = .{ .count = rows.items },
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

/// Opens the regular file at `rel_path` for a search; null when it does not open or the read
/// gate closes it. The gate checks the path of the open file, not the name: the name can lead
/// to another file than the one the gate saw, through a `..` behind a link or a link that
/// changed since.
fn open_allowed(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    rel_path: []const u8,
) (Allocator.Error || error{Canceled})!?Io.File {
    const file = confine.open_regular_path(ctx.io, root_dir, rel_path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Refused => {
            _ = try skip_file(ctx, rel_path, .unreadable, 0);
            return null;
        },
        else => return null,
    };
    var allowed = false;
    defer if (!allowed) file.close(ctx.io);
    const gate = ctx.allows_read orelse {
        allowed = true;
        return file;
    };
    var real_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = file.realPath(ctx.io, &real_buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    const real = real_buffer[0..real_len];
    // The gate passed this very path when it filtered the candidates.
    allowed = is_joined_path(real, ctx.root_path, rel_path) or try gate.allows(arena, real);
    return if (allowed) file else null;
}

/// Whether `path` is `root` and `rel_path` with one separator between them.
fn is_joined_path(path: []const u8, root: []const u8, rel_path: []const u8) bool {
    return path.len == root.len + 1 + rel_path.len and
        std.mem.startsWith(u8, path, root) and
        std.fs.path.isSep(path[root.len]) and
        std.mem.endsWith(u8, path, rel_path);
}

/// The text of the file at `rel_path`, or null when the search leaves it out. A binary file and
/// a file over FILE_BYTES_MAX go to `ctx.skips` with the reason.
fn read_text(
    arena: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    rel_path: []const u8,
) (Allocator.Error || error{ Canceled, IoError })!?[]const u8 {
    const io = ctx.io;
    var file = try open_allowed(arena, ctx, root_dir, rel_path) orelse return null;
    defer file.close(io);

    const st = file.stat(io) catch return null;
    if (ctx.stamps) |stamps| try stamps.add(io, rel_path, st);
    if (st.size > FILE_BYTES_MAX) {
        var probe: [BINARY_PROBE_BYTES]u8 = undefined;
        const got = file.readPositionalAll(io, &probe, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return skip_file(ctx, rel_path, .unreadable, st.size),
        };
        const binary = std.mem.findScalar(u8, probe[0..got], 0) != null;
        return skip_file(ctx, rel_path, if (binary) .binary else .too_large, st.size);
    }

    var reader_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return skip_file(ctx, rel_path, .too_large, st.size),
            error.ReadFailed => {
                if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
                return skip_file(ctx, rel_path, .unreadable, st.size);
            },
        };
    const probe = bytes[0..@min(bytes.len, BINARY_PROBE_BYTES)];
    if (std.mem.findScalar(u8, probe, 0) != null) {
        return skip_file(ctx, rel_path, .binary, st.size);
    }
    if (ctx.stamps) |stamps| {
        if (stamps.checks_after) stamps.check_after(io, rel_path, file.stat(io) catch null);
    }
    return bytes;
}

/// The tests inside each file, by its path. A file that no syntax tree describes, or that changed
/// since the search, has no entry.
pub const BlockMap = std.StringHashMapUnmanaged(TestBlocks);

/// Whether a file of this language can have a test inside a source file.
fn has_test_form(path: []const u8) bool {
    const builtin = universal.language_for_path(path).builtin orelse return false;
    return TestBlocks.form_of(builtin) != null;
}

/// The tests inside `files`, for the rows of a script that reads `test_block`. Only a file of a
/// language with a test form inside a source file is parsed.
pub fn test_blocks_of(
    arena: Allocator,
    given_ctx: *const GrepContext,
    files: *const RowFiles,
) GrepError!BlockMap {
    const paths = files.keys();
    var stamps: StampLog = .{
        .gpa = given_ctx.scratch_gpa orelse std.heap.smp_allocator,
        .checks_after = true,
    };
    defer stamps.deinit();
    var read_ctx = given_ctx.*;
    read_ctx.stamps = &stamps;
    const ctx: *const GrepContext = &read_ctx;
    var map: BlockMap = .empty;
    try map.ensureTotalCapacity(arena, @intCast(paths.len));
    var parsed: std.ArrayList([]const u8) = .empty;
    for (paths) |path| {
        if (has_test_form(path)) {
            try parsed.append(arena, path);
        } else {
            map.putAssumeCapacity(path, .{ .known = true, .ranges = &.{} });
        }
    }
    if (parsed.items.len == 0) return map;
    var root_dir = Io.Dir.openDirAbsolute(ctx.io, ctx.root_path, .{}) catch return map;
    defer root_dir.close(ctx.io);

    const results = try arena.alloc(TestBlocks, parsed.items.len);
    @memset(results, .unknown);
    const parallel = parsed.items.len >= PARALLEL_WORKERS_MAX;
    const worker_count: usize = if (parallel) PARALLEL_WORKERS_MAX else 1;
    var workers: [PARALLEL_WORKERS_MAX]BlockWorker = undefined;
    var next: std.atomic.Value(usize) = .init(0);
    for (workers[0..worker_count]) |*worker| worker.* = .{
        .arena = .init(ctx.scratch_gpa orelse std.heap.smp_allocator),
        .ctx = ctx,
        .root_dir = root_dir,
        .paths = parsed.items,
        .results = results,
        .next = &next,
    };
    defer for (workers[0..worker_count]) |*worker| worker.arena.deinit();
    if (parallel) {
        var group: Io.Group = .init;
        for (workers[0..worker_count]) |*worker| group.async(ctx.io, BlockWorker.run, .{worker});
        try group.await(ctx.io);
    } else {
        workers[0].run();
    }
    for (workers[0..worker_count]) |worker| if (worker.failed) |err| return err;
    try check_limits(ctx);
    for (parsed.items, results) |path, blocks| {
        if (!blocks.known) continue;
        // The line numbers of the rows belong to the text that the search read.
        const searched = files.get(path).?.stamp orelse continue;
        if (!std.meta.eql(searched, stamps.files.get(path) orelse continue)) continue;
        map.putAssumeCapacity(path, .{
            .known = true,
            .ranges = try arena.dupe(TestBlocks.Range, blocks.ranges),
        });
    }
    return map;
}

const BlockWorker = struct {
    arena: std.heap.ArenaAllocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    paths: []const []const u8,
    results: []TestBlocks,
    next: *std.atomic.Value(usize),
    failed: ?GrepError = null,

    fn run(worker: *BlockWorker) void {
        var parser: universal.ReusedParser = .{};
        defer parser.deinit();
        const gpa = worker.arena.child_allocator;
        var source_arena: std.heap.ArenaAllocator = .init(gpa);
        defer source_arena.deinit();
        for (0..worker.paths.len) |_| {
            const index = worker.next.fetchAdd(1, .monotonic);
            if (index >= worker.paths.len) return;
            _ = source_arena.reset(.retain_capacity);
            worker.results[index] = worker.blocks(
                &parser,
                source_arena.allocator(),
                worker.paths[index],
            ) catch |err| {
                worker.failed = err;
                return;
            };
        }
    }

    fn blocks(
        worker: *BlockWorker,
        parser: *universal.ReusedParser,
        scratch: Allocator,
        path: []const u8,
    ) GrepError!TestBlocks {
        try check_limits(worker.ctx);
        const builtin = universal.language_for_path(path).builtin orelse return .unknown;
        const text = read_text(scratch, worker.ctx, worker.root_dir, path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => return .unknown,
            };
        const source = text orelse return .unknown;
        const tree = parser.parse(builtin, source, null) orelse return .unknown;
        defer ts.ts_tree_delete(tree);
        return .find(worker.arena.allocator(), builtin, tree, source);
    }
};

/// Records that the matches of `path` are not known: a text in it needs too much regex work.
fn add_over_limit(ctx: *const GrepContext, path: []const u8) Allocator.Error!void {
    if (ctx.skips) |skips| try skips.add_over_limit(ctx.io, path);
}

fn skip_file(
    ctx: *const GrepContext,
    path: []const u8,
    reason: SkipReason,
    bytes: u64,
) Allocator.Error!?[]const u8 {
    if (ctx.skips) |skips| try skips.add(ctx.io, path, .{ .reason = reason, .bytes = bytes });
    return null;
}

/// Adds to `result` the matches in the files that the text scan left out and `req` asks for, and
/// renders the text again. A binary file gives one row for each match, a huge text file one for
/// each line as a small one.
fn add_left_out(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    req: GrepRequest,
    pattern: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    regex_cache: *regex.Cache,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
    result: *GrepResult,
) GrepError!void {
    const skips = ctx.skips.?;
    const files = try skips.wanted_paths(arena, req);
    if (files.len == 0) return;
    for (files) |path| {
        if (skips.files.get(path).?.reason != .too_large) continue;
        const field: RequestField = if (resolve_multiline(req, pattern))
            .multiline
        else if (!req.kinds.is_all())
            .kinds
        else
            break;
        return fail_invalid(.{ .needs_whole_file = .{ .field = field, .path = path } });
    }
    var row_bytes: usize = HUGE_ROW_BYTES_MAX;
    const window = try scratch_gpa.alloc(u8, BINARY_WINDOW_BYTES);
    defer scratch_gpa.free(window);
    var match_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer match_arena_state.deinit();

    var content: std.ArrayList(ContentRow) = .empty;
    var counts: std.ArrayList(CountRow) = .empty;
    switch (result.rows) {
        .content => |items| try content.appendSlice(arena, items),
        .count => |items| try counts.appendSlice(arena, items),
        .files => unreachable,
    }
    var unique: std.ArrayList([]const u8) = .empty;
    try unique.appendSlice(arena, result.unique_paths);
    var dropped = result.rows_truncated;
    for (files) |path| {
        var scan: BinaryScan = .{
            .arena = arena,
            .match_arena = &match_arena_state,
            .path = path,
            .matcher = matcher,
            .ignore_case = ignore_case,
            .regex_cache = regex_cache,
            .rows = if (result.mode == .content) &content else null,
            .max_rows = max_rows,
        };
        if (skips.files.get(path).?.reason == .too_large) {
            var huge: HugeScan = .{
                .runs = scan,
                .extract = req.extract and result.mode == .content,
                .lines = req.lines,
                .context = if (result.mode == .content) req.context else 0,
                .row_bytes = &row_bytes,
            };
            try huge.run(ctx, root_dir, window);
            scan.hits = huge.runs.hits;
        } else {
            try scan.run(ctx, root_dir, window);
        }
        if (scan.hits == 0) continue;
        result.total +|= scan.hits;
        try unique.append(arena, path);
        if (result.mode == .count) {
            if (counts.items.len < max_rows) {
                try counts.append(arena, .{ .path = path, .count = scan.hits });
            } else dropped = true;
        }
    }
    result.unique_paths = unique.items;
    result.truncated = false;
    switch (result.mode) {
        .content => {
            result.rows = .{ .content = content.items };
            result.rows_truncated = dropped or content.items.len < result.total;
            result.text = try format_content_text(
                arena,
                pattern,
                content.items[0..@min(content.items.len, @as(usize, text_max_rows))],
                result.total,
                unique.items.len,
                req.context,
                out_budget,
                &result.truncated,
            );
        },
        .count => {
            result.rows = .{ .count = counts.items };
            result.rows_truncated = dropped;
            result.text = try format_count_text(
                arena,
                counts.items[0..@min(counts.items.len, @as(usize, text_max_rows))],
                result.total,
                unique.items.len,
                out_budget,
                &result.truncated,
            );
        },
        .files => unreachable,
    }
    result.truncated = result.truncated or result.rows_truncated;
}

/// The search of one binary or large file, a window at a time. The unit of a match is a run of
/// valid UTF-8 with no control byte, as `strings` shows it.
const BinaryScan = struct {
    arena: Allocator,
    /// Holds the matches of one run; reset after each run.
    match_arena: *std.heap.ArenaAllocator,
    path: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    regex_cache: *regex.Cache,
    /// Null counts only.
    rows: ?*std.ArrayList(ContentRow),
    max_rows: u32,
    hits: u32 = 0,
    /// The line of window byte `line_at`: one more than the newlines before it.
    line: u32 = 1,
    line_at: usize = 0,
    /// `HugeScan` searches a part of one line: its bytes before the window. The rows then give
    /// the column in the line, and `once` ends the run after its first match.
    col_base: ?u64 = null,
    once: bool = false,
    /// Most bytes of a run that one pass of the matcher reads. A pattern too large for a pass
    /// halves it.
    part_max: usize = BINARY_WINDOW_BYTES,
    /// The last match reached the end of its part: a match that goes on there is the same one.
    filled: bool = false,

    /// Where the search goes on: the next window starts at `keep`, and its matches at `from`.
    /// The bytes between are the context of `\b` and of a lookbehind.
    const Resume = struct { keep: usize, from: usize };

    fn run(
        scan: *BinaryScan,
        ctx: *const GrepContext,
        root_dir: Io.Dir,
        window: []u8,
    ) GrepError!void {
        assert(window.len > 2 * BINARY_CARRY_BYTES);
        // A file that closed or went away since the text scan is left out, as there.
        var file = try open_allowed(
            scan.match_arena.allocator(),
            ctx,
            root_dir,
            scan.path,
        ) orelse return;
        defer file.close(ctx.io);
        var reader_buf: [8192]u8 = undefined;
        var reader = file.reader(ctx.io, &reader_buf);
        var held: usize = 0;
        var from: usize = 0;
        while (true) {
            try check_limits(ctx);
            const got = reader.interface.readSliceShort(window[held..]) catch {
                if (reader.err) |err| if (err == error.Canceled) return error.Canceled;
                return error.IoError;
            };
            const bytes = window[0 .. held + got];
            const at_end = bytes.len < window.len;
            const next = try scan.scan_window(ctx, bytes, from, at_end);
            if (at_end) return;
            assert(next.keep <= next.from);
            assert(next.keep > 0 or next.from > from);
            scan.count_lines(bytes, next.keep);
            scan.line_at -= next.keep;
            from = next.from - next.keep;
            held = bytes.len - next.keep;
            std.mem.copyForwards(u8, window[0..held], bytes[next.keep..]);
        }
    }

    /// Finds the matches that start at or after `from`. A run that the end of the window cuts
    /// goes to the next window; only a run longer than a window is searched in parts.
    fn scan_window(
        scan: *BinaryScan,
        ctx: *const GrepContext,
        bytes: []const u8,
        from: usize,
        at_end: bool,
    ) GrepError!Resume {
        if (!scan.matcher.may_match(bytes, scan.ignore_case)) {
            scan.filled = false;
            const tail = tail_start(bytes);
            if (at_end or tail > from) return .{ .keep = tail, .from = tail };
            const carry = align_start(bytes, bytes.len - BINARY_CARRY_BYTES, bytes.len);
            return resume_in_run(bytes, tail, @max(from, carry));
        }
        var pos: usize = 0;
        while (next_text_run(bytes, pos)) |text_run| {
            pos = text_run.end;
            // The end can also cut a character of up to 4 bytes.
            const cut = !at_end and text_run.end + 4 > bytes.len;
            if (cut and text_run.start > from) {
                return .{ .keep = text_run.start, .from = text_run.start };
            }
            const first = @max(text_run.start, from);
            const next = try scan.scan_run(ctx, bytes, text_run, first, cut);
            if (cut) return resume_in_run(bytes, text_run.start, next);
        }
        const tail = bytes.len - @min(bytes.len, 3);
        return .{ .keep = tail, .from = tail };
    }

    fn resume_in_run(bytes: []const u8, run_start: usize, from: usize) Resume {
        const keep = @max(run_start, from -| BINARY_CONTEXT_BYTES);
        return .{ .keep = align_start(bytes, keep, from), .from = from };
    }

    /// Adds the matches of the run from `first` on. Gives the end of the run, or for a run that
    /// the window cuts (`cut`) where the next window must search on.
    fn scan_run(
        scan: *BinaryScan,
        ctx: *const GrepContext,
        bytes: []const u8,
        text_run: TextRun,
        first: usize,
        cut: bool,
    ) GrepError!usize {
        const run_bytes = bytes[0..text_run.end];
        var from = first;
        while (from < text_run.end) {
            try check_limits(ctx);
            defer _ = scan.match_arena.reset(.retain_capacity);
            const part_end = align_end(run_bytes, @min(run_bytes.len, from + scan.part_max), from);
            const last = part_end == text_run.end and !cut;
            var matches: std.ArrayList(LineMatch) = .empty;
            match_from(
                scan.match_arena.allocator(),
                bytes[text_run.start..part_end],
                from - text_run.start,
                scan.matcher,
                scan.ignore_case,
                scan.regex_cache,
                BINARY_PASS_MATCHES,
                &matches,
            ) catch |err| switch (err) {
                error.MatchLimit => {
                    if (scan.part_max <= BINARY_PART_BYTES_MIN) {
                        last_error_detail.set(error.RegexTooLarge, scan.path, scan.path);
                        return error.RegexTooLarge;
                    }
                    scan.part_max /= 2;
                    continue;
                },
                else => |other| return other,
            };
            const goes_on = scan.filled;
            scan.filled = false;
            var next = from;
            const unsettled: ?usize = for (matches.items) |found| {
                const start = text_run.start + found.col - 1;
                const end = start + found.match.len;
                // More text can change a match near the end of a part: the next part finds it.
                if (!last and start > from and end + BINARY_CONTEXT_BYTES > part_end) break start;
                next = end;
                if (found.match.len == 0 and !scan.once) continue;
                if (!last and end == part_end) scan.filled = true;
                if (!(goes_on and start == from)) {
                    try scan.add(bytes, text_run, start, found);
                    if (scan.once) return text_run.end;
                }
            } else null;
            if (unsettled) |start| {
                next = start;
            } else if (matches.items.len == BINARY_PASS_MATCHES) {
                assert(next > from);
                from = next;
                continue;
            } else {
                if (last) return text_run.end;
                const carry = align_start(run_bytes, part_end -| scan.part_max / 16, part_end);
                next = @max(next, carry);
            }
            if (part_end == text_run.end) return next;
            assert(next > from);
            from = next;
        }
        return from;
    }

    fn add(
        scan: *BinaryScan,
        bytes: []const u8,
        text_run: TextRun,
        start: usize,
        found: LineMatch,
    ) GrepError!void {
        scan.hits +|= 1;
        const rows = scan.rows orelse return;
        if (rows.items.len >= scan.max_rows) return;
        scan.count_lines(bytes, start);
        const match = clip_match(found.match);
        const spare = LINE_PREVIEW_BYTES_MAX -| match.len;
        const left = align_start(bytes, @max(text_run.start, start -| spare / 2), start);
        const match_end = start + match.len;
        const run_bytes = bytes[0..text_run.end];
        const wanted = @min(text_run.end, match_end + spare / 2);
        const right = align_end(run_bytes, wanted, match_end);
        const text = try scan.arena.dupe(u8, bytes[left..right]);
        const captures = try scan.arena.alloc(?[]const u8, found.captures.len);
        for (found.captures, captures) |capture, *out| {
            const given = clip_match(capture orelse {
                out.* = null;
                continue;
            });
            // A capture inside the excerpt shares its bytes.
            const given_at = @intFromPtr(given.ptr) - @intFromPtr(bytes.ptr);
            out.* = if (given_at >= left and given_at + given.len <= right)
                text[given_at - left ..][0..given.len]
            else
                try scan.arena.dupe(u8, given);
        }
        const at = start - left;
        try rows.append(scan.arena, .{
            .path = scan.path,
            .line = scan.line,
            .col = if (scan.col_base) |base|
                @intCast(@min(base + start + 1, std.math.maxInt(u32)))
            else
                @intCast(at + 1),
            .text = text,
            .match = text[at..][0..match.len],
            .captures = captures,
            .role = .ref,
        });
    }

    fn count_lines(scan: *BinaryScan, bytes: []const u8, to: usize) void {
        if (to <= scan.line_at) return;
        scan.line +|= @intCast(std.mem.countScalar(u8, bytes[scan.line_at..to], '\n'));
        scan.line_at = to;
    }
};

/// The search of one text file over FILE_BYTES_MAX, a window at a time. The rows are those of a
/// file in memory: one for each line that matches, or one for each match with `extract`.
const HugeScan = struct {
    /// Searches the lines that are too long for a row, and holds the rows and the counts.
    runs: BinaryScan,
    extract: bool,
    lines: ?LineRange,
    context: u32,
    /// What HUGE_ROW_BYTES_MAX leaves for more rows.
    row_bytes: *usize,
    /// The file offset of the first window byte.
    offset: u64 = 0,
    /// The line that is longer than the window, while the scan is in it.
    long: ?LongLine = null,
    /// For each row of this file with context lines: where its line starts and the next starts.
    places: std.ArrayList(Place) = .empty,

    const LongLine = struct {
        /// The window byte where the search goes on.
        from: usize = 0,
        /// Bytes of the line before the window.
        dropped: u64 = 0,
        found: bool = false,
    };

    const Place = struct { start: u64, next: u64 };

    fn run(
        scan: *HugeScan,
        ctx: *const GrepContext,
        root_dir: Io.Dir,
        window: []u8,
    ) GrepError!void {
        assert(window.len > 2 * BINARY_CARRY_BYTES);
        const runs = &scan.runs;
        runs.once = !scan.extract;
        // The lines are counted here, not by `runs`.
        runs.line_at = std.math.maxInt(usize);
        const first_row = if (runs.rows) |rows| rows.items.len else 0;
        var file = try open_allowed(
            runs.match_arena.allocator(),
            ctx,
            root_dir,
            runs.path,
        ) orelse return error.IoError;
        defer file.close(ctx.io);
        var reader_buf: [8192]u8 = undefined;
        var reader = file.reader(ctx.io, &reader_buf);
        var held: usize = 0;
        while (!scan.is_past_lines()) {
            try check_limits(ctx);
            const got = reader.interface.readSliceShort(window[held..]) catch {
                if (reader.err) |err| if (err == error.Canceled) return error.Canceled;
                return error.IoError;
            };
            const bytes = window[0 .. held + got];
            const at_end = bytes.len < window.len;
            const keep = try scan.scan_window(ctx, bytes, at_end);
            if (at_end) break;
            assert(keep > 0 or scan.long.?.from > 0);
            held = bytes.len - keep;
            std.mem.copyForwards(u8, window[0..held], bytes[keep..]);
            scan.offset += keep;
        }
        if (scan.context > 0) try scan.add_context(ctx, file, window, first_row);
    }

    fn is_past_lines(scan: *const HugeScan) bool {
        const range = scan.lines orelse return false;
        return scan.runs.line > range.last;
    }

    fn in_lines(scan: *const HugeScan) bool {
        const range = scan.lines orelse return true;
        return scan.runs.line >= range.first and scan.runs.line <= range.last;
    }

    /// Searches the lines that end in the window, and a line longer than the window in parts.
    /// Gives the first byte that the next window needs.
    fn scan_window(
        scan: *HugeScan,
        ctx: *const GrepContext,
        bytes: []const u8,
        at_end: bool,
    ) GrepError!usize {
        var start: usize = 0;
        if (scan.long != null) {
            start = try scan.scan_long(ctx, bytes, at_end);
            if (scan.long != null) return start;
        }
        const stop = if (at_end)
            bytes.len
        else if (std.mem.findScalarLast(u8, bytes[start..], '\n')) |newline|
            start + newline + 1
        else
            start;
        if (stop > start) try scan.scan_lines(ctx, bytes, start, stop);
        if (stop > 0 or at_end) return stop;
        scan.long = .{};
        return scan.scan_long(ctx, bytes, false);
    }

    /// Searches the part of the long line in the window. `long` is null after the line's end.
    fn scan_long(
        scan: *HugeScan,
        ctx: *const GrepContext,
        bytes: []const u8,
        at_end: bool,
    ) GrepError!usize {
        const runs = &scan.runs;
        const long = &scan.long.?;
        const newline = std.mem.findScalar(u8, bytes, '\n');
        const cut = newline == null and !at_end;
        const end = newline orelse bytes.len;
        const text = if (newline == null) bytes[0..end] else trim_return(bytes[0..end]);
        var next = end;
        if (scan.in_lines() and (scan.extract or !long.found) and long.from < text.len) {
            if (runs.matcher.may_match(text, runs.ignore_case)) {
                const hits = runs.hits;
                runs.col_base = long.dropped;
                const text_run: TextRun = .{ .start = 0, .end = text.len };
                next = try runs.scan_run(ctx, text, text_run, long.from, cut);
                try scan.place_rows(scan.offset -| long.dropped, null);
                if (runs.hits != hits) long.found = true;
            } else {
                runs.filled = false;
                if (cut) next = @max(long.from, align_start(text, end - BINARY_CARRY_BYTES, end));
            }
        }
        if (!cut) {
            const line_end = @min(end + 1, bytes.len);
            for (scan.places.items) |*place| {
                if (place.next == std.math.maxInt(u64)) place.next = scan.offset + line_end;
            }
            scan.long = null;
            runs.filled = false;
            runs.line +|= 1;
            return line_end;
        }
        if (long.found and !scan.extract) next = end;
        const keep = align_start(bytes, next -| BINARY_CONTEXT_BYTES, next);
        long.from = next - keep;
        long.dropped += keep;
        return keep;
    }

    /// Searches the whole lines in `bytes[start..stop]`.
    fn scan_lines(
        scan: *HugeScan,
        ctx: *const GrepContext,
        bytes: []const u8,
        start: usize,
        stop: usize,
    ) GrepError!void {
        const runs = &scan.runs;
        const block = bytes[start..stop];
        const base = scan.offset + start;
        if (!runs.matcher.may_match(block, runs.ignore_case)) {
            runs.line +|= count_newlines(block);
            return;
        }
        if (!scan.extract and runs.matcher.can_scan_file()) {
            var scanner: FileLiteralScanner = .init(block, runs.matcher, runs.ignore_case);
            var counted: usize = 0;
            while (scanner.next()) |hit| {
                runs.line +|= count_newlines(block[counted..hit.line_start]);
                counted = hit.line_start;
                if (scan.is_past_lines()) return;
                if (!scan.in_lines()) continue;
                const at = @min(hit.line_text.len, hit.col - 1);
                const len = @min(hit.match_len, hit.line_text.len - at);
                const match = hit.line_text[at..][0..len];
                try scan.add_line(
                    base + hit.line_start,
                    hit.line_text,
                    .{ .col = hit.col, .match = match },
                );
            }
            runs.line +|= count_newlines(block[counted..]);
            return;
        }
        var at: usize = 0;
        while (at < block.len and !scan.is_past_lines()) {
            const end = std.mem.findScalarPos(u8, block, at, '\n') orelse block.len;
            if (scan.in_lines()) try scan.search_line(ctx, base + at, trim_return(block[at..end]));
            runs.line +|= 1;
            at = end + 1;
        }
    }

    fn search_line(
        scan: *HugeScan,
        ctx: *const GrepContext,
        start: u64,
        text: []const u8,
    ) GrepError!void {
        const runs = &scan.runs;
        if (text.len > ROW_LINE_BYTES_MAX) {
            runs.col_base = 0;
            runs.filled = false;
            _ = try runs.scan_run(ctx, text, .{ .start = 0, .end = text.len }, 0, false);
            return scan.place_rows(start, start + text.len);
        }
        defer _ = runs.match_arena.reset(.retain_capacity);
        const match_arena = runs.match_arena.allocator();
        var found: std.ArrayList(LineMatch) = .empty;
        match_line_rich(
            match_arena,
            text,
            runs.matcher,
            runs.ignore_case,
            runs.regex_cache,
            scan.extract,
            &found,
        ) catch |err| switch (err) {
            error.RegexTooLarge => return add_over_limit(ctx, runs.path),
            else => |other| return other,
        };
        for (found.items) |match| try scan.add_line(start, text, match);
    }

    fn add_line(scan: *HugeScan, start: u64, text: []const u8, found: LineMatch) GrepError!void {
        const runs = &scan.runs;
        runs.hits +|= 1;
        const rows = runs.rows orelse return;
        if (rows.items.len >= runs.max_rows or scan.row_bytes.* == 0) return;
        const kept: KeptLine = try .of(runs.arena, text, found.col - 1, found.match.len);
        try rows.append(runs.arena, .{
            .path = runs.path,
            .line = runs.line,
            .col = found.col,
            .text = kept.text,
            .match = kept.match,
            .tag = kept.tag,
            .captures = try dupe_captures(runs.arena, found.captures),
            .role = hit_role.of(runs.path, text, found.col - 1, &.{}, "", runs.line),
        });
        scan.row_bytes.* -|= kept.text.len;
        try scan.place_rows(start, start + text.len);
    }

    /// Records the line of the rows that have no place yet. `end` is null when the line goes on
    /// after the window.
    fn place_rows(scan: *HugeScan, start: u64, end: ?u64) Allocator.Error!void {
        if (scan.context == 0) return;
        const next = if (end) |known| known + 1 else std.math.maxInt(u64);
        const rows = scan.runs.rows orelse return;
        while (scan.places.items.len < rows.items.len and
            rows.items[rows.items.len - 1 - scan.places.items.len].path.ptr ==
                scan.runs.path.ptr)
        {
            try scan.places.append(scan.runs.arena, .{ .start = start, .next = next });
        }
    }

    /// Reads the context lines of the rows from `first_row` on.
    fn add_context(
        scan: *HugeScan,
        ctx: *const GrepContext,
        file: Io.File,
        buffer: []u8,
        first_row: usize,
    ) GrepError!void {
        const rows = scan.runs.rows orelse return;
        const own = rows.items[first_row..];
        assert(own.len == scan.places.items.len);
        const block = buffer[0..HUGE_CONTEXT_BYTES];
        for (own, scan.places.items, 0..) |*row, place, index| {
            try check_limits(ctx);
            if (scan.row_bytes.* == 0) {
                rows.shrinkRetainingCapacity(first_row + index);
                return;
            }
            const from = place.start -| block.len;
            const before = try read_at(ctx, file, block[0..@intCast(place.start - from)], from);
            row.before = try scan.lines_before(before, row.line);
            row.after = try scan.lines_after(
                try read_at(ctx, file, block, place.next),
                row.line,
            );
        }
    }

    fn read_at(
        ctx: *const GrepContext,
        file: Io.File,
        buffer: []u8,
        offset: u64,
    ) GrepError![]const u8 {
        if (buffer.len == 0 or offset > std.math.maxInt(i64)) return "";
        const got = file.readPositionalAll(ctx.io, buffer, offset) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.IoError,
        };
        return buffer[0..got];
    }

    fn lines_before(
        scan: *HugeScan,
        text: []const u8,
        line: u32,
    ) Allocator.Error![]const ContextLine {
        const count = @min(scan.context, line - 1);
        var out: std.ArrayList(ContextLine) = .empty;
        var end = text.len;
        while (end > 0 and out.items.len < count) {
            const start = if (std.mem.findScalarLast(u8, text[0 .. end - 1], '\n')) |newline|
                newline + 1
            else
                0;
            const number = line - 1 - @as(u32, @intCast(out.items.len));
            try scan.add_context_line(&out, number, text[start .. end - 1]);
            end = start;
        }
        std.mem.reverse(ContextLine, out.items);
        return out.items;
    }

    fn lines_after(
        scan: *HugeScan,
        text: []const u8,
        line: u32,
    ) Allocator.Error![]const ContextLine {
        var out: std.ArrayList(ContextLine) = .empty;
        var start: usize = 0;
        while (start < text.len and out.items.len < scan.context) {
            const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
            const number = line +| 1 +| @as(u32, @intCast(out.items.len));
            try scan.add_context_line(&out, number, text[start..end]);
            start = end + 1;
        }
        return out.items;
    }

    fn add_context_line(
        scan: *HugeScan,
        out: *std.ArrayList(ContextLine),
        number: u32,
        text: []const u8,
    ) Allocator.Error!void {
        const arena = scan.runs.arena;
        const kept = try arena.dupe(u8, clip_match(trim_return(text)));
        scan.row_bytes.* -|= kept.len;
        try out.append(arena, .{ .line = number, .text = kept });
    }

    fn trim_return(line: []const u8) []const u8 {
        return std.mem.trimEnd(u8, line, "\r");
    }

    fn count_newlines(text: []const u8) u32 {
        return @intCast(std.mem.countScalar(u8, text, '\n'));
    }
};

/// A run of text in a window: `end` is past its last byte.
const TextRun = struct { start: usize, end: usize };

/// The first run of valid UTF-8 with no control byte but tab, at or after `from`.
fn next_text_run(bytes: []const u8, from: usize) ?TextRun {
    var pos = from;
    while (pos < bytes.len and text_step(bytes, pos) == 0) pos += 1;
    if (pos == bytes.len) return null;
    const start = pos;
    while (pos < bytes.len) {
        const step = text_step(bytes, pos);
        if (step == 0) break;
        pos += step;
    }
    return .{ .start = start, .end = pos };
}

/// The bytes of the text character at `pos`; 0 for a control byte or a byte that is not UTF-8.
fn text_step(bytes: []const u8, pos: usize) usize {
    const byte = bytes[pos];
    if (byte < 0x80) return if (is_control(byte)) 0 else 1;
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return 0;
    if (pos + len > bytes.len) return 0;
    return if (std.unicode.utf8ValidateSlice(bytes[pos..][0..len])) len else 0;
}

fn is_control(byte: u8) bool {
    return (byte < 0x20 and byte != '\t') or byte == 0x7f;
}

/// Where the text that the end of `bytes` may cut starts: past the last control byte.
fn tail_start(bytes: []const u8) usize {
    var pos = bytes.len;
    while (pos > 0 and !is_control(bytes[pos - 1])) pos -= 1;
    return pos;
}

/// `pos` moved forward, at most to `max`, off the middle of a UTF-8 character.
fn align_start(bytes: []const u8, pos: usize, max: usize) usize {
    var at = pos;
    while (at < max and at - pos < 3 and bytes[at] & 0xC0 == 0x80) at += 1;
    return at;
}

/// `pos` moved back, at most to `min`, off the middle of a UTF-8 character.
fn align_end(bytes: []const u8, pos: usize, min: usize) usize {
    var at = pos;
    while (at > min and at < bytes.len and bytes[at] & 0xC0 == 0x80) at -= 1;
    return at;
}

/// The first BINARY_MATCH_BYTES_MAX bytes of a match, at a character boundary.
fn clip_match(match: []const u8) []const u8 {
    if (match.len <= BINARY_MATCH_BYTES_MAX) return match;
    return match[0..align_end(match, BINARY_MATCH_BYTES_MAX, 0)];
}

/// The most alternatives a regex may have to match as literals.
const LITERALS_MAX: u32 = 16;

const RegexMatcher = struct {
    pattern: []const u8,
    prefilter: []const u8 = "",
    alt_exact: regex.prefilter.MultiLiteral = .{},
    alt_ci: regex.prefilter.MultiLiteral = .{},
    /// From the syntax tree, for the patterns that the text rules above say nothing about.
    /// Null when they reject nothing: a line then pays one test, and the matcher stays small.
    required: ?*const RequiredLiterals = null,

    const RequiredLiterals = struct {
        exact: regex.required.Required,
        folded: regex.required.Required,

        fn of(arena: Allocator, pattern: []const u8) Allocator.Error!?*const RequiredLiterals {
            const found: RequiredLiterals = .{
                .exact = try regex.required_of(arena, pattern, false, REGEX_OPTIONS),
                .folded = try regex.required_of(arena, pattern, true, REGEX_OPTIONS),
            };
            if (!found.exact.literals.enabled and !found.folded.literals.enabled) return null;
            const kept = try arena.create(RequiredLiterals);
            kept.* = found;
            return kept;
        }
    };

    /// False only when no part of `bytes` can match.
    fn may_match(r: *const RegexMatcher, bytes: []const u8, ignore_case: bool) bool {
        if (r.prefilter.len > 0) return find_literal(bytes, r.prefilter, ignore_case) != null;
        const alt = if (ignore_case) &r.alt_ci else &r.alt_exact;
        if (alt.enabled) return alt.contains_any(bytes);
        const required = r.required orelse return true;
        const needed = if (ignore_case) &required.folded else &required.exact;
        return needed.may_match(bytes);
    }
};

/// How a content search matches a line: literal, word-bounded literal, alternatives, or regex.
const Matcher = union(enum) {
    literal: []const u8,
    word: []const u8,
    literals: []const []const u8,
    regex: RegexMatcher,

    /// True when the whole file can be scanned directly with `find_literal` and line-split only
    /// around hits (non-empty literals with no `\r` or `\n` that could cross a line boundary).
    fn can_scan_file(matcher: Matcher) bool {
        switch (matcher) {
            .literal, .word => |literal| return single_line_literal(literal),
            .literals => |literals| {
                if (literals.len == 0 or literals.len > LITERALS_MAX) return false;
                for (literals) |literal| {
                    if (!single_line_literal(literal)) return false;
                }
                return true;
            },
            .regex => return false,
        }
    }

    /// False only when no line of `bytes` can match: none of the required literals is in `bytes`.
    fn may_match(matcher: Matcher, bytes: []const u8, ignore_case: bool) bool {
        switch (matcher) {
            .literal, .word => |literal| return find_literal(bytes, literal, ignore_case) != null,
            .literals => |literals| {
                for (literals) |literal| {
                    if (find_literal(bytes, literal, ignore_case) != null) return true;
                }
                return false;
            },
            .regex => |*r| return r.may_match(bytes, ignore_case),
        }
    }
};

fn single_line_literal(literal: []const u8) bool {
    return literal.len > 0 and std.mem.findAny(u8, literal, "\r\n") == null;
}

const FileLiteralHit = struct {
    line_start: usize,
    raw_end: usize,
    line_text: []const u8,
    col: u32,
    match_len: usize,
};

/// Whole-file literal scanner: searches `bytes` directly with `find_literal` and splits out only
/// the line containing each match, advancing past the matched line so every matching line is
/// emitted once at its leftmost matching column.
const FileLiteralScanner = struct {
    bytes: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    pos: usize = 0,
    next_hits: [LITERALS_MAX]?usize = @splat(null),
    initialized: bool = false,

    fn init(bytes: []const u8, matcher: Matcher, ignore_case: bool) FileLiteralScanner {
        assert(matcher.can_scan_file());
        return .{ .bytes = bytes, .matcher = matcher, .ignore_case = ignore_case };
    }

    fn next(self: *FileLiteralScanner) ?FileLiteralHit {
        if (self.pos > self.bytes.len) return null;
        var match_len: usize = 0;
        const hit_abs: usize = switch (self.matcher) {
            .literal => |lit| blk: {
                const rel = find_literal(self.bytes[self.pos..], lit, self.ignore_case) orelse
                    return null;
                match_len = lit.len;
                break :blk self.pos + rel;
            },
            .word => |lit| blk: {
                const at = find_word(self.bytes, self.pos, lit, self.ignore_case) orelse
                    return null;
                match_len = lit.len;
                break :blk at;
            },
            .literals => |lits| blk: {
                if (!self.initialized) {
                    self.initialized = true;
                    for (lits, 0..) |lit, i| {
                        self.next_hits[i] = find_literal(self.bytes, lit, self.ignore_case);
                    }
                }
                var best: ?usize = null;
                var best_len: usize = 0;
                for (lits, 0..) |lit, i| {
                    if (self.next_hits[i]) |cached| {
                        if (cached < self.pos) {
                            self.next_hits[i] = if (find_literal(
                                self.bytes[self.pos..],
                                lit,
                                self.ignore_case,
                            )) |rel| self.pos + rel else null;
                        }
                    }
                    if (self.next_hits[i]) |at| {
                        if (best == null or at < best.?) {
                            best = at;
                            best_len = lit.len;
                        }
                    }
                }
                match_len = best_len;
                break :blk best orelse return null;
            },
            .regex => unreachable,
        };
        const line_start = if (std.mem.findScalarLast(u8, self.bytes[0..hit_abs], '\n')) |nl|
            nl + 1
        else
            0;
        const raw_end = if (std.mem.findScalar(u8, self.bytes[hit_abs..], '\n')) |rel|
            hit_abs + rel
        else
            self.bytes.len;
        const line_text = std.mem.trimEnd(u8, self.bytes[line_start..raw_end], "\r");
        self.pos = if (raw_end < self.bytes.len) raw_end + 1 else self.bytes.len + 1;
        return .{
            .line_start = line_start,
            .raw_end = raw_end,
            .line_text = line_text,
            .col = @intCast((hit_abs - line_start) + 1),
            .match_len = match_len,
        };
    }
};

/// The matcher of `pattern`. A regex of literal alternatives (printable ASCII; `\` before
/// punctuation or `t`) matches as those literals: the same first column without Pike VM per line.
fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// First occurrence of ASCII word `lit` at or after `start` bounded by non-word bytes.
fn find_word(haystack: []const u8, start: usize, lit: []const u8, ignore_case: bool) ?usize {
    var pos = start;
    while (pos <= haystack.len) {
        const rel = find_literal(haystack[pos..], lit, ignore_case) orelse return null;
        const at = pos + rel;
        const before_ok = at == 0 or !is_word_byte(haystack[at - 1]);
        const after_idx = at + lit.len;
        const after_ok = after_idx >= haystack.len or !is_word_byte(haystack[after_idx]);
        if (before_ok and after_ok) return at;
        pos = at + 1;
    }
    return null;
}

/// Longest contiguous required ASCII literal substring of a top-level regex pattern, or "".
/// Soundness invariant: every line matching `pattern` MUST contain the returned slice.
pub fn required_literal_of(pattern: []const u8) []const u8 {
    if (std.mem.find(u8, pattern, "(?") != null) return "";
    var best: []const u8 = "";
    var run_start: usize = 0;
    var run_len: usize = 0;
    var paren_depth: u32 = 0;
    var in_class = false;
    var i: usize = 0;
    while (i < pattern.len) {
        const b = pattern[i];
        if (in_class) {
            if (b == '\\' and i + 1 < pattern.len) {
                i += 2;
            } else if (b == '[' and i + 2 < pattern.len and pattern[i + 1] == ':') {
                if (std.mem.find(u8, pattern[i + 2 ..], ":]")) |rel| {
                    i += 2 + rel + 2;
                } else {
                    i += 1;
                }
            } else {
                if (b == ']') in_class = false;
                i += 1;
            }
            continue;
        }
        if (b == '\\') {
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            if (i + 1 < pattern.len) {
                const next = pattern[i + 1];
                if (next == 'x' or next == 'u' or next == 'p' or next == 'P') {
                    if (i + 2 < pattern.len and pattern[i + 2] == '{') {
                        if (std.mem.findScalarPos(u8, pattern, i + 3, '}')) |close| {
                            i = close + 1;
                            continue;
                        }
                    } else {
                        const width: usize = switch (next) {
                            'x' => 4,
                            'u' => 6,
                            else => 3, // \pL / \PL single-letter property
                        };
                        i = @min(i + width, pattern.len);
                        continue;
                    }
                }
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        if (b == '[') {
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            in_class = true;
            i += 1;
            if (i < pattern.len and pattern[i] == '^') i += 1;
            if (i < pattern.len and pattern[i] == ']') i += 1;
            continue;
        }
        if (b == '(') {
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            paren_depth += 1;
            i += 1;
            continue;
        }
        if (b == ')') {
            if (paren_depth > 0) paren_depth -= 1;
            i += 1;
            continue;
        }
        if (paren_depth > 0) {
            i += 1;
            continue;
        }
        if (b == '|') return "";
        if (b == '?' or b == '*') {
            if (run_len > 0) run_len -= 1;
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            i += 1;
            continue;
        }
        if (b == '{') {
            const close = std.mem.findScalarPos(u8, pattern, i + 1, '}') orelse {
                if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
                return best;
            };
            if (i + 1 < close and (pattern[i + 1] == '0' or pattern[i + 1] == ',' or pattern[i + 1] == '+') and run_len > 0) run_len -= 1;
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            i = close + 1;
            continue;
        }
        if (b == '.' or b == '+' or b == '^' or b == '$') {
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
            i += 1;
            continue;
        }
        if (std.ascii.isPrint(b)) {
            if (run_len == 0) run_start = i;
            run_len += 1;
        } else {
            if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
            run_len = 0;
        }
        i += 1;
    }
    if (run_len > best.len) best = pattern[run_start .. run_start + run_len];
    return best;
}

/// True when `pattern` contains an inline flag group (e.g. `(?i)`, `(?x)`, `(?-i)`) that could
/// invalidate case-sensitive or whitespace literal assumptions. Non-capturing `(?:...)`, named
/// `(?<name>...)` / `(?P<name>...)`, and lookarounds `(?=...)` / `(?!...)` / `(?<=...)` / `(?<!...)`
/// are allowed.
fn has_inline_flag_group(pattern: []const u8) bool {
    var in_class = false;
    var i: usize = 0;
    while (i < pattern.len) {
        const b = pattern[i];
        if (in_class) {
            if (b == '\\' and i + 1 < pattern.len) {
                i += 2;
            } else {
                if (b == ']') in_class = false;
                i += 1;
            }
            continue;
        }
        if (b == '\\' and i + 1 < pattern.len) {
            i += 2;
            continue;
        }
        if (b == '[') {
            in_class = true;
            i += 1;
            continue;
        }
        if (b == '(' and i + 2 < pattern.len and pattern[i + 1] == '?') {
            const c = pattern[i + 2];
            if (c != ':' and c != '<' and c != '=' and c != '!' and c != 'P') return true;
        }
        i += 1;
    }
    return false;
}

/// True when the token starting at `pos` makes the immediately preceding group optional (0 matches).
fn next_is_optional_quantifier(pattern: []const u8, pos: usize) bool {
    if (pos >= pattern.len) return false;
    const b = pattern[pos];
    if (b == '?' or b == '*') return true;
    if (b == '{') {
        var j = pos + 1;
        if (j < pattern.len and pattern[j] == '+') j += 1;
        if (j < pattern.len and (pattern[j] == '0' or pattern[j] == ',')) return true;
    }
    return false;
}

/// Splits `expr` on top-level `|` (depth 0, outside `[...]`) and extracts `required_literal_of`
/// from every branch. Returns empty slice unless there are 2..`BIG_LITERALS_MAX` branches and every
/// branch has a non-empty required literal.
fn split_top_level_alt_literals(
    arena: Allocator,
    expr: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var paren_depth: u32 = 0;
    var in_class = false;
    var i: usize = 0;
    var saw_bar = false;
    while (i < expr.len) {
        const b = expr[i];
        if (in_class) {
            if (b == '\\' and i + 1 < expr.len) {
                i += 2;
            } else if (b == '[' and i + 2 < expr.len and expr[i + 1] == ':') {
                if (std.mem.find(u8, expr[i + 2 ..], ":]")) |rel| {
                    i += 2 + rel + 2;
                } else i += 1;
            } else {
                if (b == ']') in_class = false;
                i += 1;
            }
            continue;
        }
        if (b == '\\' and i + 1 < expr.len) {
            i += 2;
            continue;
        }
        if (b == '[') {
            in_class = true;
            i += 1;
            continue;
        }
        if (b == '(') {
            paren_depth += 1;
            i += 1;
            continue;
        }
        if (b == ')') {
            if (paren_depth == 0) return &.{};
            paren_depth -= 1;
            i += 1;
            continue;
        }
        if (b == '|' and paren_depth == 0) {
            saw_bar = true;
            if (out.items.len >= regex.prefilter.BIG_LITERALS_MAX) return &.{};
            const lit = required_literal_of(expr[start..i]);
            if (lit.len == 0) return &.{};
            try out.append(arena, lit);
            start = i + 1;
        }
        i += 1;
    }
    if (!saw_bar or paren_depth != 0 or in_class) return &.{};
    if (out.items.len >= regex.prefilter.BIG_LITERALS_MAX) return &.{};
    const last_lit = required_literal_of(expr[start..]);
    if (last_lit.len == 0) return &.{};
    try out.append(arena, last_lit);
    return if (out.items.len >= 2) out.items else &.{};
}

/// Extracts required literals for either a top-level alternation (`fn foo\(|fn bar\(`) or a
/// required non-lookaround alternation group inside a concat (e.g. `\b(foo|bar|baz)\b`,
/// `(?<!fn )\b(?<nm>foo|bar)\s*\(`).
/// Soundness invariant: every line matching `pattern` MUST contain at least one returned slice.
fn required_alternatives_of(
    arena: Allocator,
    pattern: []const u8,
) Allocator.Error![]const []const u8 {
    if (has_inline_flag_group(pattern)) return &.{};
    const top = try split_top_level_alt_literals(arena, pattern);
    if (top.len >= 2) return top;

    // No top-level `|`: inspect required top-level groups `(...)`, `(?:...)`, `(?<name>...)`, `(?P<name>...)`.
    var best: []const []const u8 = &.{};
    var best_min_len: usize = 0;
    var in_class = false;
    var paren_depth: u32 = 0;
    var group_body_start: usize = 0;
    var group_valid = false;
    var i: usize = 0;
    while (i < pattern.len) {
        const b = pattern[i];
        if (in_class) {
            if (b == '\\' and i + 1 < pattern.len) {
                i += 2;
            } else if (b == '[' and i + 2 < pattern.len and pattern[i + 1] == ':') {
                if (std.mem.find(u8, pattern[i + 2 ..], ":]")) |rel| {
                    i += 2 + rel + 2;
                } else i += 1;
            } else {
                if (b == ']') in_class = false;
                i += 1;
            }
            continue;
        }
        if (b == '\\' and i + 1 < pattern.len) {
            i += 2;
            continue;
        }
        if (b == '[') {
            in_class = true;
            i += 1;
            continue;
        }
        if (b == '|' and paren_depth == 0) {
            // Top-level alternation exists (and failed top-level extraction), so no single group is required.
            return &.{};
        }
        if (b == '(') {
            if (paren_depth == 0) {
                group_valid = false;
                if (i + 1 < pattern.len and pattern[i + 1] == '?') {
                    if (i + 2 < pattern.len and pattern[i + 2] == ':') {
                        group_valid = true;
                        group_body_start = i + 3;
                        paren_depth = 1;
                        i += 3;
                        continue;
                    } else if (i + 2 < pattern.len and pattern[i + 2] == '<' and
                        (i + 3 >= pattern.len or (pattern[i + 3] != '=' and pattern[i + 3] != '!')))
                    {
                        if (std.mem.findScalarPos(u8, pattern, i + 3, '>')) |gt| {
                            group_valid = true;
                            group_body_start = gt + 1;
                            paren_depth = 1;
                            i = gt + 1;
                            continue;
                        }
                    } else if (i + 3 < pattern.len and pattern[i + 2] == 'P' and pattern[i + 3] == '<') {
                        if (std.mem.findScalarPos(u8, pattern, i + 4, '>')) |gt| {
                            group_valid = true;
                            group_body_start = gt + 1;
                            paren_depth = 1;
                            i = gt + 1;
                            continue;
                        }
                    }
                } else {
                    group_valid = true;
                    group_body_start = i + 1;
                }
            }
            paren_depth += 1;
            i += 1;
            continue;
        }
        if (b == ')') {
            if (paren_depth == 0) return &.{};
            paren_depth -= 1;
            if (paren_depth == 0 and group_valid and !next_is_optional_quantifier(pattern, i + 1)) {
                const cand = try split_top_level_alt_literals(arena, pattern[group_body_start..i]);
                if (cand.len >= 2) {
                    var min_len: usize = std.math.maxInt(usize);
                    for (cand) |lit| min_len = @min(min_len, lit.len);
                    if (best.len == 0 or min_len > best_min_len) {
                        best = cand;
                        best_min_len = min_len;
                    }
                }
            }
            i += 1;
            continue;
        }
        i += 1;
    }
    return best;
}

fn regex_matcher(arena: Allocator, pattern: []const u8) Allocator.Error!Matcher {
    const pre = required_literal_of(pattern);
    if (pre.len > 0) return .{ .regex = .{ .pattern = pattern, .prefilter = pre } };
    const alts = try required_alternatives_of(arena, pattern);
    if (alts.len >= 2) {
        return .{ .regex = .{
            .pattern = pattern,
            .alt_exact = try regex.prefilter.MultiLiteral.init_alloc(arena, alts, false),
            .alt_ci = try regex.prefilter.MultiLiteral.init_alloc(arena, alts, true),
        } };
    }
    return .{ .regex = .{
        .pattern = pattern,
        .required = try .of(arena, pattern),
    } };
}

const REGEX_OPTIONS: regex.ExecOptions = .{ .hash_comments = false };

fn matcher_of(arena: Allocator, pattern: []const u8, use_regex: bool) Allocator.Error!Matcher {
    if (!use_regex) return .{ .literal = pattern };
    if (pattern.len > 4 and std.mem.startsWith(u8, pattern, "\\b") and
        std.mem.endsWith(u8, pattern, "\\b"))
    {
        const inner = pattern[2 .. pattern.len - 2];
        var all_word = true;
        for (inner) |b| {
            if (!is_word_byte(b)) {
                all_word = false;
                break;
            }
        }
        if (all_word) return .{ .word = inner };
    }
    var alternatives: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < pattern.len) : (index += 1) {
        const byte = pattern[index];
        if (!std.ascii.isPrint(byte)) return try regex_matcher(arena, pattern);
        switch (byte) {
            '|' => {
                if (current.items.len == 0) return try regex_matcher(arena, pattern);
                if (alternatives.items.len + 1 >= LITERALS_MAX) return try regex_matcher(arena, pattern);
                try alternatives.append(arena, current.items);
                current = .empty;
            },
            '\\' => {
                if (index + 1 == pattern.len) return try regex_matcher(arena, pattern);
                const next = pattern[index + 1];
                if (next == 't') {
                    try current.append(arena, '\t');
                    index += 1;
                    continue;
                }
                const punctuation = std.ascii.isPrint(next) and next != ' ' and
                    !std.ascii.isAlphanumeric(next);
                if (!punctuation) return try regex_matcher(arena, pattern);
                try current.append(arena, next);
                index += 1;
            },
            '.', '+', '*', '?', '(', ')', '[', ']', '{', '}', '^', '$' => return try regex_matcher(
                arena,
                pattern,
            ),
            else => try current.append(arena, byte),
        }
    }
    if (current.items.len == 0) return try regex_matcher(arena, pattern);
    try alternatives.append(arena, current.items);
    if (alternatives.items.len == 1) return .{ .literal = alternatives.items[0] };
    return .{ .literals = alternatives.items };
}

/// The first byte of `literal` in `haystack`, ASCII letter case ignored or not.
fn find_literal(haystack: []const u8, literal: []const u8, ignore_case: bool) ?usize {
    if (!ignore_case) return std.mem.find(u8, haystack, literal);
    if (literal.len == 0) return 0;
    if (literal.len > haystack.len) return null;
    const lo = std.ascii.toLower(literal[0]);
    const hi = std.ascii.toUpper(literal[0]);
    const limit = haystack.len - literal.len + 1;
    var pos: usize = 0;
    while (pos < limit) {
        const rel = if (lo == hi)
            std.mem.findScalar(u8, haystack[pos..limit], lo)
        else
            std.mem.findAny(u8, haystack[pos..limit], &.{ lo, hi });
        const step = rel orelse return null;
        const at = pos + step;
        if (std.ascii.eqlIgnoreCase(haystack[at + 1 .. at + literal.len], literal[1..])) {
            return at;
        }
        pos = at + 1;
    }
    return null;
}

const LineMatch = struct {
    col: u32,
    match: []const u8,
    captures: []const ?[]const u8 = &.{},
};

fn role_to_syntax_kind(role: hit_role.Role) SyntaxKind {
    return switch (role) {
        .comment => .comment,
        .string => .string,
        .def, .call, .ref, .@"test" => .code,
    };
}

fn dupe_captures(
    arena: Allocator,
    src: []const ?[]const u8,
) Allocator.Error![]const ?[]const u8 {
    if (src.len == 0) return &.{};
    const out = try arena.alloc(?[]const u8, src.len);
    for (src, 0..) |item, i| {
        out[i] = if (item) |s| try arena.dupe(u8, s) else null;
    }
    return out;
}

/// True when `pattern` contains a capturing group `(...)`, `(?<name>...)`, or `(?P<name>...)`.
fn pattern_has_capture_group(pattern: []const u8) bool {
    var in_class = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const b = pattern[i];
        if (b == '\\') {
            i += 1;
            continue;
        }
        if (in_class) {
            if (b == '[' and i + 2 < pattern.len and pattern[i + 1] == ':') {
                if (std.mem.find(u8, pattern[i + 2 ..], ":]")) |rel| {
                    i += 2 + rel + 1;
                    continue;
                }
            }
            if (b == ']') in_class = false;
            continue;
        }
        if (b == '[') {
            in_class = true;
            if (i + 1 < pattern.len and pattern[i + 1] == '^') i += 1;
            if (i + 1 < pattern.len and pattern[i + 1] == ']') i += 1;
            continue;
        }
        if (b == '(') {
            if (i + 1 >= pattern.len or pattern[i + 1] != '?') return true;
            if (i + 2 < pattern.len and pattern[i + 2] == '<' and
                i + 3 < pattern.len and pattern[i + 3] != '=' and pattern[i + 3] != '!')
            {
                return true;
            }
            if (i + 3 < pattern.len and pattern[i + 2] == 'P' and pattern[i + 3] == '<') {
                return true;
            }
        }
    }
    return false;
}

fn match_line(
    arena: Allocator,
    line_text: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    cache: *regex.Cache,
) GrepError!?u32 {
    const lm = (try match_line_first(arena, line_text, matcher, ignore_case, cache)) orelse
        return null;
    return lm.col;
}

fn match_line_first(
    arena: Allocator,
    line_text: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    cache: *regex.Cache,
) GrepError!?LineMatch {
    var one: std.ArrayList(LineMatch) = .empty;
    try match_line_rich(arena, line_text, matcher, ignore_case, cache, false, &one);
    if (one.items.len == 0) return null;
    return one.items[0];
}

fn match_line_rich(
    arena: Allocator,
    line_text: []const u8,
    matcher: Matcher,
    ignore_case: bool,
    cache: *regex.Cache,
    all_matches: bool,
    out: *std.ArrayList(LineMatch),
) GrepError!void {
    const matches_max: usize = if (all_matches) line_text.len + 1 else 1;
    match_from(arena, line_text, 0, matcher, ignore_case, cache, matches_max, out) catch |err|
        switch (err) {
            error.MatchLimit => return error.RegexTooLarge,
            else => |other| return other,
        };
}

/// Adds the matches of `matcher` that start at or after `from`; the text before is context for
/// `\b` and a lookbehind. MatchLimit: the regex engine stopped at one of its limits.
fn match_from(
    arena: Allocator,
    line_text: []const u8,
    from: usize,
    matcher: Matcher,
    ignore_case: bool,
    cache: *regex.Cache,
    matches_max: usize,
    out: *std.ArrayList(LineMatch),
) (GrepError || error{MatchLimit})!void {
    assert(from <= line_text.len);
    const pattern: []const u8 = switch (matcher) {
        .literal => |literal| {
            var pos: usize = from;
            while (pos <= line_text.len and out.items.len < matches_max) {
                const rel = find_literal(line_text[pos..], literal, ignore_case) orelse break;
                const at = pos + rel;
                try out.append(arena, .{
                    .col = @intCast(at + 1),
                    .match = line_text[at .. at + literal.len],
                });
                pos = at + @max(literal.len, 1);
            }
            return;
        },
        .word => |literal| {
            var pos: usize = from;
            while (pos <= line_text.len and out.items.len < matches_max) {
                const at = find_word(line_text, pos, literal, ignore_case) orelse break;
                try out.append(arena, .{
                    .col = @intCast(at + 1),
                    .match = line_text[at .. at + literal.len],
                });
                pos = at + @max(literal.len, 1);
            }
            return;
        },
        .literals => |literals| {
            var pos: usize = from;
            while (pos <= line_text.len and out.items.len < matches_max) {
                var best: ?usize = null;
                var best_len: usize = 0;
                for (literals) |literal| {
                    const rel = find_literal(line_text[pos..], literal, ignore_case) orelse
                        continue;
                    const at = pos + rel;
                    if (best == null or at < best.?) {
                        best = at;
                        best_len = literal.len;
                    }
                }
                const at = best orelse break;
                try out.append(arena, .{
                    .col = @intCast(at + 1),
                    .match = line_text[at .. at + best_len],
                });
                pos = at + @max(best_len, 1);
            }
            return;
        },
        .regex => |*r| blk: {
            if (!r.may_match(line_text, ignore_case)) return;
            break :blk r.pattern;
        },
    };
    var offsets: std.ArrayList(i64) = .empty;
    defer offsets.deinit(arena);
    const groups = try exec_all(
        arena,
        line_text,
        pattern,
        if (ignore_case) "i" else "",
        from,
        matches_max,
        &offsets,
        cache,
        .{ .hash_comments = false },
    );
    if (groups == 0 or offsets.items.len < 2 * groups) return;
    const stride = 2 * groups;
    const match_count = offsets.items.len / stride;
    for (0..match_count) |mi| {
        const base = mi * stride;
        const a = offsets.items[base];
        const b = offsets.items[base + 1];
        if (a < 0 or b < a or b > line_text.len) continue;
        const au: usize = @intCast(a);
        const bu: usize = @intCast(b);
        var caps: []const ?[]const u8 = &.{};
        if (groups > 1) {
            const arr = try arena.alloc(?[]const u8, groups - 1);
            for (1..groups) |g| {
                const ga = offsets.items[base + 2 * g];
                const gb = offsets.items[base + 2 * g + 1];
                if (ga >= 0 and gb >= ga and gb <= line_text.len) {
                    arr[g - 1] = line_text[@intCast(ga)..@intCast(gb)];
                } else {
                    arr[g - 1] = null;
                }
            }
            caps = arr;
        }
        try out.append(arena, .{
            .col = @intCast(au + 1),
            .match = line_text[au..bu],
            .captures = caps,
        });
    }
}

/// Adds the offsets of at most `matches_max` matches of `pattern` in `text` at or after `from`,
/// and returns the number of groups. It runs the engine again after each pass of matches, so the
/// limits of one engine call do not cut a text with many matches.
fn exec_all(
    arena: Allocator,
    text: []const u8,
    pattern: []const u8,
    flags: []const u8,
    from: usize,
    matches_max: usize,
    offsets: *std.ArrayList(i64),
    cache: *regex.Cache,
    options: regex.ExecOptions,
) (GrepError || error{MatchLimit})!usize {
    comptime assert(REGEX_PASS_MATCHES * 2 * (regex.GROUPS_MAX + 1) <= regex.INTS_MAX);
    assert(offsets.items.len == 0);
    var start: i64 = @intCast(from);
    var last_end: i64 = -1;
    var left = matches_max;
    // Bounded: a full pass has new matches, and each one ends after the last one of the pass
    // before.
    while (true) {
        const pass_max = @min(left, REGEX_PASS_MATCHES);
        const before = offsets.items.len;
        const groups = regex.exec_cached_options(
            arena,
            text,
            pattern,
            flags,
            @intCast(start),
            pass_max,
            offsets,
            false,
            before + regex.INTS_MAX,
            @intCast(last_end),
            cache,
            options,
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
            else => return error.MatchLimit,
        };
        const found = @divExact(offsets.items.len - before, 2 * groups);
        left -= found;
        if (found < pass_max or left == 0) return groups;
        last_end = offsets.items[offsets.items.len - 2 * groups + 1];
        start = last_end;
    }
}

/// True when `pattern` contains an unescaped `\n` outside `[...]` character classes.
/// Ignores `[^\n]` and literal `\\n` so single-line searches are never silently switched.
fn pattern_has_unescaped_newline(pattern: []const u8) bool {
    var in_class = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const b = pattern[i];
        if (b == '\\') {
            if (i + 1 < pattern.len) {
                if (!in_class and pattern[i + 1] == 'n') return true;
                i += 1;
            }
            continue;
        }
        if (in_class) {
            if (b == ']') in_class = false;
            continue;
        }
        if (b == '[') in_class = true;
    }
    return false;
}

fn resolve_multiline(req: GrepRequest, pattern: []const u8) bool {
    if (req.multiline) |explicit| return explicit;
    return req.regex and (regex.requests_dotall(pattern) or pattern_has_unescaped_newline(pattern));
}

/// Whole-file multiline content search (`multiline=true`, or auto-enabled for `(?s)` / `\n`).
fn run_multiline_mode(
    arena: Allocator,
    scratch_gpa: Allocator,
    ctx: *const GrepContext,
    root_dir: Io.Dir,
    candidates: []const CandidateFile,
    req: GrepRequest,
    ignore_case: bool,
    regex_cache: *regex.Cache,
    max_rows: u32,
    text_max_rows: u32,
    out_budget: usize,
) GrepError!GrepResult {
    const pattern = req.pattern.?;
    const ctx_lines = @min(req.context, CONTEXT_MAX);
    const line_range = req.lines;
    var rows: std.ArrayList(ContentRow) = .empty;
    var unique: std.ArrayList([]const u8) = .empty;
    var seen_paths: std.hash_map.String(void) = .empty;
    var total_hits: u32 = 0;
    var truncated = false;
    var file_arena_state: std.heap.ArenaAllocator = .init(scratch_gpa);
    defer file_arena_state.deinit();

    for (candidates) |cand| {
        defer _ = file_arena_state.reset(.retain_capacity);
        const file_arena = file_arena_state.allocator();
        try check_limits(ctx);
        const bytes = (read_text(file_arena, ctx, root_dir, cand.rel_path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }) orelse continue;
        if (bytes.len == 0) continue;

        var offsets: std.ArrayList(i64) = .empty;
        defer offsets.deinit(file_arena);
        var groups: usize = 1;
        if (req.regex) {
            groups = exec_all(
                file_arena,
                bytes,
                pattern,
                // `^` and `$` are the ends of a line, as in a grep line by line.
                if (ignore_case) "im" else "m",
                0,
                @as(usize, max_rows) + 1,
                &offsets,
                regex_cache,
                .{ .hash_comments = false, .dotall = false },
            ) catch |err| switch (err) {
                error.MatchLimit => {
                    try add_over_limit(ctx, cand.rel_path);
                    continue;
                },
                else => |rest| return rest,
            };
        } else {
            var pos: usize = 0;
            while (pos <= bytes.len and offsets.items.len / 2 < max_rows + 1) {
                const rel = find_literal(bytes[pos..], pattern, ignore_case) orelse break;
                const at = pos + rel;
                try offsets.append(file_arena, @intCast(at));
                try offsets.append(file_arena, @intCast(at + pattern.len));
                pos = at + @max(pattern.len, 1);
            }
        }
        if (groups == 0 or offsets.items.len < 2 * groups) continue;
        const stride = 2 * groups;
        const match_count = offsets.items.len / stride;

        var entries_opt: ?[]const read_defs.Entry = null;
        var defs_computed = false;
        var classifier: TreeClassifier = .{};
        var tree_built = false;
        defer classifier.deinit();

        var cur_line: u32 = 1;
        var cur_off: usize = 0;
        for (0..match_count) |mi| {
            const base = mi * stride;
            const a = offsets.items[base];
            const b = offsets.items[base + 1];
            if (a < 0 or b < a or b > bytes.len) continue;
            const au: usize = @intCast(a);
            const bu: usize = @intCast(b);
            if (au >= cur_off) {
                cur_line += @intCast(std.mem.count(u8, bytes[cur_off..au], "\n"));
                cur_off = au;
            }
            const start_line = cur_line;
            const span_nls: u32 = @intCast(std.mem.count(u8, bytes[au..bu], "\n"));
            const end_line = start_line + span_nls;
            if (line_range) |range| {
                if (start_line < range.first) continue;
                if (start_line > range.last) break;
            }
            const line_start = if (std.mem.findScalarLast(u8, bytes[0..au], '\n')) |nl|
                nl + 1
            else
                0;
            const raw_end = if (std.mem.findScalar(u8, bytes[au..], '\n')) |rel|
                au + rel
            else
                bytes.len;
            const line_text = std.mem.trimEnd(u8, bytes[line_start..raw_end], "\r");
            const col: u32 = @intCast((au - line_start) + 1);

            if (!defs_computed) {
                defs_computed = true;
                entries_opt = try extract_entries(file_arena, ctx.finder, cand.rel_path, bytes);
            }
            var sym_name: ?[]const u8 = null;
            var enc_type: ?[]const u8 = null;
            var sym_kind: ?[]const u8 = null;
            const entries = entries_opt orelse &.{};
            if (read_defs.innermost(entries, start_line, false)) |enc| {
                sym_name = try arena.dupe(u8, enc.name);
                sym_kind = @tagName(enc.kind);
                if (enclosing_type_of(entries, start_line, enc)) |et| {
                    enc_type = try arena.dupe(u8, et);
                }
            }
            const role = hit_role.of(
                cand.rel_path,
                line_text,
                col - 1,
                entries,
                sym_name orelse "",
                start_line,
            );
            if (!req.kinds.is_all()) {
                if (!tree_built) {
                    tree_built = true;
                    classifier = TreeClassifier.init(cand.rel_path, bytes);
                }
                const syntax_kind = classifier.classify(au) orelse role_to_syntax_kind(role);
                if (!req.kinds.allows(syntax_kind)) continue;
            }

            total_hits +|= 1;
            const seen = try seen_paths.getOrPut(arena, cand.rel_path);
            if (!seen.found_existing) {
                try unique.append(arena, cand.rel_path);
            }
            if (rows.items.len >= max_rows) {
                truncated = true;
                continue;
            }
            var caps: []const ?[]const u8 = &.{};
            if (groups > 1) {
                const arr = try arena.alloc(?[]const u8, groups - 1);
                for (1..groups) |g| {
                    const ga = offsets.items[base + 2 * g];
                    const gb = offsets.items[base + 2 * g + 1];
                    if (ga >= 0 and gb >= ga and gb <= bytes.len) {
                        arr[g - 1] = try arena.dupe(u8, bytes[@intCast(ga)..@intCast(gb)]);
                    } else {
                        arr[g - 1] = null;
                    }
                }
                caps = arr;
            }
            const before = if (ctx_lines > 0)
                try collect_context_around(
                    arena,
                    bytes,
                    line_start,
                    raw_end,
                    start_line,
                    ctx_lines,
                    true,
                )
            else
                &[_]ContextLine{};
            const after = if (ctx_lines > 0)
                try collect_context_around(
                    arena,
                    bytes,
                    line_start,
                    raw_end,
                    start_line,
                    ctx_lines,
                    false,
                )
            else
                &[_]ContextLine{};
            try rows.append(arena, .{
                .path = cand.rel_path,
                .line = start_line,
                .end_line = if (end_line > start_line) end_line else 0,
                .col = col,
                .text = try arena.dupe(u8, line_text),
                .match = try arena.dupe(u8, bytes[au..bu]),
                .captures = caps,
                .symbol = sym_name,
                .enclosing_type = enc_type,
                .kind = sym_kind,
                .role = role,
                .before = before,
                .after = after,
            });
        }
    }

    const rows_truncated = truncated or rows.items.len < total_hits;
    const text_keep = @min(rows.items.len, @as(usize, text_max_rows));
    const text = try format_content_text(
        arena,
        pattern,
        rows.items[0..text_keep],
        total_hits,
        unique.items.len,
        ctx_lines,
        out_budget,
        &truncated,
    );
    return .{
        .mode = .content,
        .rows = .{ .content = rows.items },
        .unique_paths = unique.items,
        .total = total_hits,
        .truncated = truncated,
        .rows_truncated = rows_truncated,
        .text = text,
    };
}

fn enclosing_type_of(
    entries: []const read_defs.Entry,
    line: u32,
    enc: read_defs.Entry,
) ?[]const u8 {
    var best_name: ?[]const u8 = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (entries) |entry| {
        if (entry.first <= line and line <= entry.last and
            universal.is_enclosing_type_kind(entry.kind))
        {
            const span = entry.last - entry.first;
            if (span <= best_span) {
                best_span = span;
                best_name = entry.name;
            }
        }
    }
    if (best_name) |name| return name;
    if (enc.kind == .method and enc.parent.len > 0) return enc.parent;
    return null;
}
fn extract_entries(
    arena: Allocator,
    finder_opt: ?Finder,
    rel_path: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const read_defs.Entry {
    if (finder_opt) |finder| {
        const defs = (try TreeFinder.cached_defs(finder, arena, rel_path, bytes, null)) orelse
            return null;
        return try read_defs.entries_of(arena, rel_path, defs, 0);
    }
    const syntax = line_finder.syntax_of(rel_path) orelse return null;
    const defs = try line_finder.defs(arena, syntax, bytes);
    if (defs.len == 0) return null;
    return try read_defs.entries_of(arena, rel_path, defs, 0);
}

fn collect_context(
    arena: Allocator,
    lines: []const []const u8,
    match_idx: usize,
    radius: u32,
    is_before: bool,
) Allocator.Error![]const ContextLine {
    if (is_before) {
        const start = match_idx -| radius;
        const count = match_idx - start;
        if (count == 0) return &.{};
        const out = try arena.alloc(ContextLine, count);
        for (0..count) |i| {
            const line_idx = start + i;
            out[i] = .{
                .line = @intCast(line_idx + 1),
                .text = try arena.dupe(u8, lines[line_idx]),
            };
        }
        return out;
    }
    const start = match_idx + 1;
    const end = @min(lines.len, start + radius);
    const count = end -| start;
    if (count == 0) return &.{};
    const out = try arena.alloc(ContextLine, count);
    for (0..count) |i| {
        const line_idx = start + i;
        out[i] = .{
            .line = @intCast(line_idx + 1),
            .text = try arena.dupe(u8, lines[line_idx]),
        };
    }
    return out;
}

/// Extracts up to `radius` context lines before `line_start` or after `raw_end` directly from
/// `bytes`, matching `line_finder.split_lines` (trimming trailing `\r` and omitting an empty
/// trailing slice after a final `\n`).
fn collect_context_around(
    arena: Allocator,
    bytes: []const u8,
    line_start: usize,
    raw_end: usize,
    line_num: u32,
    radius: u32,
    is_before: bool,
) Allocator.Error![]const ContextLine {
    if (radius == 0) return &.{};
    if (is_before) {
        var tmp: [CONTEXT_MAX]ContextLine = undefined;
        var count: usize = 0;
        var cur_start = line_start;
        var cur_line = line_num;
        while (count < radius and cur_start > 0 and cur_line > 1) {
            const prev_nl = cur_start - 1;
            const prev_start = if (std.mem.findScalarLast(u8, bytes[0..prev_nl], '\n')) |nl|
                nl + 1
            else
                0;
            cur_line -= 1;
            const text = std.mem.trimEnd(u8, bytes[prev_start..prev_nl], "\r");
            tmp[count] = .{ .line = cur_line, .text = try arena.dupe(u8, text) };
            count += 1;
            cur_start = prev_start;
        }
        if (count == 0) return &.{};
        const out = try arena.alloc(ContextLine, count);
        for (0..count) |i| out[i] = tmp[count - 1 - i];
        return out;
    }
    var tmp: [CONTEXT_MAX]ContextLine = undefined;
    var count: usize = 0;
    var cur_end = raw_end;
    var cur_line = line_num;
    while (count < radius and cur_end < bytes.len and cur_end + 1 < bytes.len) {
        const next_start = cur_end + 1;
        const next_end = if (std.mem.findScalar(u8, bytes[next_start..], '\n')) |rel|
            next_start + rel
        else
            bytes.len;
        cur_line += 1;
        const text = std.mem.trimEnd(u8, bytes[next_start..next_end], "\r");
        tmp[count] = .{ .line = cur_line, .text = try arena.dupe(u8, text) };
        count += 1;
        cur_end = next_end;
    }
    if (count == 0) return &.{};
    return try arena.dupe(ContextLine, tmp[0..count]);
}

/// The line text of a row: the whole line, or for a very long line an excerpt around the match.
const KeptLine = struct {
    text: []const u8,
    match: []const u8,
    /// The tag of the whole line when `text` is an excerpt.
    tag: ?[2]u8 = null,

    fn of(arena: Allocator, line: []const u8, at: usize, len: usize) Allocator.Error!KeptLine {
        const start = @min(line.len, at);
        const end = @min(line.len, start + len);
        if (line.len <= ROW_LINE_BYTES_MAX) {
            const text = try arena.dupe(u8, line);
            return .{ .text = text, .match = text[start..end] };
        }
        const match = clip_match(line[start..end]);
        const left, const right = excerpt_range(line, start, match.len);
        const text = try arena.dupe(u8, line[left..right]);
        return .{
            .text = text,
            .match = text[start - left ..][0..match.len],
            .tag = model_text.line_tag(line),
        };
    }
};

/// The part of `line` that a preview shows for the match at `start`.
fn excerpt_range(line: []const u8, start: usize, match_len: usize) struct { usize, usize } {
    const spare = LINE_PREVIEW_BYTES_MAX -| match_len;
    const match_end = start + match_len;
    const left = align_start(line, start -| spare / 2, start);
    const right = align_end(line, @min(line.len, match_end + spare / 2), match_end);
    return .{ left, right };
}

/// Where `match` starts in `text`, when it is a part of the same bytes.
fn match_offset(text: []const u8, match: []const u8) ?usize {
    const text_at = @intFromPtr(text.ptr);
    const match_at = @intFromPtr(match.ptr);
    if (match_at < text_at or match_at + match.len > text_at + text.len) return null;
    return match_at - text_at;
}

/// The shown part of a row's line: its start, or the part around a match that is further on.
fn preview_of(row: ContentRow) []const u8 {
    const head = clip_preview(row.text);
    if (head.len == row.text.len) return head;
    const start = match_offset(row.text, row.match) orelse return head;
    if (start + row.match.len <= head.len or start == 0) return head;
    const left, const right = excerpt_range(row.text, start, row.match.len);
    return clip_preview(row.text[left..right]);
}

fn clip_preview(text: []const u8) []const u8 {
    if (text.len <= LINE_PREVIEW_BYTES_MAX) return text;
    var cut = LINE_PREVIEW_BYTES_MAX;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

/// Bytes kept free under the output budget for the summary and shown lines.
const HEADER_RESERVE: usize = 160;

/// The file list in the fx2 find form: `summary:`, `shown: S of T` when cut, then the names
/// per folder. The rows that pass the byte budget are shown.
fn format_files_text(
    arena: Allocator,
    paths: []const []const u8,
    total: u32,
    budget: usize,
    truncated: *bool,
) Allocator.Error![]const u8 {
    if (paths.len == 0) return "No matching files.";
    const soft_cap = budget -| HEADER_RESERVE;
    var shown: usize = 0;
    var bytes: usize = 0;
    for (paths) |path| {
        // A name and its comma; a new folder also writes its label.
        const cost = path.len + 2;
        if (shown > 0 and bytes + cost > soft_cap) break;
        bytes += cost;
        shown += 1;
    }
    assert(shown > 0);
    if (shown < total) truncated.* = true;
    var out: std.Io.Writer.Allocating = .init(arena);
    model_text.find(&out.writer, arena, paths[0..shown], total, 0) catch
        return error.OutOfMemory;
    return out.written();
}

/// The hits in the fx2 grep form: `summary:`, `shown:`, then the rows grouped per path with
/// `{line,role,enclosing,text:raw}`. The rows that pass the byte budget are shown.
fn format_content_text(
    arena: Allocator,
    pattern: []const u8,
    rows: []const ContentRow,
    total: u32,
    files: usize,
    ctx_lines: u32,
    budget: usize,
    truncated: *bool,
) Allocator.Error![]const u8 {
    if (rows.len == 0) return "No matches.";
    if (ctx_lines > 0) {
        return format_context_text(arena, pattern, rows, total, files, budget, truncated);
    }
    const soft_cap = budget -| HEADER_RESERVE;
    const hits = try arena.alloc(model_text.Hit, rows.len);
    var shown: usize = 0;
    var bytes: usize = 0;
    for (rows, 0..) |row, index| {
        const preview = preview_of(row);
        const enclosing = row.field_text(.enclosing) orelse "";
        // The line number, the role and the commas; a new path also writes its header.
        var cost = preview.len + enclosing.len + 16;
        if (index == 0 or !std.mem.eql(u8, rows[index - 1].path, row.path)) {
            cost += row.path.len + 48;
        }
        if (shown > 0 and bytes + cost > soft_cap) break;
        bytes += cost;
        hits[shown] = .{
            .path = row.path,
            .line = row.line,
            .text = preview,
            .role = row.role,
            .enclosing = enclosing,
            // The tag hashes the whole line, not the clipped preview.
            .tag = row.tag orelse model_text.line_tag(row.text),
        };
        shown += 1;
    }
    assert(shown > 0);
    if (shown < total) truncated.* = true;
    var out: std.Io.Writer.Allocating = .init(arena);
    model_text.grep(&out.writer, pattern, total, files, hits[0..shown], shown) catch
        return error.OutOfMemory;
    return out.written();
}

fn format_context_text(
    arena: Allocator,
    pattern: []const u8,
    rows: []const ContentRow,
    total: u32,
    files: usize,
    budget: usize,
    truncated: *bool,
) Allocator.Error![]const u8 {
    const soft_cap = budget -| HEADER_RESERVE;
    var body: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    var last_path: []const u8 = "";
    var last_line: u32 = 0;
    for (rows) |row| {
        var hunk: std.ArrayList(u8) = .empty;
        const new_file = !std.mem.eql(u8, last_path, row.path);
        if (new_file) {
            try hunk.print(arena, "{s}:\n", .{row.path});
            last_line = 0;
        }
        const first_line = if (row.before.len > 0) row.before[0].line else row.line;
        if (!new_file and last_line > 0 and first_line > last_line + 1) {
            try hunk.appendSlice(arena, "--\n");
        }
        for (row.before) |ctx| {
            if (ctx.line <= last_line) continue;
            const tag = model_text.line_tag(ctx.text);
            try hunk.print(arena, "  {d}#{s}-{s}\n", .{ ctx.line, &tag, clip_preview(ctx.text) });
            last_line = ctx.line;
        }
        if (row.line > last_line) {
            const tag = row.tag orelse model_text.line_tag(row.text);
            try hunk.print(arena, "  {d}#{s}:{s}\n", .{ row.line, &tag, preview_of(row) });
            last_line = row.line;
        }
        for (row.after) |ctx| {
            if (ctx.line <= last_line) continue;
            const tag = model_text.line_tag(ctx.text);
            try hunk.print(arena, "  {d}#{s}-{s}\n", .{ ctx.line, &tag, clip_preview(ctx.text) });
            last_line = ctx.line;
        }
        if (shown > 0 and body.items.len + hunk.items.len > soft_cap) break;
        try body.appendSlice(arena, hunk.items);
        last_path = row.path;
        shown += 1;
    }
    if (shown < total) truncated.* = true;
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "summary: {d} {s} of {s} in {d} {s}\n",
        .{
            total,
            if (total == 1) "occurrence" else "occurrences",
            pattern,
            files,
            if (files == 1) "file" else "files",
        },
    );
    if (shown >= total) {
        try out.appendSlice(arena, "shown: all\n");
    } else {
        try out.print(
            arena,
            "shown: {d} of {d} matches (limit={d} shows all)\n",
            .{ shown, total, total },
        );
    }
    try out.appendSlice(arena, body.items);
    return out.items;
}

fn format_count_text(
    arena: Allocator,
    rows: []const CountRow,
    total_hits: u32,
    total_files: usize,
    budget: usize,
    truncated: *bool,
) Allocator.Error![]const u8 {
    if (rows.len == 0) return model_text.COUNT_NONE;
    var out: std.ArrayList(u8) = .empty;
    const footer_reserve: usize = 160;
    const soft_cap = budget -| footer_reserve;
    var shown: usize = 0;

    for (rows) |row| {
        const line = try arena.print(model_text.COUNT_ROW, .{ row.path, row.count });
        if (shown > 0 and out.items.len + line.len > soft_cap) {
            truncated.* = true;
            break;
        }
        try out.appendSlice(arena, line);
        shown += 1;
    }

    if (truncated.* or shown < total_files) {
        truncated.* = true;
        const note = try std.fmt.allocPrint(
            arena,
            model_text.COUNT_CUT,
            .{ shown, total_files, total_hits },
        );
        try out.appendSlice(arena, note);
    }
    return out.items;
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
        const len = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buf);
        fixture.root_path = fixture.root_buf[0..len];
    }

    fn deinit(fixture: *TestFixture) void {
        fixture.tmp.cleanup();
    }

    fn write(fixture: *TestFixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        }
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn ctx(fixture: *const TestFixture) GrepContext {
        return .{ .io = testing.io, .root_path = fixture.root_path };
    }
};

test "unified_grep: content search regex, literal, case modes, symbol enrichment, and context" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.write("src/alpha.zig",
        \\const std = @import("std");
        \\
        \\pub fn send_packet(x: u32) u32 {
        \\    const token = x + 1;
        \\    return token;
        \\}
        \\
    );
    try fx.write("src/beta.zig",
        \\pub fn SEND_PACKET() void {}
        \\pub fn helper() void {
        \\    const regex_meta = "a+b";
        \\    _ = regex_meta;
        \\}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Smart case lowercase matches both lower and upper; encloses symbol/kind.
    const res_smart = try execute(arena, &c, .{
        .pattern = "send_packet",
        .case = .smart,
        .context = 1,
    });
    try testing.expectEqual(GrepMode.content, res_smart.mode);
    try testing.expectEqual(@as(u32, 2), res_smart.total);
    try testing.expectEqual(@as(usize, 2), res_smart.rows.content.len);
    try testing.expectEqualStrings("src/alpha.zig", res_smart.rows.content[0].path);
    try testing.expectEqual(@as(u32, 3), res_smart.rows.content[0].line);
    try testing.expectEqual(@as(u32, 8), res_smart.rows.content[0].col);
    try testing.expectEqualStrings("send_packet", res_smart.rows.content[0].symbol.?);
    try testing.expectEqualStrings("function", res_smart.rows.content[0].kind.?);
    try testing.expectEqual(@as(usize, 1), res_smart.rows.content[0].before.len);
    try testing.expectEqual(@as(usize, 1), res_smart.rows.content[0].after.len);

    // Case sensitive matches only exact casing.
    const res_sens = try execute(arena, &c, .{
        .pattern = "send_packet",
        .case = .sensitive,
    });
    try testing.expectEqual(@as(u32, 1), res_sens.total);
    try testing.expectEqualStrings("src/alpha.zig", res_sens.rows.content[0].path);

    // Literal mode matches regex metacharacters verbatim.
    const res_lit = try execute(arena, &c, .{
        .pattern = "a+b",
        .regex = false,
    });
    try testing.expectEqual(@as(u32, 1), res_lit.total);
    try testing.expectEqualStrings("src/beta.zig", res_lit.rows.content[0].path);
    try testing.expectEqualStrings("helper", res_lit.rows.content[0].symbol.?);
}

test "unified_grep: a content row has role and enclosing next to kind and symbol" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("src/alpha.zig",
        \\pub fn send_packet(x: u32) u32 {
        \\    return x + 1;
        \\}
        \\const top = 1;
        \\
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    const inside = try execute(arena, &c, .{ .pattern = "send_packet" });
    try testing.expectEqual(@as(usize, 1), inside.rows.content.len);
    const row = inside.rows.content[0];
    try testing.expectEqualStrings("send_packet", row.field_text(.symbol).?);
    try testing.expectEqualStrings("function", row.field_text(.kind).?);
    try testing.expectEqualStrings("def", row.field_text(.role).?);
    try testing.expectEqualStrings("send_packet", row.field_text(.enclosing).?);
    // The fields are the columns of the printed row.
    try testing.expect(std.mem.find(u8, inside.text, "{line,role,enclosing,text:raw}") != null);
    try testing.expect(std.mem.find(u8, inside.text, ",def,send_packet,") != null);
    // The older names keep their values.
    try testing.expectEqualStrings(row.symbol.?, row.field_text(.symbol).?);
    try testing.expectEqualStrings(row.kind.?, row.field_text(.kind).?);

    // No enclosing definition: `symbol` and `kind` are absent, `enclosing` is "".
    const bare: ContentRow = .{ .path = "a", .line = 1, .col = 1, .text = "t", .role = .ref };
    try testing.expectEqual(@as(?[]const u8, null), bare.field_text(.symbol));
    try testing.expectEqual(@as(?[]const u8, null), bare.field_text(.kind));
    try testing.expectEqualStrings("ref", bare.field_text(.role).?);
    try testing.expectEqualStrings("", bare.field_text(.enclosing).?);
}

test "unified_grep: enclosing_type populates parent type on content rows" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("src/box.zig",
        \\const Box = struct {
        \\    pub fn resize(self: *Box) void {
        \\        const tag_hit = self;
        \\        _ = tag_hit;
        \\    }
        \\};
        \\pub fn top_fn() void {
        \\    const tag_hit = 1;
        \\    _ = tag_hit;
        \\}
        \\
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    const res = try execute(arena, &c, .{ .pattern = "tag_hit" });
    try testing.expectEqual(@as(usize, 4), res.rows.content.len);
    try testing.expectEqualStrings("resize", res.rows.content[0].field_text(.enclosing).?);
    try testing.expectEqualStrings("Box", res.rows.content[0].field_text(.enclosing_type).?);
    try testing.expectEqualStrings("top_fn", res.rows.content[2].field_text(.enclosing).?);
    try testing.expectEqualStrings("", res.rows.content[2].field_text(.enclosing_type).?);
}

test "unified_grep: file-list mode absorbs find and ls with depth, glob, and ext" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.write(".git/HEAD", "ref: refs/heads/main\n");
    try fx.write("README.md", "# root\n");
    try fx.write("src/a.zig", "pub fn a() void {}\n");
    try fx.write("src/b.md", "notes\n");
    try fx.write("src/deep/c.zig", "pub fn c() void {}\n");
    try fx.write(".gitignore", "ignored.zig\n");
    try fx.write("ignored.zig", "pub fn nope() void {}\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Omitted pattern -> .files mode; respects .gitignore.
    const all_files = try execute(arena, &c, .{});
    try testing.expectEqual(GrepMode.files, all_files.mode);
    try testing.expectEqual(@as(u32, 4), all_files.total);
    for (all_files.rows.files) |row| {
        try testing.expect(std.mem.find(u8, row.path, "ignored.zig") == null);
    }

    // depth=1 under root lists the direct files only.
    const top_only = try execute(arena, &c, .{ .depth = 1 });
    try testing.expectEqual(@as(usize, 1), top_only.rows.files.len);
    try testing.expectEqualStrings("README.md", top_only.rows.files[0].path);
    try testing.expectEqualStrings("md", top_only.rows.files[0].ext);

    // glob + ext combined filtering.
    const filtered = try execute(arena, &c, .{
        .glob = "src/**/*.zig",
        .ext = ".zig",
    });
    try testing.expectEqual(@as(usize, 2), filtered.rows.files.len);
    try testing.expectEqualStrings("src/a.zig", filtered.rows.files[0].path);
    try testing.expectEqualStrings("src/deep/c.zig", filtered.rows.files[1].path);

    // Comma-separated ext filtering.
    const multi_ext = try execute(arena, &c, .{
        .path = "src",
        .ext = "zig, md",
    });
    try testing.expectEqual(@as(usize, 3), multi_ext.rows.files.len);
}

test "unified_grep: count mode and unique_paths dedup with VirtualHandleStore" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.write("a.zig", "hit one\nhit two\nhit three\n");
    try fx.write("b.zig", "no match here\n");
    try fx.write("c.zig", "hit four\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    // Content mode deduplicates multiple matches in a.zig into unique_paths.
    const res_content = try execute(arena, &c, .{ .pattern = "hit" });
    try testing.expectEqual(@as(u32, 4), res_content.total);
    try testing.expectEqual(@as(usize, 2), res_content.unique_paths.len);
    try testing.expectEqualStrings("a.zig", res_content.unique_paths[0]);
    try testing.expectEqualStrings("c.zig", res_content.unique_paths[1]);

    // Count mode reports per-file counts and total hits.
    const res_count = try execute(arena, &c, .{ .pattern = "hit", .count = true });
    try testing.expectEqual(GrepMode.count, res_count.mode);
    try testing.expectEqual(@as(u32, 4), res_count.total);
    try testing.expectEqual(@as(usize, 2), res_count.rows.count.len);
    try testing.expectEqualStrings("a.zig", res_count.rows.count[0].path);
    try testing.expectEqual(@as(u32, 3), res_count.rows.count[0].count);
    try testing.expectEqualStrings("c.zig", res_count.rows.count[1].path);
    try testing.expectEqual(@as(u32, 1), res_count.rows.count[1].count);

    // Register unique_paths into VirtualHandleStore for qid composition.
    var handles = query_session.VirtualHandleStore.init(testing.allocator);
    defer handles.deinit();
    const qid = try res_content.register_handle(&handles, "q1-ab", "{\"pattern\":\"hit\"}");
    try testing.expectEqualStrings("q1-ab", qid);
    const saved = handles.get("q1-ab").?;
    try testing.expectEqual(@as(usize, 2), saved.paths.len);
    try testing.expectEqualStrings("a.zig", saved.paths[0]);
    try testing.expectEqualStrings("c.zig", saved.paths[1]);
}

test "unified_grep: a cut by max or by the byte budget says shown S of T" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.write(
        "big.txt",
        "hit payload line number one with extra text\n" ++
            "hit payload line number two with extra text\n" ++
            "hit payload line number three with extra text\n" ++
            "hit payload line number four with extra text\n" ++
            "hit payload line number five with extra text\n",
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = fx.ctx();

    const capped = try execute(arena, &c, .{ .pattern = "hit", .max = 2 });
    try testing.expect(capped.truncated);
    try testing.expectEqual(@as(u32, 5), capped.total);
    try testing.expectEqual(@as(usize, 2), capped.rows.content.len);
    try testing.expect(std.mem.find(u8, capped.text, "shown: 2 of 5 matches (limit=5 shows all)\n") !=
        null);

    // A byte budget cut also says how many rows are shown.
    c.max_output_bytes = 256;
    const budget_hit = try execute(arena, &c, .{ .pattern = "hit" });
    try testing.expect(budget_hit.truncated);
    try testing.expect(std.mem.find(u8, budget_hit.text, " of 5 matches (limit=5 shows all)\n") !=
        null);
}

test "unified_grep: content and file texts are fx2 rows grouped per path" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    try fx.write("src/a.zig",
        \\pub fn send() void {}
        \\pub fn main() void {
        \\    send();
        \\}
        \\
    );
    try fx.write("src/b.zig",
        \\pub fn other() void {
        \\    _ = send;
        \\}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = fx.ctx();

    const hits = try execute(arena, &c, .{ .pattern = "send" });
    try testing.expectEqualStrings(
        "summary: 3 occurrences of send in 2 files\n" ++
            "shown: all\n" ++
            "\"src/a.zig\"[2]{line,role,enclosing,text:raw}:\n" ++
            "  1#4d,def,send,pub fn send() void {}\n" ++
            "  3#34,call,main,send();\n" ++
            "\"src/b.zig\"[1]:\n" ++
            "  2#62,ref,other,_ = send;\n",
        hits.text,
    );

    const cut = try execute(arena, &c, .{ .pattern = "send", .max = 2 });
    try testing.expectEqualStrings(
        "summary: 3 occurrences of send in 2 files\n" ++
            "shown: 2 of 3 matches (limit=3 shows all)\n" ++
            "\"src/a.zig\"[2]{line,role,enclosing,text:raw}:\n" ++
            "  1#4d,def,send,pub fn send() void {}\n" ++
            "  3#34,call,main,send();\n",
        cut.text,
    );

    const files = try execute(arena, &c, .{});
    try testing.expectEqualStrings(
        "summary: 2 files in 1 folder\n\"src/\"[2]: a.zig,b.zig\n",
        files.text,
    );

    const one = try execute(arena, &c, .{ .max = 1 });
    try testing.expectEqualStrings(
        "summary: 2 files in 1 folder\n" ++
            "shown: 1 of 2 files (limit=2 shows all)\n" ++
            "\"src/\"[1]: a.zig\n",
        one.text,
    );
}

test "unified_grep: unconfined paths, invalid enums, and invalid regex" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.write("workspace/ok.txt", "hello\n");
    try fx.write("outside/ext.txt", "external_needle\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_root = try fx.tmp.dir.realPathFileAlloc(testing.io, "workspace", arena);
    const c: GrepContext = .{ .io = testing.io, .root_path = ws_root };

    // Invalid closed enums rejected strictly.
    try testing.expectError(error.InvalidEnum, CaseMode.parse("bogus"));
    try testing.expectError(error.InvalidEnum, GrepMode.parse("bogus"));
    try testing.expectError(
        error.InvalidEnum,
        parse_request_json(arena, "{\"pattern\":\"x\",\"case\":\"invalid\"}"),
    );
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"unknown_key\":true}"),
    );

    // Relative parent and absolute paths outside the workspace are allowed.
    const rel_res = try execute(arena, &c, .{ .path = "../outside", .pattern = "external_needle" });
    try testing.expectEqual(@as(u32, 1), rel_res.total);
    const abs_outside = try fx.tmp.dir.realPathFileAlloc(testing.io, "outside", arena);
    const abs_res = try execute(arena, &c, .{ .path = abs_outside, .pattern = "external_needle" });
    try testing.expectEqual(@as(u32, 1), abs_res.total);

    // Missing path returns error.MissingPath and actionable formatted error.
    try testing.expectError(
        error.MissingPath,
        execute(arena, &c, .{ .path = "does_not_exist" }),
    );
    const err_text = try format_error(arena, error.MissingPath, "does_not_exist");
    try testing.expect(std.mem.find(u8, err_text, "Next step:") != null);

    // Multi-path MissingPath reports the actual missing path, not req.paths[0].
    try testing.expectError(
        error.MissingPath,
        execute(arena, &c, .{ .paths = &.{ "ok.txt", "missing_second.txt" } }),
    );
    const multi_err = try format_error_with_context(arena, &c, error.MissingPath, "ok.txt");
    try testing.expect(std.mem.find(u8, multi_err, "missing_second.txt") != null);
    try testing.expect(std.mem.find(u8, multi_err, "path not found: ok.txt") == null);
    // Invalid regex rejected cleanly.
    try testing.expectError(
        error.InvalidRegex,
        execute(arena, &c, .{ .pattern = "[unclosed", .regex = true }),
    );

    // Single-file target works in both content and files modes.
    const single_hit = try execute(arena, &c, .{ .path = "ok.txt", .pattern = "hello" });
    try testing.expectEqual(@as(u32, 1), single_hit.total);
    try testing.expectEqualStrings("ok.txt", single_hit.unique_paths[0]);

    // ContextBudget scaling applies when active.
    const guard = context_budget.WindowGuard.enter(64 * 1024);
    defer guard.exit();
    const compact_res = try execute(arena, &c, .{});
    try testing.expectEqual(GrepMode.files, compact_res.mode);
}

test "unified_grep: limit and call options parse, and scratch_gpa bounds regex arena" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    for (0..600) |i| {
        try content.print(testing.allocator, "line {d}: alpha beta gamma delta epsilon\n", .{i});
    }
    try content.appendSlice(testing.allocator, "needle_target_row = 42;\n");
    try fx.write("a.zig", content.items);
    try fx.write("b.zig", content.items);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `limit`, `expect`, and `always` parse cleanly without InvalidRequest.
    const req = try parse_request_json(
        arena,
        "{\"pattern\":\"needle|target\",\"limit\":5,\"expect\":\"any\",\"always\":true}",
    );
    try testing.expectEqual(@as(?u32, 5), req.max);

    var c = fx.ctx();
    c.scratch_gpa = testing.allocator;
    const before_bytes = arena_state.queryCapacity();
    const res = try execute(arena, &c, req);
    const after_bytes = arena_state.queryCapacity();

    try testing.expectEqual(@as(u32, 2), res.total);
    try testing.expectEqual(@as(usize, 2), res.rows.content.len);
    // Per-file buffers and Pike VM runs must stay on scratch_gpa, not grow output arena.
    try testing.expect(after_bytes - before_bytes < 64 * 1024);

    // Regression: invalid UTF-8 lines switch regex_cache to byte mode inside a per-line
    // match_arena_state reset loop; cached programs must stay on scratch_gpa, not match_arena.
    try fx.write("latin1.txt", "ok\n\xff needle_target_row = 99;\n");
    const rx_req = try parse_request_json(
        arena,
        "{\"pattern\":\"needle.*row|other.*row\",\"regex\":true}",
    );
    const rx_res = try execute(arena, &c, rx_req);
    try testing.expectEqual(@as(u32, 3), rx_res.total);

    const multi_req = try parse_request_json(
        arena,
        "{\"patterns\":[\"needle.*row\",\"alpha.*epsilon\"],\"regex\":true,\"count\":true}",
    );
    const multi_res = try execute(arena, &c, multi_req);
    try testing.expect(multi_res.total >= 3);
}

test "unified_grep: a regex of literal alternatives matches as literals, at the regex's columns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The routing decision: only plain alternatives become literals.
    const two = try matcher_of(arena, "Open_Tool|open_tool", true);
    try testing.expectEqual(2, two.literals.len);
    try testing.expectEqualStrings("Open_Tool", two.literals[0]);
    try testing.expectEqualStrings("open_tool", two.literals[1]);
    try testing.expectEqualStrings("json.clone_value", (try matcher_of(
        arena,
        "json\\.clone_value",
        true,
    )).literal);
    const colons = try matcher_of(arena, "std::string", true);
    try testing.expectEqualStrings("std::string", colons.literal);
    try testing.expectEqualStrings("a|b", (try matcher_of(arena, "a|b", false)).literal);
    const regexes = [_][]const u8{
        "fn\\s+\\w+", "^tool_started|args", "a||b", "a|", "(?i)ab", "a\\",
    };
    for (regexes) |pattern| {
        const m = try matcher_of(arena, pattern, true);
        try testing.expectEqualStrings(pattern, m.regex.pattern);
    }

    // The same lines and first columns as the regex machine, on seeded random lines.
    const patterns = [_][]const u8{
        "ab|ba", "a_b|B:", "ab",      "a\\.b",             "a::b|b a",
        "A|b",   "a\\|b",  "b\\-a|a", "map_entry|ab ::|_",
    };
    const alphabet = "abAB_:.| -";
    var fast_matchers: [patterns.len]Matcher = undefined;
    for (patterns, 0..) |pattern, idx| {
        fast_matchers[idx] = try matcher_of(arena, pattern, true);
        try testing.expect(fast_matchers[idx] != .regex);
    }
    const LINE_COUNT = 2000;
    const LINE_MAX = 24;
    var lines_buf: [LINE_COUNT][LINE_MAX]u8 = undefined;
    var lines_len: [LINE_COUNT]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x5eed_1211);
    const random = prng.random();
    for (0..LINE_COUNT) |i| {
        const len = random.uintAtMost(usize, LINE_MAX);
        lines_len[i] = @intCast(len);
        for (lines_buf[i][0..len]) |*byte| {
            byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }
    }
    var cache: regex.Cache = .init(testing.allocator);
    defer cache.deinit();
    var scratch_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // Iterate (pattern, ignore_case) outside lines so the single-slot regex.Cache stays warm.
    for (patterns, fast_matchers) |pattern, fast| {
        const slow: Matcher = .{ .regex = .{ .pattern = pattern } };
        for ([_]bool{ false, true }) |ignore_case| {
            for (0..LINE_COUNT) |i| {
                _ = scratch_state.reset(.retain_capacity);
                const line = lines_buf[i][0..lines_len[i]];
                try testing.expectEqual(
                    try match_line(scratch, line, slow, ignore_case, &cache),
                    try match_line(scratch, line, fast, ignore_case, &cache),
                );
            }
        }
    }
}

/// Adds a random pattern to `out`: nested groups, alternations, repeats and zero-width parts.
fn random_pattern(random: std.Random, out: *std.Io.Writer, depth: u32) std.Io.Writer.Error!void {
    const atoms = [_][]const u8{
        "host",   "mail",    "re",       "k",    "s",
        "é",
        ".",      "\\w",     "[a-m]",    "[sS]", "\\b",
        "^",      "$",       "1",        "_",    ".*",
        "(?=ma)", "(?<!re)", "\\x73k",   "[^h]", "\\s",
        "(?:)",   "[k]",     ".*",       ".*",   "(?i:ma)",
        "\\Bs",   "HOST",    "(?-i:Ma)",
    };
    const repeats = [_][]const u8{ "*", "+", "?", "{2}", "{0,2}", "{,2}", "{1,}?", "{1,2}", "+?" };
    const branches = 1 + random.uintLessThan(u32, 3);
    for (0..branches) |branch| {
        if (branch > 0) try out.writeByte('|');
        for (0..random.uintAtMost(u32, 3)) |_| {
            if (depth > 0 and random.uintLessThan(u32, 3) == 0) {
                try out.writeAll(if (random.boolean()) "(" else "(?:");
                try random_pattern(random, out, depth - 1);
                try out.writeByte(')');
            } else {
                try out.writeAll(atoms[random.uintLessThan(usize, atoms.len)]);
            }
            if (random.uintLessThan(u32, 4) == 0) {
                try out.writeAll(repeats[random.uintLessThan(usize, repeats.len)]);
            }
        }
    }
}

test "unified_grep: the required literals of a regex reject no line that matches" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: regex.Cache = .init(testing.allocator);
    defer cache.deinit();

    const words = [_][]const u8{
        "host", "HOST", "mail", "Mail",    "re",       "k", "K", "s", "S",
        "ma",   "1",    "_",    " ",
        "é",
        "\xff", "h",    "x",    "\u{17F}", "\u{212A}",
    };
    const LINES_COUNT = 24;
    const PATTERNS_COUNT = 1500;
    var prng: std.Random.DefaultPrng = .init(0x5eed_2312);
    const random = prng.random();
    var rejected: u32 = 0;
    var matched: u32 = 0;
    for (0..PATTERNS_COUNT) |_| {
        _ = arena_state.reset(.retain_capacity);
        var text: std.Io.Writer.Allocating = .init(arena);
        if (random.boolean()) try text.writer.writeAll("(?i)");
        try random_pattern(random, &text.writer, 2);
        const pattern = text.written();
        const slow: Matcher = .{ .regex = .{ .pattern = pattern } };
        const fast: Matcher = .{ .regex = .{
            .pattern = pattern,
            .required = try .of(arena, pattern),
        } };
        const ignore_case = random.boolean();
        for (0..LINES_COUNT) |_| {
            var line: std.Io.Writer.Allocating = .init(arena);
            for (0..random.uintAtMost(u32, 6)) |_| {
                try line.writer.writeAll(words[random.uintLessThan(usize, words.len)]);
            }
            const bytes = line.written();
            var expected: std.ArrayList(LineMatch) = .empty;
            var actual: std.ArrayList(LineMatch) = .empty;
            match_line_rich(arena, bytes, slow, ignore_case, &cache, true, &expected) catch break;
            try match_line_rich(arena, bytes, fast, ignore_case, &cache, true, &actual);
            errdefer std.debug.print("pattern: {s}\nline: {s}\n", .{ pattern, bytes });
            try testing.expectEqualDeep(expected.items, actual.items);
            if (expected.items.len > 0) matched += 1;
            if (!fast.may_match(bytes, ignore_case)) rejected += 1;
        }
    }
    try testing.expect(matched > 1000);
    try testing.expect(rejected > 1000);

    // The forms that had no literal before: each one now rejects a line without its literals.
    const forms = [_][]const u8{
        "(?i)(host.*restart|restart.*host)",
        "(?i)(reattach|host.*restart)",
        "(?i)(mail.*(hold|block)|(hold|block).*mail)",
        "((alpha|beta)\\s+)+x?",
    };
    for (forms) |pattern| {
        const matcher = try matcher_of(arena, pattern, true);
        try testing.expect(!matcher.may_match("const value = other(1);", true));
    }
}

test "unified_grep: whole-file literal scan matches regex on CRLF, context, case, and alts" {
    var fix: TestFixture = undefined;
    try fix.init();
    defer fix.deinit();

    try fix.write("crlf.txt", "zero\r\nalpha beta\r\n\r\nALPHA gamma\r\nomega\r\n");
    try fix.write("notrail.txt", "first\nfoo.bar and foo_bar\nlast line");
    try fix.write("blank_end.txt", "head\nalpha\n\n");
    try fix.write("edge.txt", "alpha at byte zero\nomega before alpha\ncol1\tcol2\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = fix.ctx();

    const tab_alt = try matcher_of(arena, "alpha|col1\\tcol2", true);
    try testing.expectEqual(@as(usize, 2), tab_alt.literals.len);
    try testing.expectEqualStrings("col1\tcol2", tab_alt.literals[1]);

    const cases = [_]struct {
        pattern: []const u8,
        case: CaseMode,
        context: u32,
        count: bool,
    }{
        .{ .pattern = "alpha", .case = .sensitive, .context = 2, .count = false },
        .{ .pattern = "alpha", .case = .insensitive, .context = 2, .count = false },
        .{ .pattern = "alpha", .case = .smart, .context = 1, .count = false },
        .{ .pattern = "ALPHA", .case = .smart, .context = 1, .count = false },
        .{ .pattern = "foo\\.bar", .case = .sensitive, .context = 1, .count = false },
        .{ .pattern = "alpha|omega", .case = .sensitive, .context = 1, .count = false },
        .{ .pattern = "alpha|omega", .case = .insensitive, .context = 2, .count = false },
        .{ .pattern = "alpha|omega", .case = .sensitive, .context = 0, .count = true },
        .{ .pattern = "foo\\.bar|last", .case = .sensitive, .context = 2, .count = false },
        .{ .pattern = "alpha|col1\\tcol2", .case = .sensitive, .context = 1, .count = false },
        .{ .pattern = "col1\\tcol2|omega", .case = .sensitive, .context = 0, .count = true },
    };

    for (cases) |c| {
        const fast_res = try execute(arena, &ctx, .{
            .pattern = c.pattern,
            .regex = true,
            .case = c.case,
            .context = c.context,
            .count = c.count,
        });
        try testing.expect(fast_res.total > 0);
        // Force the regex path with a non-capturing group `(?:...)` around the same pattern.
        const forced_regex = try arena.print("(?:{s})", .{c.pattern});
        const slow_res = try execute(arena, &ctx, .{
            .pattern = forced_regex,
            .regex = true,
            .case = c.case,
            .context = c.context,
            .count = c.count,
        });
        try testing.expectEqual(slow_res.total, fast_res.total);
        try testing.expectEqual(slow_res.unique_paths.len, fast_res.unique_paths.len);
        if (c.count) {
            try testing.expectEqualStrings(slow_res.text, fast_res.text);
        } else {
            try testing.expectEqual(slow_res.rows.content.len, fast_res.rows.content.len);
            for (slow_res.rows.content, fast_res.rows.content) |s, f| {
                try testing.expectEqualStrings(s.path, f.path);
                try testing.expectEqual(s.line, f.line);
                try testing.expectEqual(s.col, f.col);
                try testing.expectEqualStrings(s.text, f.text);
                try testing.expectEqual(s.before.len, f.before.len);
                for (s.before, f.before) |sb, fb| {
                    try testing.expectEqual(sb.line, fb.line);
                    try testing.expectEqualStrings(sb.text, fb.text);
                }
                try testing.expectEqual(s.after.len, f.after.len);
                for (s.after, f.after) |sa, fa| {
                    try testing.expectEqual(sa.line, fa.line);
                    try testing.expectEqualStrings(sa.text, fa.text);
                }
            }
        }
    }
}

test "unified_grep: paths array searches multiple files and folders with dedup" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const target = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "const other = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/c.zig", .data = "const target = 3;\n" });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // Parse paths array from JSON and verify search hits both files without scanning b.zig.
    const parsed = try parse_request_json(
        arena,
        "{\"pattern\":\"target\",\"paths\":[\"a.zig\",\"sub\",\"a.zig\"]}",
    );
    try testing.expectEqual(@as(usize, 3), parsed.paths.len);

    const res = try execute(arena, &ctx, parsed);
    try testing.expectEqual(@as(u32, 2), res.total);
    try testing.expectEqual(@as(usize, 2), res.unique_paths.len);
    try testing.expectEqualStrings("a.zig", res.unique_paths[0]);
    try testing.expectEqualStrings("sub/c.zig", res.unique_paths[1]);

    // Reject path + paths together and empty paths.
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(
            arena,
            "{\"pattern\":\"target\",\"path\":\"a.zig\",\"paths\":[\"b.zig\"]}",
        ),
    );
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"target\",\"paths\":[]}"),
    );
}

test "unified_grep: the read gate hides denied folders, .env and hide trees from a root grep" {
    const capability = @import("capability.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "secrets");
    try tmp.dir.createDirPath(io, "private");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secrets/key.txt", .data = "TOKEN=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private/note.txt", .data = "TOKEN=2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "TOKEN=3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "TOKEN=4\n" });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Policy and sandbox both off: no gate, every file is a candidate.
    const open: GrepContext = .{ .io = io, .root_path = root_abs };
    const all = try execute(arena, &open, try parse_request_json(arena, "{\"pattern\":\"TOKEN\"}"));
    var saw_secret = false;
    for (all.unique_paths) |path| {
        if (std.mem.eql(u8, path, "secrets/key.txt")) saw_secret = true;
    }
    try testing.expect(saw_secret);

    // The policy denies `secrets` (deny_dirs) and the sandbox hides `private`.
    const DenyDirs = struct {
        fn allows(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error!bool {
            return std.mem.find(u8, path, "/secrets/") == null;
        }
    };
    var deny_context: u8 = 0;
    const hide_tree = try std.fs.path.join(arena, &.{ root_abs, "private" });
    const filter: capability.ReadFilter = try .init(arena, .{
        .cwd = root_abs,
        .sandbox = .{ .hide = &.{.{ .path = hide_tree, .tree = true }} },
        .on = true,
    }, .{ .context = &deny_context, .allows_fn = DenyDirs.allows });
    const Gate = struct {
        fn allows(
            context: *const anyopaque,
            scratch: Allocator,
            path: []const u8,
        ) Allocator.Error!bool {
            const read_filter: *const capability.ReadFilter = @ptrCast(@alignCast(context));
            return read_filter.allows(scratch, path);
        }
    };
    const gated: GrepContext = .{
        .io = io,
        .root_path = root_abs,
        .allows_read = .{ .context = &filter, .allows_fn = Gate.allows },
    };
    const request = try parse_request_json(arena, "{\"pattern\":\"TOKEN\"}");
    const kept = try execute(arena, &gated, request);
    try testing.expectEqual(@as(usize, 1), kept.unique_paths.len);
    try testing.expectEqualStrings("src/a.txt", kept.unique_paths[0]);
    // A direct path to a denied file finds nothing either.
    const env = try execute(
        arena,
        &gated,
        try parse_request_json(arena, "{\"pattern\":\"TOKEN\",\"path\":\".env\"}"),
    );
    try testing.expectEqual(@as(u32, 0), env.total);
}

test "unified_grep: a skipped file is an error by itself and a count in a folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("src/a.txt", "needle\n");
    try fixture.write("src/app.bin", "\x00\x01needle\x00");
    const large = try arena.alloc(u8, FILE_BYTES_MAX + 1);
    @memset(large, '\n');
    @memcpy(large[large.len - 6 ..], "needle");
    try fixture.write("src/large.txt", large);
    const ctx = fixture.ctx();

    const Direct = struct { path: []const u8, reason: []const u8 };
    for ([_]Direct{
        .{ .path = "src/app.bin", .reason = "binary" },
    }) |case| {
        const request: GrepRequest = .{ .pattern = "needle", .path = case.path };
        try testing.expectError(error.SkippedFile, execute(arena, &ctx, request));
        const shown = try format_error(arena, error.SkippedFile, case.path);
        try testing.expect(std.mem.find(u8, shown, case.path) != null);
        try testing.expect(std.mem.find(u8, shown, case.reason) != null);
        try testing.expect(std.mem.find(u8, shown, "binary=true") != null);
    }

    for ([_][]const u8{
        "{\"pattern\":\"needle\"}",
        "{\"pattern\":\"needle\",\"count\":true}",
        "{\"patterns\":[\"needle\",\"other\"]}",
        "{\"pattern\":\"needle\",\"multiline\":true}",
    }) |json| {
        const found = try execute(arena, &ctx, try parse_request_json(arena, json));
        try testing.expectEqual(@as(u32, 1), found.total);
        try testing.expectEqual(@as(u32, 1), found.skipped.binary);
        try testing.expectEqual(@as(u32, 1), found.skipped.too_large);
        try testing.expect(std.mem.endsWith(
            u8,
            found.text,
            "\nskipped: 1 binary (binary=true searches them), " ++
                "1 over 8 MiB: src/large.txt 8.0 MiB (huge=true searches them)\n",
        ));
    }
    const text_only = try execute(arena, &ctx, .{ .pattern = "needle", .path = "src/a.txt" });
    try testing.expect(std.mem.find(u8, text_only.text, "skipped") == null);
}

test "unified_grep: a walk that stops at its limit says so and names what is left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    const names = [_][]const u8{
        "top.txt",    "a/one.txt", "b/two.txt", "b/in/three.txt",
        "c/four.txt",
    };
    for (names) |path| try fixture.write(path, "needle\n");
    var ctx = fixture.ctx();
    ctx.walk_files_max = 2;

    // Each search goes on at the folders that the one before it named.
    var paths: []const []const u8 = &.{"."};
    var found: u32 = 0;
    var rounds: u32 = 0;
    while (paths.len > 0) : (rounds += 1) {
        try testing.expect(rounds < 8);
        const part = try execute(arena, &ctx, .{ .pattern = "needle", .paths = paths });
        found += part.total;
        paths = part.unentered.cut;
        const is_partial = std.mem.find(u8, part.text, "partial: stopped after") != null;
        try testing.expectEqual(paths.len > 0, is_partial);
        try testing.expectEqual(is_partial, part.unentered.is_partial());
    }
    try testing.expectEqual(5, found);
    try testing.expect(rounds > 1);
}

test "unified_grep: binary=true gives an excerpt for each match of binary files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("a.txt", "needle-1 text\n");
    try fixture.write("app.bin", "\x00\n\x02caf\xc3\xa9 needle-2 needle-3\xff\xfe\x00tail");
    const ctx = fixture.ctx();

    const found = try execute(arena, &ctx, .{ .pattern = "needle-(\\d)", .binary = true });
    const rows = found.rows.content;
    try testing.expectEqual(@as(u32, 3), found.total);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqual(@as(u32, 0), found.skipped.total());
    try testing.expectEqualStrings("a.txt", rows[0].path);
    for (rows[1..], [_][]const u8{ "needle-2", "needle-3" }) |row, match| {
        try testing.expectEqualStrings("app.bin", row.path);
        try testing.expectEqual(@as(u32, 2), row.line);
        try testing.expectEqualStrings("caf\xc3\xa9 needle-2 needle-3", row.text);
        try testing.expectEqualStrings(match, row.match);
        try testing.expectEqualStrings(match, row.text[row.col - 1 ..][0..match.len]);
        try testing.expectEqualStrings(match[7..], row.captures[0].?);
    }
    try testing.expect(std.mem.find(u8, found.text, "app.bin") != null);

    const counted = try execute(arena, &ctx, .{
        .pattern = "needle",
        .count = true,
        .binary = true,
        .path = "app.bin",
    });
    try testing.expectEqual(@as(u32, 2), counted.total);
    const several = try execute(
        arena,
        &ctx,
        try parse_request_json(arena, "{\"patterns\":[\"needle-2\",\"tail\"],\"binary\":true}"),
    );
    try testing.expectEqual(@as(u32, 2), several.total);

    for ([_][]const u8{
        "{\"pattern\":\"x\",\"binary\":true,\"context\":1}",
        "{\"pattern\":\"x\",\"binary\":true,\"multiline\":true}",
        "{\"pattern\":\"x\",\"binary\":true,\"kinds\":[\"code\"]}",
    }) |json| {
        const request = try parse_request_json(arena, json);
        try testing.expectError(error.InvalidRequest, execute(arena, &ctx, request));
    }
}

test "unified_grep: binary=true finds each match once across windows and in long runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    const ctx = fixture.ctx();
    const window = BINARY_WINDOW_BYTES;
    // Around each cut: the end of the window, and the carry a window reads again.
    const places = [_]usize{
        10,
        window - BINARY_CARRY_BYTES - 5,
        window - BINARY_CARRY_BYTES + 5,
        window - 5,
        window + 5,
        2 * window - BINARY_CARRY_BYTES - 5,
        3 * window,
    };
    // A file of short runs, then a file that is one run longer than a window.
    for ([_]u8{ 0, 'x' }) |filler| {
        const bytes = try arena.alloc(u8, 3 * window + 100);
        @memset(bytes, filler);
        bytes[0] = 0;
        for (places) |at| @memcpy(bytes[at..][0..9], "needle-77");
        try fixture.write("app.bin", bytes);
        for ([_][]const u8{ "needle-77", "ne+dle-[0-9]{2}" }) |pattern| {
            const found = try execute(arena, &ctx, .{
                .pattern = pattern,
                .path = "app.bin",
                .binary = true,
            });
            try testing.expectEqual(@as(u32, places.len), found.total);
            for (found.rows.content) |row| {
                try testing.expectEqualStrings("needle-77", row.match);
                try testing.expect(row.text.len <= LINE_PREVIEW_BYTES_MAX);
            }
        }
    }
    // A match keeps its context and its length across the cuts.
    const Cut = struct { filler: u8, at: usize, put: []const u8, pattern: []const u8, total: u32 };
    const long_run = try arena.alloc(u8, 70_000);
    @memset(long_run, 'q');
    const k_run: [60]u8 = @splat('k');
    for ([_]Cut{
        .{ .filler = 'x', .at = window - 3, .put = "foobar", .pattern = "(?<=foo)bar", .total = 1 },
        .{ .filler = 'x', .at = window - 3, .put = "foobar", .pattern = "\\bbar", .total = 0 },
        .{ .filler = 'x', .at = window - 3, .put = "foo bar", .pattern = "\\bbar", .total = 1 },
        .{ .filler = 'x', .at = window - 3, .put = "foobar", .pattern = "foo(?!bar)", .total = 0 },
        .{ .filler = 'x', .at = 10, .put = "", .pattern = "x+", .total = 1 },
        .{ .filler = 0, .at = window - 1000, .put = long_run, .pattern = "q+", .total = 1 },
        // Too large for one pass over a window: the parts get smaller.
        .{ .filler = 'x', .at = window - 3, .put = &k_run, .pattern = "k{60}", .total = 1 },
    }) |case| {
        errdefer std.debug.print("pattern: {s}\n", .{case.pattern});
        const bytes = try arena.alloc(u8, 2 * window + 100);
        @memset(bytes, case.filler);
        bytes[0] = 0;
        @memcpy(bytes[case.at..][0..case.put.len], case.put);
        try fixture.write("app.bin", bytes);
        const found = try execute(arena, &ctx, .{
            .pattern = case.pattern,
            .path = "app.bin",
            .binary = true,
        });
        try testing.expectEqual(case.total, found.total);
    }
    const foos = try arena.alloc(u8, 1 + 4 * 1023 + 6);
    foos[0] = 0;
    for (0..1023) |n| @memcpy(foos[1 + 4 * n ..][0..4], "foo ");
    @memcpy(foos[foos.len - 6 ..], "foofoo");
    try fixture.write("app.bin", foos);
    const words = try execute(arena, &ctx, .{
        .pattern = "\\bfoo",
        .path = "app.bin",
        .binary = true,
    });
    try testing.expectEqual(@as(u32, 1024), words.total);
    // More matches in one run than one pass of the line search returns.
    const dense = try arena.alloc(u8, 1 + 3 * (2 * REGEX_PASS_MATCHES + 1));
    dense[0] = 0;
    for (0..(dense.len - 1) / 3) |n| @memcpy(dense[1 + 3 * n ..][0..3], "ab.");
    try fixture.write("app.bin", dense);
    const found = try execute(arena, &ctx, .{ .pattern = "ab", .path = "app.bin", .binary = true });
    try testing.expectEqual(@as(u32, 2 * REGEX_PASS_MATCHES + 1), found.total);
}

test "unified_grep: skip counts, errors and binary=true show no denied, hidden or secret file" {
    const capability = @import("capability.zig");
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    const closed = [_][]const u8{
        "secrets/key.bin",
        "private/note.bin",
        "Library/Keychains/login.keychain-db",
        "Library/Application Support/Google/Chrome/Default/Login Data",
        ".config/chromium/Default/Cookies",
    };
    for (closed) |path| try fixture.write(path, "\x00TOKEN=1\x00");
    try fixture.write("src/app.bin", "\x00TOKEN=2\x00");
    try fixture.tmp.dir.symLink(io, "../Library/Keychains/login.keychain-db", "src/link.bin", .{});

    const DenyDirs = struct {
        fn allows(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error!bool {
            return std.mem.find(u8, path, "/secrets/") == null;
        }
    };
    const Gate = struct {
        fn allows(
            context: *const anyopaque,
            scratch: Allocator,
            path: []const u8,
        ) Allocator.Error!bool {
            const read_filter: *const capability.ReadFilter = @ptrCast(@alignCast(context));
            return read_filter.allows(scratch, path);
        }
    };
    var deny_context: u8 = 0;
    const hide_tree = try std.fs.path.join(arena, &.{ fixture.root_path, "private" });
    const filter: capability.ReadFilter = try .init(arena, .{
        .cwd = fixture.root_path,
        .home = fixture.root_path,
        .io = io,
        .sandbox = .{ .hide = &.{.{ .path = hide_tree, .tree = true }} },
        .on = true,
    }, .{ .context = &deny_context, .allows_fn = DenyDirs.allows });
    var gated = fixture.ctx();
    gated.allows_read = .{ .context = &filter, .allows_fn = Gate.allows };

    const folder = try execute(arena, &gated, .{ .pattern = "TOKEN" });
    try testing.expectEqual(SkipCounts{ .binary = 1 }, folder.skipped);
    const searched = try execute(arena, &gated, .{ .pattern = "TOKEN", .binary = true });
    try testing.expectEqual(@as(u32, 1), searched.total);
    try testing.expectEqualStrings("src/app.bin", searched.unique_paths[0]);
    // A closed file by its own path answers as an empty search, not as a skipped file.
    for (closed ++ [_][]const u8{"src/link.bin"}) |path| for ([_]bool{ false, true }) |binary| {
        const direct = try execute(
            arena,
            &gated,
            .{ .pattern = "TOKEN", .path = path, .binary = binary },
        );
        try testing.expectEqual(@as(u32, 0), direct.total);
        try testing.expectEqual(@as(u32, 0), direct.skipped.total());
        try testing.expect(std.mem.find(u8, direct.text, "skipped") == null);
    };
}
test "unified_grep: the read gate skips links to .env or a hidden tree and `..` to a denied path" {
    const capability = @import("capability.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "secrets");
    try tmp.dir.createDirPath(io, "private");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secrets/key.txt", .data = "TOKEN=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private/note.txt", .data = "TOKEN=2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "TOKEN=3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.txt", .data = "TOKEN=4\n" });
    try tmp.dir.symLink(io, ".env", "innocent.txt", .{});
    try tmp.dir.symLink(io, "private", "view", .{ .is_directory = true });
    // `src/deep/../key.txt` is `src/key.txt` by name, and `secrets/key.txt` by the link.
    try tmp.dir.createDirPath(io, "secrets/sub");
    try tmp.dir.symLink(io, "../secrets/sub", "src/deep", .{ .is_directory = true });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The policy denies the `secrets` folder by its path; the sandbox hides `private`.
    const DenyPrefix = struct {
        fn allows(context: *anyopaque, _: Allocator, path: []const u8) Allocator.Error!bool {
            const prefix: *const []const u8 = @ptrCast(@alignCast(context));
            return !std.mem.startsWith(u8, path, prefix.*);
        }
    };
    var denied_prefix: []const u8 = try std.fmt.allocPrint(arena, "{s}/secrets/", .{root_abs});
    const hide = [_]@import("../sandbox/profile.zig").Hide{.{
        .path = try std.fs.path.join(arena, &.{ root_abs, "private" }),
        .tree = true,
    }};
    const filter: capability.ReadFilter = try .init(arena, .{
        .cwd = root_abs,
        .io = io,
        .sandbox = .{ .hide = &hide },
        .on = true,
    }, .{ .context = @ptrCast(&denied_prefix), .allows_fn = DenyPrefix.allows });
    const Gate = struct {
        fn allows(
            context: *const anyopaque,
            scratch: Allocator,
            path: []const u8,
        ) Allocator.Error!bool {
            const read_filter: *const capability.ReadFilter = @ptrCast(@alignCast(context));
            return read_filter.allows(scratch, path);
        }
    };
    const gated: GrepContext = .{
        .io = io,
        .root_path = root_abs,
        .allows_read = .{ .context = &filter, .allows_fn = Gate.allows },
    };
    const root_request = try parse_request_json(arena, "{\"pattern\":\"TOKEN\"}");
    const kept = try execute(arena, &gated, root_request);
    try testing.expectEqual(@as(usize, 1), kept.unique_paths.len);
    try testing.expectEqualStrings("src/a.txt", kept.unique_paths[0]);
    // A direct path through a link or a `..` finds nothing either.
    const direct = [_][]const u8{
        "innocent.txt",        "view/note.txt", "src/../secrets/key.txt",
        "src/deep/../key.txt", "src/deep/..",
    };
    for (direct) |path| {
        errdefer std.debug.print("found through: {s}\n", .{path});
        const json = try std.json.Stringify.valueAlloc(
            arena,
            .{ .pattern = "TOKEN", .path = path },
            .{},
        );
        const res = try execute(arena, &gated, try parse_request_json(arena, json));
        try testing.expectEqual(@as(u32, 0), res.total);
    }
}

test "unified_grep: a file that turns into a link after the read gate stays closed" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("secrets/key.txt", "TOKEN=1\n");
    try fixture.write("secrets/key.bin", "\x00TOKEN=2\x00");
    // The gate passes the file by its name, and then the file changes.
    const Swap = struct {
        dir: Io.Dir,
        target: []const u8,
        fn allows(
            context: *const anyopaque,
            _: Allocator,
            path: []const u8,
        ) Allocator.Error!bool {
            const swap: *const @This() = @ptrCast(@alignCast(context));
            if (std.mem.endsWith(u8, path, "/open.bin")) {
                swap.dir.deleteFile(testing.io, "open.bin") catch return false;
                swap.dir.symLink(testing.io, swap.target, "open.bin", .{}) catch return false;
            }
            return std.mem.find(u8, path, "/secrets/") == null;
        }
    };
    var root = try Io.Dir.cwd().openDir(io, fixture.root_path, .{});
    defer root.close(io);
    for ([_][]const u8{ "secrets/key.txt", "secrets/key.bin" }) |target| {
        root.deleteFile(io, "open.bin") catch |err|
            try testing.expectEqual(error.FileNotFound, err);
        try fixture.write("open.bin", "\x00nothing\x00");
        const swap: Swap = .{ .dir = root, .target = target };
        var gated = fixture.ctx();
        gated.allows_read = .{ .context = &swap, .allows_fn = Swap.allows };
        const found = try execute(arena, &gated, .{
            .pattern = "TOKEN",
            .path = "open.bin",
            .binary = true,
        });
        try testing.expectEqual(@as(u32, 0), found.total);
        // The swap took place: without the gate the same search finds the text.
        const plain = fixture.ctx();
        const open = try execute(arena, &plain, .{
            .pattern = "TOKEN",
            .path = "open.bin",
            .binary = true,
        });
        try testing.expectEqual(@as(u32, 1), open.total);
    }
}

test "unified_grep: word-boundary fast path and regex prefilter" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "term.odin", .data =
        \\append_span :: proc() {}
        \\end_span :: proc() {}
        \\end_span_extra :: proc() {}
        \\Tool_Call_Data :: struct {}
        \\
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // \bend_span\b compiles to Matcher.word and matches only whole-word occurrences.
    const word_m = try matcher_of(arena, "\\bend_span\\b", true);
    try testing.expect(word_m == .word);
    try testing.expectEqualStrings("end_span", word_m.word);
    const word_res = try execute(arena, &ctx, .{ .pattern = "\\bend_span\\b", .regex = true });
    try testing.expectEqual(@as(u32, 1), word_res.total);
    try testing.expectEqual(@as(u32, 2), word_res.rows.content[0].line);

    // General regex extracts required literal prefilter cleanly and respects optional/flag syntax.
    try testing.expectEqualStrings(
        "Tool_Call_Data",
        required_literal_of("^\\s*Tool_Call_Data\\s*::"),
    );
    try testing.expectEqualStrings("a", required_literal_of("ab?c"));
    try testing.expectEqualStrings("", required_literal_of("foo|bar"));
    try testing.expectEqualStrings("", required_literal_of("(?i)\\bend_span\\b"));
    // POSIX classes, hex escapes, and {,M}/{+0,M} must not produce false-negative prefilters.
    try testing.expectEqualStrings("", required_literal_of("[[:digit:]]+"));
    try testing.expectEqualStrings("", required_literal_of("[[:alpha:]foo]"));
    try testing.expectEqualStrings("", required_literal_of("\\x41"));
    try testing.expectEqualStrings("", required_literal_of("\\u0041"));
    try testing.expectEqualStrings("", required_literal_of("\\u{41}"));
    try testing.expectEqualStrings("fo", required_literal_of("foo{,3}"));
    try testing.expectEqualStrings("fo", required_literal_of("foo{+0,3}"));
    try testing.expectEqualStrings("", required_literal_of("\\p{L}+"));
    try testing.expectEqualStrings("", required_literal_of("\\P{Nd}+"));
    try testing.expectEqualStrings("", required_literal_of("\\pL+"));
    const alt_m = try regex_matcher(arena, "fn foo\\(|struct Bar\\b|const Baz\\s*=");
    try testing.expect(alt_m == .regex);
    try testing.expectEqualStrings("", alt_m.regex.prefilter);
    try testing.expect(alt_m.regex.alt_exact.enabled);
    try testing.expect(alt_m.may_match("pub struct Bar { x: u32 }", false));
    try testing.expect(!alt_m.may_match("unrelated line without any branch", false));
    try testing.expect(alt_m.may_match("CONST BAZ = 1", true));
    try testing.expect(!pattern_has_capture_group("[]()]"));
    try testing.expect(pattern_has_capture_group("[[:alpha:]](a)"));
    const re_res = try execute(arena, &ctx, .{
        .pattern = "^\\s*Tool_Call_Data\\s*::",
        .regex = true,
    });
    try testing.expectEqual(@as(u32, 1), re_res.total);
    try testing.expectEqual(@as(u32, 4), re_res.rows.content[0].line);
}
test "unified_grep: wrapped and large multi-literal alternations activate BigMulti prefilter soundly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var body: std.ArrayList(u8) = .empty;
    for (0..48) |i| {
        if (i > 0) try body.append(arena, '|');
        try body.print(arena, "fn_target_{d:0>2}", .{i});
    }
    const wb_pat = try std.fmt.allocPrint(arena, "\\b({s})\\b", .{body.items});
    const wb_m = try regex_matcher(arena, wb_pat);
    try testing.expect(wb_m == .regex);
    try testing.expect(wb_m.regex.alt_exact.enabled and wb_m.regex.alt_exact.big.len == 1);
    try testing.expect(wb_m.may_match("call fn_target_47(x)", false));
    try testing.expect(!wb_m.may_match("totally unrelated code line", false));

    const lb_pat = try std.fmt.allocPrint(arena, "(?<!fn )\\b(?<nm>{s})\\s*\\(", .{body.items});
    const lb_m = try regex_matcher(arena, lb_pat);
    try testing.expect(lb_m == .regex);
    try testing.expect(lb_m.regex.alt_exact.enabled);
    try testing.expect(lb_m.may_match("res = fn_target_00()", false));
    try testing.expect(!lb_m.may_match("nothing matching here", false));

    // Optional group and inline flag group stay conservative (no unsound prefilter).
    const opt_m = try regex_matcher(arena, "(foo|bar)?baz_opt?");
    try testing.expect(!opt_m.regex.alt_exact.enabled);
    const ci_flag_m = try regex_matcher(arena, "(?i)\\b(alpha|beta)\\b");
    try testing.expect(!ci_flag_m.regex.alt_exact.enabled);
}

test "unified_grep: implicit invalid regex falls back to literal; explicit regex=true errors" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "call.odin", .data = "apply_api(x, y)\n" });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // Omitted regex defaults to literal fallback when the pattern is not valid RE2.
    const implicit = try parse_request_json(arena, "{\"pattern\":\"apply_api(\"}");
    try testing.expect(!implicit.regex_explicit);
    const res = try execute(arena, &ctx, implicit);
    try testing.expectEqual(@as(u32, 1), res.total);
    try testing.expect(
        std.mem.startsWith(u8, res.text, "note: invalid regex, searched literally\n"),
    );

    // Explicit regex=true still fails with InvalidRegex.
    const explicit = try parse_request_json(arena, "{\"pattern\":\"apply_api(\",\"regex\":true}");
    try testing.expect(explicit.regex_explicit);
    try testing.expectError(error.InvalidRegex, execute(arena, &ctx, explicit));
}
test "unified_grep: a regex limit is an error, never a search with fewer rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ctx = fixture.ctx();

    // More matches than one run of the engine gives: in a file, and in one line.
    const matches = 8000;
    var lines: std.ArrayList(u8) = .empty;
    for (0..matches) |_| try lines.appendSlice(arena, "abcd\n");
    try fixture.write("many/lines.txt", lines.items);
    std.mem.replaceScalar(u8, lines.items, '\n', ' ');
    try fixture.write("many/one_line.txt", lines.items);
    for ([_][]const u8{ "many/lines.txt", "many/one_line.txt" }) |path| {
        for ([_]bool{ false, true }) |multiline| {
            const found = try execute(arena, &ctx, .{
                .pattern = "(a)(b)(c)(d)",
                .path = path,
                .extract = true,
                .multiline = multiline,
                .scan_max = 2 * matches,
            });
            try testing.expectEqual(@as(u32, matches), found.total);
        }
    }

    // A long alternation over a long text needs too much work: the file is named.
    var words: std.ArrayList(u8) = .empty;
    try words.appendSlice(arena, "\\b(?<w>");
    for (0..300) |number| {
        if (number > 0) try words.append(arena, '|');
        try words.appendSlice(arena, try arena.print("name{d}", .{number}));
    }
    try words.appendSlice(arena, ")\\b");
    var long: std.ArrayList(u8) = .empty;
    for (0..32) |_| try long.appendSlice(arena, lines.items);
    try long.appendSlice(arena, "name7\n");
    try fixture.write("wide/long.txt", long.items);
    try fixture.write("wide/short.txt", "name8\n");
    var request: GrepRequest = .{
        .pattern = words.items,
        .path = "wide",
        .extract = true,
        .multiline = true,
    };
    const failed = execute(arena, &ctx, request);
    try testing.expectError(error.RegexTooLarge, failed);
    try testing.expect(std.mem.find(
        u8,
        try format_error(arena, error.RegexTooLarge, "wide"),
        "wide/long.txt",
    ) != null);
    request.path = "wide/short.txt";
    try testing.expectEqual(@as(u32, 1), (try execute(arena, &ctx, request)).total);

    // A pattern over the size limit is not searched as a literal text.
    while (words.items.len <= regex.PATTERN_MAX) try words.appendSlice(arena, "|name8");
    request.pattern = words.items;
    request.multiline = null;
    request.regex_explicit = false;
    try testing.expectError(error.PatternTooLarge, execute(arena, &ctx, request));
}

test "unified_grep: a literal a|b that matches nothing searches its | alternatives" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one.zig", .data = "fn map_entry() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.zig", .data = "const clone_value = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bar.txt", .data = "left|right\n" });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // No line has the whole text: each alternative is searched as a literal, with a note.
    const alternatives = try execute(arena, &ctx, try parse_request_json(
        arena,
        "{\"pattern\":\"map_entry|clone_value|destroy_value\",\"regex\":false}",
    ));
    try testing.expectEqual(@as(u32, 2), alternatives.total);
    try testing.expect(std.mem.startsWith(u8, alternatives.text, LITERAL_ALTERNATIVES_NOTE));
    try testing.expect(std.mem.find(u8, alternatives.text, "one.zig") != null);
    try testing.expect(std.mem.find(u8, alternatives.text, "two.zig") != null);

    // A line has the whole text: the literal is the answer, with no note.
    const whole = try execute(arena, &ctx, try parse_request_json(
        arena,
        "{\"pattern\":\"left|right\",\"regex\":false}",
    ));
    try testing.expectEqual(@as(u32, 1), whole.total);
    try testing.expect(std.mem.find(u8, whole.text, "note:") == null);

    // No alternative matches, or there is only one: the empty result stays as it was.
    for ([_][]const u8{ "no_such_a|no_such_b", "map_entry|", "(q.q|zzz" }) |pattern| {
        const none = try execute(arena, &ctx, .{ .pattern = pattern, .regex = false });
        try testing.expectEqual(@as(u32, 0), none.total);
        try testing.expectEqualStrings("No matches.", none.text);
    }
}

test "unified_grep: missing path surfaces missing.zig hints without leaking root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/router.zig",
        .data = "pub fn route() void {}\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    try testing.expectError(
        error.MissingPath,
        execute(arena, &ctx, .{ .path = "src/roter.zig", .pattern = "route" }),
    );
    const err_text = try format_error(arena, error.MissingPath, "src/roter.zig");
    try testing.expect(std.mem.find(u8, err_text, "Nearest folder that exists: src") != null);
    try testing.expect(std.mem.find(u8, err_text, "Close names there: router.zig") != null);
    try testing.expect(std.mem.find(
        u8,
        err_text,
        "Next step: pass the existing folder above to grep{pattern=..., path=...} " ++
            "or use a confirmed name above; never guess filenames.",
    ) != null);
    try testing.expect(std.mem.find(u8, err_text, "with no pattern") == null);
    try testing.expect(std.mem.find(u8, err_text, root_abs) == null);

    // Large nearest folder with no close name points to the scoped query{from="files", path=...}.
    try tmp.dir.createDirPath(io, "big");
    var buf: [32]u8 = undefined;
    for (0..35) |i| {
        const sub = std.fmt.bufPrint(&buf, "big/item_{d:0>2}.zig", .{i}) catch unreachable;
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "" });
    }
    try testing.expectError(
        error.MissingPath,
        execute(arena, &ctx, .{ .path = "big/peer", .pattern = "x" }),
    );
    const big_err = try format_error(arena, error.MissingPath, "big/peer");
    try testing.expect(std.mem.find(
        u8,
        big_err,
        "files{path=\"big\", depth=1} lists them",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        big_err,
        "Next step: pass the existing folder above to grep{pattern=..., path=...} " ++
            "or run the query above to list it; never guess filenames.",
    ) != null);
}

test "unified_grep: parallel scan across 32 files preserves deterministic order and counts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg");

    for (0..32) |i| {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "pkg/f_{d:0>2}.zig", .{i}) catch unreachable;
        var body_buf: [192]u8 = undefined;
        const body = if (i % 3 == 0)
            std.fmt.bufPrint(
                &body_buf,
                "// header {d}\npub fn hit_{d}() void {{}}\n// footer {d}\n",
                .{ i, i, i },
            ) catch unreachable
        else
            std.fmt.bufPrint(&body_buf, "// no match {d}\n", .{i}) catch unreachable;
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = body });
    }

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // 1. Literal content search with context lines across > PARALLEL_FILES_MIN files.
    const lit = try execute(arena, &ctx, .{
        .pattern = "pub fn hit_",
        .context = 1,
    });
    // i in 0..31 divisible by 3 -> 11 files: 0, 3, 6, ..., 30.
    try testing.expectEqual(@as(u32, 11), lit.total);
    try testing.expectEqual(@as(usize, 11), lit.unique_paths.len);
    try testing.expectEqual(@as(usize, 11), lit.rows.content.len);
    try testing.expectEqualStrings("pkg/f_00.zig", lit.rows.content[0].path);
    try testing.expectEqualStrings("pkg/f_30.zig", lit.rows.content[10].path);
    try testing.expectEqual(@as(usize, 1), lit.rows.content[0].before.len);
    try testing.expectEqual(@as(usize, 1), lit.rows.content[0].after.len);

    // 2. Regex content search with max_rows truncation preserves total_hits and unique_paths.
    const rx = try execute(arena, &ctx, .{
        .pattern = "hit_[0-9]+\\(",
        .regex = true,
        .max = 4,
    });
    try testing.expectEqual(@as(u32, 11), rx.total);
    try testing.expectEqual(@as(usize, 11), rx.unique_paths.len);
    try testing.expectEqual(@as(usize, 4), rx.rows.content.len);
    try testing.expect(rx.truncated);
    try testing.expectEqualStrings("pkg/f_00.zig", rx.rows.content[0].path);
    try testing.expectEqualStrings("pkg/f_09.zig", rx.rows.content[3].path);

    // 3. Count mode across 32 files preserves deterministic order and totals.
    const cnt = try execute(arena, &ctx, .{
        .pattern = "pub fn hit_",
        .count = true,
    });
    try testing.expectEqual(@as(u32, 11), cnt.total);
    try testing.expectEqual(@as(usize, 11), cnt.rows.count.len);
    try testing.expectEqualStrings("pkg/f_00.zig", cnt.rows.count[0].path);
    try testing.expectEqualStrings("pkg/f_30.zig", cnt.rows.count[10].path);
}

test "unified_grep: patterns over cap report limit and limit over cap clamps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // PATTERNS_MAX + 3 patterns returns InvalidRequest with actionable detail.
    const over_cap = PATTERNS_MAX + 3;
    var many_buf: std.ArrayList(u8) = .empty;
    defer many_buf.deinit(testing.allocator);
    try many_buf.appendSlice(testing.allocator, "{\"patterns\":[");
    for (0..over_cap) |i| {
        if (i > 0) try many_buf.append(testing.allocator, ',');
        try many_buf.print(testing.allocator, "\"p{d}\"", .{i});
    }
    try many_buf.appendSlice(testing.allocator, "]}");

    try testing.expectError(error.InvalidRequest, parse_request_json(arena, many_buf.items));
    const patterns_err = try format_error(arena, error.InvalidRequest, "");
    try testing.expect(
        std.mem.find(u8, patterns_err, "Error: invalid grep request arguments.") != null,
    );
    try testing.expect(std.mem.find(u8, patterns_err, "patterns") != null);
    var max_str_buf: [16]u8 = undefined;
    const max_str = std.fmt.bufPrint(&max_str_buf, "{d}", .{PATTERNS_MAX}) catch unreachable;
    var over_str_buf: [16]u8 = undefined;
    const over_str = std.fmt.bufPrint(&over_str_buf, "{d}", .{over_cap}) catch unreachable;
    try testing.expect(std.mem.find(u8, patterns_err, max_str) != null);
    try testing.expect(std.mem.find(u8, patterns_err, over_str) != null);

    // limit=5000 and max=5000 (> MAX_RESULTS_CAP = 2000) clamp cleanly to MAX_RESULTS_CAP.
    const clamped_limit = try parse_request_json(arena, "{\"pattern\":\"x\",\"limit\":5000}");
    try testing.expectEqual(@as(?u32, MAX_RESULTS_CAP), clamped_limit.max);
    const clamped_max = try parse_request_json(arena, "{\"pattern\":\"x\",\"max\":5000}");
    try testing.expectEqual(@as(?u32, MAX_RESULTS_CAP), clamped_max.max);

    // limit=0 still errors with field and range detail.
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"x\",\"limit\":0}"),
    );
    const limit_err = try format_error(arena, error.InvalidRequest, "");
    try testing.expect(std.mem.find(u8, limit_err, "limit") != null);
    try testing.expect(std.mem.find(u8, limit_err, "2000") != null);
    try testing.expect(std.mem.find(u8, limit_err, "0") != null);

    // context=99 clamps cleanly to CONTEXT_MAX, while context=-1 errors with field and cap detail.
    const clamped_ctx = try parse_request_json(arena, "{\"pattern\":\"x\",\"context\":99}");
    try testing.expectEqual(CONTEXT_MAX, clamped_ctx.context);
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"x\",\"context\":-1}"),
    );
    const ctx_err = try format_error(arena, error.InvalidRequest, "");
    try testing.expect(std.mem.find(u8, ctx_err, "context") != null);
    try testing.expect(std.mem.find(u8, ctx_err, "20") != null);
    try testing.expect(std.mem.find(u8, ctx_err, "-1") != null);
}

test "unified_grep: context=N emits full-line #tag on context and match lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const before_line = "const before_ctx = 1;";
    const as: [320]u8 = @splat('a');
    const long_match = "needle " ++ as ++ " tail";
    const after_line = "const after_ctx = 2;";
    const before_ctx = [_]ContextLine{.{ .line = 1, .text = before_line }};
    const after_ctx = [_]ContextLine{.{ .line = 3, .text = after_line }};
    const rows = [_]ContentRow{.{
        .path = "src/sample.zig",
        .line = 2,
        .col = 1,
        .text = long_match,
        .role = .ref,
        .before = &before_ctx,
        .after = &after_ctx,
    }};
    var truncated = false;
    const out = try format_context_text(arena, "needle", &rows, 1, 1, 4096, &truncated);

    const t1 = model_text.line_tag(before_line);
    const t2 = model_text.line_tag(long_match);
    const t3 = model_text.line_tag(after_line);
    const want1 = try std.fmt.allocPrint(arena, "  1#{s}-{s}\n", .{ &t1, before_line });
    const want2 = try std.fmt.allocPrint(
        arena,
        "  2#{s}:{s}\n",
        .{ &t2, clip_preview(long_match) },
    );
    const want3 = try std.fmt.allocPrint(arena, "  3#{s}-{s}\n", .{ &t3, after_line });
    try testing.expect(std.mem.find(u8, out, want1) != null);
    try testing.expect(std.mem.find(u8, out, want2) != null);
    try testing.expect(std.mem.find(u8, out, want3) != null);
    try testing.expect(!std.mem.eql(u8, &t2, &model_text.line_tag(clip_preview(long_match))));
}

test "unified_grep: the fff prefilter drops only indexed text files with no hit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    const names = [_][]const u8{ "a.zig", "b.zig", "c.zig", "d.bin", "e.zig", "f.zig", "g.zig" };
    for (names) |name| try fixture.write(name, "fn plain() void {}\n");
    const mtime_s = (try fixture.tmp.dir.statFile(io, "b.zig", .{})).mtime.toSeconds();
    const size: u64 = "fn plain() void {}\n".len;
    const modified: u64 = @intCast(mtime_s);
    const settled = mtime_s + FFF_SETTLE_S;
    var candidates: [names.len]CandidateFile = undefined;
    for (names, &candidates) |name, *cand| cand.* = .{ .rel_path = name, .size = size };
    candidates[4].rel_path = "./e.zig";
    // `b.zig` alone is an indexed text file without a hit whose live file is fff's copy;
    // `c.zig` is not indexed yet, fff calls `d.bin` binary, fff spells `./e.zig` another way,
    // and fff's copies of `f.zig` (another size) and `g.zig` (another mtime) are older. A gated
    // `.env` or `secrets` hit is no candidate and must not come back.
    const indexed = [_]fff.FileHit{
        test_indexed_file("a.zig", size, modified, false),
        test_indexed_file("b.zig", size, modified, false),
        test_indexed_file("d.bin", size, modified, true),
        test_indexed_file("e.zig", size, modified, false),
        test_indexed_file("f.zig", size - 1, modified, false),
        test_indexed_file("g.zig", size, modified - 1, false),
        test_indexed_file(".env", size, modified, false),
        test_indexed_file("secrets/key.zig", size, modified, false),
    };
    const hits = [_]fff.Hit{
        .{ .path = "a.zig", .line = 1, .column = 0, .text = "needle" },
        .{ .path = ".env", .line = 1, .column = 0, .text = "needle" },
        .{ .path = "secrets/key.zig", .line = 1, .column = 0, .text = "needle" },
    };
    const root_dir = fixture.tmp.dir;
    const kept = try narrow_candidates(arena, io, root_dir, &candidates, &indexed, &hits, settled);
    try testing.expectEqual(@as(usize, 6), kept.len);
    try testing.expectEqualStrings("a.zig", kept[0].rel_path);
    try testing.expectEqualStrings("c.zig", kept[1].rel_path);
    try testing.expectEqualStrings("d.bin", kept[2].rel_path);
    try testing.expectEqualStrings("./e.zig", kept[3].rel_path);
    try testing.expectEqualStrings("f.zig", kept[4].rel_path);
    try testing.expectEqualStrings("g.zig", kept[5].rel_path);
    // A write in the settle window keeps the file even when the mtime second still matches.
    const fresh = try narrow_candidates(
        arena,
        io,
        root_dir,
        &candidates,
        &indexed,
        &hits,
        settled - 1,
    );
    try testing.expectEqual(candidates.len, fresh.len);

    const literal = (try prefilter_literals(arena, .{ .literal = "needle" }, false)).?;
    try testing.expectEqual(@as(usize, 1), literal.len);
    try testing.expectEqualStrings("needle", literal[0]);
    const alternatives = (try prefilter_literals(
        arena,
        try matcher_of(arena, "alpha|beta", true),
        false,
    )).?;
    try testing.expectEqual(@as(usize, 2), alternatives.len);
    const required = (try prefilter_literals(arena, try regex_matcher(arena, "ne+dle"), false)).?;
    try testing.expectEqualStrings("dle", required[0]);
    // No provable literal, ignored case, a line break or a one-byte literal: no prefilter.
    try testing.expect((try prefilter_literals(arena, try regex_matcher(arena, ".*"), false)) == null);
    try testing.expect((try prefilter_literals(arena, try regex_matcher(arena, "a|b+"), false)) == null);
    const folded = (try prefilter_literals(arena, .{ .literal = "NeEdle" }, true)).?;
    try testing.expectEqualStrings("needle", folded[0]);
    const accented: Matcher = .{ .literal = "n\xc3\xa9edle" };
    try testing.expect((try prefilter_literals(arena, accented, true)) == null);
    try testing.expect((try prefilter_literals(arena, try regex_matcher(arena, "ne+dle"), true)) == null);
    try testing.expect((try prefilter_literals(arena, .{ .literal = "a\nb" }, false)) == null);
    try testing.expect((try prefilter_literals(arena, .{ .literal = "a" }, false)) == null);
}

fn test_indexed_file(path: []const u8, size: u64, modified: u64, binary: bool) fff.FileHit {
    return .{
        .relative_path = path,
        .size = size,
        .modified = modified,
        .total_frecency = 0,
        .access_frecency = 0,
        .modification_frecency = 0,
        .git_status = "",
        .is_binary = binary,
    };
}

fn expect_same_grep(full: GrepResult, fast: GrepResult) !void {
    try testing.expectEqualStrings(full.text, fast.text);
    try testing.expectEqual(full.total, fast.total);
    try testing.expectEqual(full.truncated, fast.truncated);
    try testing.expectEqual(full.unique_paths.len, fast.unique_paths.len);
    for (full.unique_paths, fast.unique_paths) |want, got| {
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqual(full.rows.len(), fast.rows.len());
    switch (full.rows) {
        .content => |want_rows| for (want_rows, fast.rows.content) |want, got| {
            try testing.expectEqualStrings(want.path, got.path);
            try testing.expectEqual(want.line, got.line);
            try testing.expectEqual(want.col, got.col);
            try testing.expectEqualStrings(want.text, got.text);
        },
        .count => |want_rows| for (want_rows, fast.rows.count) |want, got| {
            try testing.expectEqualStrings(want.path, got.path);
            try testing.expectEqual(want.count, got.count);
        },
        .files => return error.TestUnexpectedResult,
    }
}

const PREFILTER_REQUESTS = [_][]const u8{
    "{\"pattern\":\"needle\",\"regex\":false}",
    "{\"pattern\":\"needle\",\"regex\":false,\"count\":true}",
    "{\"pattern\":\"needle\",\"context\":1}",
    "{\"patterns\":[\"alpha\",\"beta\"]}",
    "{\"patterns\":[\"alpha\",\"beta\"],\"count\":true}",
    "{\"pattern\":\"alpha|beta\"}",
    "{\"pattern\":\"ne+dle\"}",
    "{\"pattern\":\"\\\\bneedle\\\\b\"}",
    "{\"pattern\":\"NEEDLE\",\"case\":\"insensitive\"}",
    "{\"patterns\":[\"needle\",\"beta\"],\"regex\":false}",
    "{\"pattern\":\"Needle\",\"regex\":false}",
    "{\"pattern\":\"n.edle\"}",
};

/// 40 files under `src` (10 hold `needle`), and `needle` in a denied, a hidden and a `.env` file.
/// Each mtime is a minute old, past FFF_SETTLE_S, so fff's copies may narrow the scan.
fn write_prefilter_tree(fixture: *TestFixture, arena: Allocator) !void {
    const io = testing.io;
    const past: Io.Timestamp = .fromNanoseconds(
        Io.Timestamp.now(io, .real).toNanoseconds() - 60 * std.time.ns_per_s,
    );
    var names: std.ArrayList([]const u8) = .empty;
    for (0..40) |n| {
        const name = try std.fmt.allocPrint(arena, "src/f{d:0>2}.zig", .{n});
        const data: []const u8 = switch (n % 4) {
            0 => "const needle = 1;\nalpha();\n",
            1 => "// beta here\nconst x = 2;\n",
            2 => "fn plain() void {}\n",
            else => "const Needle = 3;\nneeeedle\n",
        };
        try fixture.write(name, data);
        try names.append(arena, name);
    }
    try fixture.write("secrets/key.zig", "const needle = 9;\nalpha beta\n");
    try fixture.write("private/note.zig", "const needle = 8;\nalpha beta\n");
    try fixture.write(".env", "needle=7\nalpha beta\n");
    try names.appendSlice(arena, &.{ "secrets/key.zig", "private/note.zig", ".env" });
    for (names.items) |name| {
        const file = try fixture.tmp.dir.openFile(io, name, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = past } });
    }
}

test "unified_grep: an absent fff index keeps every candidate and the full scan's answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    try write_prefilter_tree(&fixture, arena);
    const missing = try std.fs.path.join(arena, &.{ fixture.root_path, "missing-libfff" });
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.root_path);
    defer searcher.deinit();
    try searcher.configure(.{ .rg = "", .fff = .{ .override = missing } });

    const plain = fixture.ctx();
    var with_fff = fixture.ctx();
    with_fff.searcher = &searcher;
    for (PREFILTER_REQUESTS) |json| {
        const request = try parse_request_json(arena, json);
        const full = try execute(arena, &plain, request);
        try expect_same_grep(full, try execute(arena, &with_fff, request));
    }
    try testing.expect(!searcher.fff_ready());
    var root_dir = try Io.Dir.openDirAbsolute(testing.io, fixture.root_path, .{});
    defer root_dir.close(testing.io);
    const request = try parse_request_json(arena, PREFILTER_REQUESTS[0]);
    var unentered: Unentered = .{};
    const candidates = try collect_candidates_single(
        arena,
        &with_fff,
        root_dir,
        "",
        request,
        &unentered,
    );
    try testing.expect(candidates.len >= PARALLEL_FILES_MIN);
    const kept = try fff_prefilter(
        arena,
        &with_fff,
        root_dir,
        candidates,
        .{ .literal = "needle" },
        false,
    );
    try testing.expectEqual(candidates.ptr, kept.ptr);
    try testing.expectEqual(candidates.len, kept.len);
}

test "unified_grep: fff prefilter equals the full scan and keeps the read gate (YMIR_FFF_LIB)" {
    const capability = @import("capability.zig");
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    var fixture: TestFixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.deinit();
    try write_prefilter_tree(&fixture, arena);
    var searcher: Searcher = .init(testing.allocator, io, fixture.root_path);
    defer searcher.deinit();
    try searcher.configure(.{ .rg = "", .fff = .{ .override = library } });

    // The policy denies `secrets` (deny_dirs) and the sandbox hides `private`.
    const DenyDirs = struct {
        fn allows(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error!bool {
            return std.mem.find(u8, path, "/secrets/") == null;
        }
    };
    var deny_context: u8 = 0;
    const hide_tree = try std.fs.path.join(arena, &.{ fixture.root_path, "private" });
    const filter: capability.ReadFilter = try .init(arena, .{
        .cwd = fixture.root_path,
        .sandbox = .{ .hide = &.{.{ .path = hide_tree, .tree = true }} },
        .on = true,
    }, .{ .context = &deny_context, .allows_fn = DenyDirs.allows });
    const Gate = struct {
        fn allows(
            context: *const anyopaque,
            scratch: Allocator,
            path: []const u8,
        ) Allocator.Error!bool {
            const read_filter: *const capability.ReadFilter = @ptrCast(@alignCast(context));
            return read_filter.allows(scratch, path);
        }
    };
    var plain = fixture.ctx();
    plain.allows_read = .{ .context = &filter, .allows_fn = Gate.allows };
    var with_fff = plain;
    with_fff.searcher = &searcher;

    // The first search opens fff's index and waits for its scan.
    var warm_unentered: Unentered = .{};
    const warm_request = try parse_request_json(arena, PREFILTER_REQUESTS[0]);
    _ = try execute(arena, &with_fff, warm_request);
    try testing.expect(searcher.fff_ready());
    for (PREFILTER_REQUESTS) |json| {
        const request = try parse_request_json(arena, json);
        const full = try execute(arena, &plain, request);
        const fast = try execute(arena, &with_fff, request);
        try expect_same_grep(full, fast);
        for (fast.unique_paths) |path| {
            try testing.expect(std.mem.startsWith(u8, path, "src/"));
        }
    }

    // fff narrows the root's 40 candidates to the 10 files that hold the literal.
    var root_dir = try Io.Dir.openDirAbsolute(io, fixture.root_path, .{});
    defer root_dir.close(io);
    const candidates = try filter_readable(
        arena,
        &with_fff,
        try collect_candidates_single(
            arena,
            &with_fff,
            root_dir,
            "",
            warm_request,
            &warm_unentered,
        ),
    );
    try testing.expectEqual(@as(usize, 40), candidates.len);
    const kept = try fff_prefilter(
        arena,
        &with_fff,
        root_dir,
        candidates,
        .{ .literal = "needle" },
        false,
    );
    try testing.expectEqual(@as(usize, 10), kept.len);
    for (kept) |cand| try testing.expect(std.mem.startsWith(u8, cand.rel_path, "src/f"));
    // Under ignored case fff keeps the 10 files with `Needle` too.
    const folded = try fff_prefilter(
        arena,
        &with_fff,
        root_dir,
        candidates,
        .{ .literal = "NEEDLE" },
        true,
    );
    try testing.expectEqual(@as(usize, 20), folded.len);

    // A file written or changed after the scan (no tool reported it) stays a candidate: fff
    // either has not indexed it yet or its grep finds the literal in the live bytes.
    try fixture.write("src/new.zig", "const needle = 4;\n");
    try fixture.write("src/f02.zig", "fn plain() void {}\nconst needle = 5;\n");
    var later: std.ArrayList(CandidateFile) = .empty;
    try later.appendSlice(arena, candidates);
    try later.append(arena, .{ .rel_path = "src/new.zig", .size = 0 });
    const kept_later = try fff_prefilter(
        arena,
        &with_fff,
        root_dir,
        later.items,
        .{ .literal = "needle" },
        false,
    );
    var saw_new = false;
    var saw_changed = false;
    for (kept_later) |cand| {
        if (std.mem.eql(u8, cand.rel_path, "src/new.zig")) saw_new = true;
        if (std.mem.eql(u8, cand.rel_path, "src/f02.zig")) saw_changed = true;
    }
    try testing.expect(saw_new);
    try testing.expect(saw_changed);
}

test "unified_grep: context accepts up to CONTEXT_MAX and clamps larger values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const req15 = try parse_request_json(arena, "{\"pattern\":\"x\",\"context\":15}");
    try testing.expectEqual(@as(u32, 15), req15.context);
    const req99 = try parse_request_json(arena, "{\"pattern\":\"x\",\"context\":99}");
    try testing.expectEqual(CONTEXT_MAX, req99.context);
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"x\",\"context\":-1}"),
    );
}

test "unified_grep: literal hash in regex, mistake hints, and lines={first, last} filter" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "doc.md",
        .data =
        \\intro line
        \\## Heading Two
        \\- **WP1** item
        \\plain line
        \\#r match here
        \\## Heading Six
        \\
        ,
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root_abs };

    // Hash '#' is matched literally in regex (not stripped as a regex comment).
    const hash_req = try parse_request_json(
        arena,
        "{\"pattern\":\"^- \\\\*\\\\*WP|^## \",\"path\":\"doc.md\"}",
    );
    const hash_res = try execute(arena, &ctx, hash_req);
    try testing.expectEqual(@as(u32, 3), hash_res.total);

    const hash_only = try parse_request_json(
        arena,
        "{\"pattern\":\"#r[ .]\",\"path\":\"doc.md\",\"regex\":true}",
    );
    const hash_only_res = try execute(arena, &ctx, hash_only);
    try testing.expectEqual(@as(u32, 1), hash_only_res.total);
    try testing.expectEqual(@as(u32, 5), hash_only_res.rows.content[0].line);

    // lines={first, last} filters both content (literal & regex) and count modes inclusively.
    const range_lit = try parse_request_json(
        arena,
        "{\"pattern\":\"Heading\",\"path\":\"doc.md\",\"lines\":[2,4]}",
    );
    const range_lit_res = try execute(arena, &ctx, range_lit);
    try testing.expectEqual(@as(u32, 1), range_lit_res.total);
    try testing.expectEqual(@as(u32, 2), range_lit_res.rows.content[0].line);

    const range_re = try parse_request_json(
        arena,
        "{\"pattern\":\"^## \",\"path\":\"doc.md\",\"lines\":[3,6]}",
    );
    const range_re_res = try execute(arena, &ctx, range_re);
    try testing.expectEqual(@as(u32, 1), range_re_res.total);
    try testing.expectEqual(@as(u32, 6), range_re_res.rows.content[0].line);

    const range_cnt = try parse_request_json(
        arena,
        "{\"pattern\":\"Heading\",\"path\":\"doc.md\",\"count\":true,\"lines\":[1,3]}",
    );
    const range_cnt_res = try execute(arena, &ctx, range_cnt);
    try testing.expectEqual(@as(u32, 1), range_cnt_res.total);

    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"x\",\"lines\":[5,2]}"),
    );
    try testing.expectError(
        error.InvalidRequest,
        parse_request_json(arena, "{\"pattern\":\"x\",\"lines\":[0,3]}"),
    );

    // Implicit double-escaped bracket fallback emits an actionable hint when 0 matches occur.
    const dbl_req = try parse_request_json(
        arena,
        "{\"pattern\":\"\\\\\\\\[errors:\",\"path\":\"doc.md\"}",
    );
    const dbl_res = try execute(arena, &ctx, dbl_req);
    try testing.expectEqual(@as(u32, 0), dbl_res.total);
    try testing.expect(std.mem.startsWith(
        u8,
        dbl_res.text,
        "note: invalid regex, searched literally\nhint: ",
    ));

    // Explicit invalid regex includes concrete mistake diagnosis in format_error.
    const bad_braces = try parse_request_json(
        arena,
        "{\"pattern\":\":{d}:{d}\",\"path\":\"doc.md\",\"regex\":true}",
    );
    try testing.expectError(error.InvalidRegex, execute(arena, &ctx, bad_braces));
    const err_msg = try format_error(arena, error.InvalidRegex, "doc.md");
    try testing.expect(std.mem.find(u8, err_msg, "escape literal braces") != null);
}

test "unified_grep: match, captures, extract, multiline, kinds, and exclude" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{
        .sub_path = "a.zig",
        .data =
        \\pub fn load(
        \\    gpa: Allocator,
        \\) !void {
        \\    if (x) return error.Alpha; // return error.InComment
        \\    const s = "return error.InString";
        \\    return error.Beta;
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "a_test.zig",
        .data = "fn t() !void { return error.InTest; }\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "init.lua",
        .data = "vim.api.nvim_buf_set_lines(0); vim.fn.expand('%'); vim.api.nvim_buf_set_lines(1)\n",
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root };

    // 1. kinds={"code"} + exclude="*_test.zig" + named capture `(?<err>\w+)`.
    const r1 = try parse_request_json(
        arena,
        "{\"pattern\":\"return error\\\\.(?<err>\\\\w+)\",\"glob\":\"*.zig\"," ++
            "\"exclude\":\"*_test.zig\",\"kinds\":[\"code\"]}",
    );
    const res1 = try execute(arena, &ctx, r1);
    try testing.expectEqual(@as(u32, 2), res1.total);
    try testing.expect(res1.names[0].has_named);
    try testing.expectEqualStrings("err", res1.names[0].by_group[1].?);
    try testing.expectEqualStrings("Alpha", res1.rows.content[0].captures[0].?);
    try testing.expectEqualStrings("Beta", res1.rows.content[1].captures[0].?);

    // 2. extract=true emits all matches on a single line.
    const r2 = try parse_request_json(
        arena,
        "{\"pattern\":\"\\\\b(?<fn>vim\\\\.[a-zA-Z0-9_.]+)\\\\s*\\\\(\",\"glob\":\"*.lua\",\"extract\":true}",
    );
    const res2 = try execute(arena, &ctx, r2);
    try testing.expectEqual(@as(u32, 3), res2.total);
    try testing.expectEqualStrings("vim.api.nvim_buf_set_lines", res2.rows.content[0].captures[0].?);
    try testing.expectEqualStrings("vim.fn.expand", res2.rows.content[1].captures[0].?);
    try testing.expectEqualStrings("vim.api.nvim_buf_set_lines", res2.rows.content[2].captures[0].?);

    // 3. multiline=true with (?s) matches multi-line Zig signature and sets end_line.
    const r3 = try parse_request_json(
        arena,
        "{\"pattern\":\"(?s)pub fn (?<name>\\\\w+)\\\\([^{]*?Allocator[^{]*?\\\\)\\\\s*!\"," ++
            "\"glob\":\"*.zig,!*_test.zig\",\"multiline\":true}",
    );
    const res3 = try execute(arena, &ctx, r3);
    try testing.expectEqual(@as(u32, 1), res3.total);
    try testing.expectEqual(@as(u32, 1), res3.rows.content[0].line);
    try testing.expectEqual(@as(u32, 3), res3.rows.content[0].end_line);
    try testing.expectEqualStrings("load", res3.rows.content[0].captures[0].?);

    // 4. `^` is the start of a line, also when `\n` turns on the search over lines.
    const r4 = try parse_request_json(
        arena,
        "{\"pattern\":\"^    gpa.*\\\\n^\\\\) !void\",\"glob\":\"a.zig\"}",
    );
    const res4 = try execute(arena, &ctx, r4);
    try testing.expectEqual(1, res4.total);
    try testing.expectEqual(2, res4.rows.content[0].line);
}

test "unified_grep: match_line_rich resets match arena safely across lines" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build a file with long lines that force match_arena_state to allocate
    // overflow chunks and free them via reset(.retain_capacity) between lines.
    var buf: std.ArrayList(u8) = .empty;
    for (0..8) |i| {
        try buf.appendSlice(arena, "prefix_");
        for (0..600) |_| try buf.appendSlice(arena, "abcdef0123456789 ");
        try buf.appendSlice(arena, if (i % 2 == 0) "target(alpha)\n" else "target(beta)\n");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "big.zig", .data = buf.items });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ctx: GrepContext = .{ .io = io, .root_path = root };

    const req = try parse_request_json(
        arena,
        "{\"pattern\":\"target\\\\((?<arg>\\\\w+)\\\\)\",\"glob\":\"*.zig\",\"extract\":true}",
    );
    const res = try execute(arena, &ctx, req);
    try testing.expectEqual(@as(u32, 8), res.total);
    try testing.expectEqualStrings("alpha", res.rows.content[0].captures[0].?);
    try testing.expectEqualStrings("beta", res.rows.content[1].captures[0].?);
}

test "unified_grep: text_max_rows caps rendered text while scan_max keeps full Lua rows" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src: std.ArrayList(u8) = .empty;
    for (0..25) |i| {
        try src.print(arena, "const hit_{d} = {d};\n", .{ i, i });
    }
    try fx.write("hits.zig", src.items);

    const ctx = fx.ctx();
    const res = try execute(arena, &ctx, .{
        .pattern = "hit_\\d+",
        .scan_max = LUA_DEFAULT_ROWS,
        .text_max_rows = 5,
    });
    try testing.expectEqual(@as(u32, 25), res.total);
    try testing.expectEqual(@as(usize, 25), res.rows.content.len);
    try testing.expect(!res.rows_truncated);
    try testing.expect(res.truncated);
    try testing.expect(std.mem.find(u8, res.text, "shown: 5 of 25 matches") != null);
}
test "unified_grep: a tally counts the rows past the cap of a row scan" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var noise: std.ArrayList(u8) = .empty;
    var line: [100]u8 = @splat(' ');
    for (0..50) |i| line[2 * i] = 'a';
    line[99] = '\n';
    for (0..AGG_SCAN_CAP / 50) |_| try noise.appendSlice(arena, &line);
    try fx.write("a/noise.txt", noise.items);
    try fx.write("b/last.txt", "slugify a\nslugify b\n");
    const ctx = fx.ctx();

    const request: GrepRequest = .{ .pattern = "\\w+", .extract = true, .scan_max = AGG_SCAN_CAP };
    const cut = try execute(arena, &ctx, request);
    try testing.expect(cut.rows_truncated);
    for (cut.rows.content) |row| try testing.expect(!std.mem.eql(u8, row.match, "slugify"));

    var counted = request;
    counted.tally = .{ .group = &.{.match}, .distinct = &.{ .path, .dir } };
    const res = try execute(arena, &ctx, counted);
    try testing.expect(!res.rows_truncated);
    try testing.expectEqual(@as(usize, 0), res.rows.content.len);
    try testing.expectEqual(cut.total, res.total);
    try testing.expectEqual(AGG_SCAN_CAP + 4, res.total);
    try testing.expectEqual(@as(usize, 2), res.unique_paths.len);
    try testing.expectEqual(@as(usize, 3), res.tally.len);
    for (res.tally, [_]struct { []const u8, u64, u32 }{
        .{ "a", AGG_SCAN_CAP + 1, 2 },
        .{ "slugify", 2, 1 },
        .{ "b", 1, 1 },
    }) |group, want| {
        const match, const count, const files = want;
        try testing.expectEqualStrings(match, group.cells[0].?);
        try testing.expectEqual(count, group.count);
        for (group.distinct) |set| try testing.expectEqual(files, set.count());
    }

    // Two patterns share the groups; without a group column all rows are in one.
    const both = try execute(arena, &ctx, .{
        .patterns = &.{ "slugify", "last|slugify b" },
        .tally = .{},
    });
    try testing.expectEqual(@as(usize, 1), both.tally.len);
    try testing.expectEqual(@as(u64, both.total), both.tally[0].count);
    try testing.expectEqual(@as(u32, 3), both.total);
}

test "unified_grep: a tally at its limit of values says that it is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tally: Tally = .{
        .arena = arena_state.allocator(),
        .spec = .{ .group = &.{.symbol} },
        .values_max = 2,
    };
    var row: ContentRow = .{ .path = "a", .line = 1, .col = 1, .text = "", .role = .ref };
    // A null cell and an empty cell are two groups.
    for ([_]?[]const u8{ null, "", null, "" }) |symbol| {
        row.symbol = symbol;
        try tally.add(&row);
    }
    try testing.expectEqual(@as(usize, 2), tally.groups.count());
    try testing.expect(!tally.is_cut);
    row.symbol = "third";
    try tally.add(&row);
    try testing.expect(tally.is_cut);
    try testing.expectEqual(@as(usize, 2), tally.groups.count());
    for (tally.groups.values()) |group| try testing.expectEqual(@as(u64, 2), group.count);
}

test "unified_grep: icase=true parses insensitive mode and matches literal multi-pattern" {
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try fx.write("doc.txt", "Alpha line\nBETA line\nother\n");
    const parsed = try parse_request_json(
        arena,
        "{\"patterns\":[\"alpha\",\"beta\"],\"regex\":false,\"icase\":true,\"extract\":true}",
    );
    try testing.expectEqual(CaseMode.insensitive, parsed.case);
    try testing.expect(!parsed.regex);
    try testing.expect(parsed.extract);

    const ctx = fx.ctx();
    const res = try execute(arena, &ctx, parsed);
    try testing.expectEqual(@as(u32, 2), res.total);
    try testing.expectEqual(@as(usize, 2), res.rows.content.len);
}

test "unified_grep: a file that changes while the test_block worker reads it is not known" {
    const Changing = struct {
        var stats: u32 = 0;
        /// The read of the state that gives a later time; 0: none.
        var changed_at: u32 = 0;

        fn stat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            var st = try testing.io.vtable.fileStat(userdata, file);
            stats += 1;
            if (stats == changed_at) st.mtime.nanoseconds += 1;
            return st;
        }
    };
    var fx: TestFixture = undefined;
    try fx.init();
    defer fx.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.write("mark.zig", "test \"t\" {\n    _ = mark;\n}\n");

    var stamps: StampLog = .{ .gpa = testing.allocator };
    defer stamps.deinit();
    var ctx = fx.ctx();
    ctx.stamps = &stamps;
    _ = try execute(arena, &ctx, .{ .pattern = "mark", .path = "mark.zig" });
    var row_files: RowFiles = .empty;
    try row_files.put(arena, "mark.zig", .{ .rows = 1, .stamp = stamps.files.get("mark.zig") });
    var vtable = testing.io.vtable.*;
    vtable.fileStat = Changing.stat;
    ctx.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    Changing.stats = 0;
    Changing.changed_at = 0;
    const still = try test_blocks_of(arena, &ctx, &row_files);
    try testing.expect(still.contains("mark.zig"));

    // Only the last read, after the text, finds the change.
    Changing.changed_at = Changing.stats;
    Changing.stats = 0;
    const changed = try test_blocks_of(arena, &ctx, &row_files);
    try testing.expectEqual(Changing.changed_at, Changing.stats);
    try testing.expect(!changed.contains("mark.zig"));
}
