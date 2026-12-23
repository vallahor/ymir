//! The file tools: read, write, edit, grep, find and ls. Each runs on the caller's thread and
//! puts its texts in the call's arena. A relative path is under the working folder; the caller
//! checked the call against the policy before it came here.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const catalog = @import("catalog.zig");
const model_text = @import("model_text.zig");
const cap = @import("cap.zig");
const pike = @import("../regex/pike.zig");
const grep_syntax = @import("../regex/grep_syntax.zig");
const unicode_print = @import("../lua/support/unicode_print.zig");
const glob_util = @import("../platform/glob.zig");
const read_defs = @import("read_defs.zig");
const Finder = @import("../scout/finder.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const missing_path = @import("missing.zig");
const hit_role = @import("hit_role.zig");
const edit_match = @import("edit_match.zig");
const outcome_pieces = @import("outcome_pieces.zig");
const line_diff = @import("line_diff.zig");
const build_gate = @import("build_gate.zig");
const huge_edit = @import("../codemode/huge_edit.zig");
const huge_file = @import("../codemode/huge_file.zig");
const Searcher = @import("../search/backends.zig");
const Ignore = @import("../search/ignore.zig");
const fff = @import("../search/fff.zig");
const rank = @import("../search/rank.zig");
const confine = @import("../search/confine.zig");
const platform_paths = @import("../platform/paths.zig");
const write_target = @import("../platform/write_target.zig");
const WriteTarget = write_target.WriteTarget;
const LibraryRoots = @import("library_roots.zig");
const Spill = @import("spill.zig").Spill;
pub const Stop = @import("../search/stop.zig");

const Result = catalog.Result;

/// Lines one read shows by default and at most.
pub const READ_LINES_MAX: u32 = cap.OUT_LINES;
/// Bytes of line text one read shows; a longer range ends early with a `next:` line.
pub const READ_TEXT_MAX: usize = cap.READ_CAP;
/// A larger source file with definitions opens as its outline, unless a range or full is given.
const READ_OUTLINE_BYTES_MIN: usize = 32 << 10;
/// A longer line is cut in the text (the structured lines keep it whole).
pub const LINE_BYTES_MAX: usize = 2000;
/// The largest file read, edit and write load.
pub const FILE_BYTES_MAX: usize = 64 << 20;
/// The largest exact-bytes read (`raw=true`).
pub const RAW_BYTES_MAX: usize = 8 << 20;
/// The most lines and bytes of one raw page (`raw=true` with `offset`): a script's paged
/// line and jsonl reads take a file of any size page by page.
pub const RAW_PAGE_LINES_MAX: u32 = 1_000_000;
/// A page fits the 1 MiB of a script's whole read, with 64 bytes of room for its fields.
pub const RAW_PAGE_BYTES_MAX: usize = (1 << 20) - 64;
/// The write buffer of a huge file's edit, and the disk space that it leaves free.
const REWRITE_BUFFER_BYTES: usize = 256 << 10;
const REWRITE_DISK_RESERVE_BYTES: u64 = 64 << 20;
/// The read buffer of a raw page.
const RAW_PAGE_BUFFER_BYTES: usize = 64 << 10;
/// Bytes at the start of a file that decide whether it is binary.
pub const BINARY_PROBE: usize = 8192;
/// Bytes at the start of a file that decide whether the read tool takes it as binary.
pub const READ_BINARY_PROBE: usize = 8000;
/// The most files one grep or find walks.
pub const WALK_FILES_MAX: u32 = 50_000;
const LIBRARY_LS_ENTRIES_MAX: u32 = 4000;
/// The longest one grep or find runs; at the limit it fails and says so.
pub const SEARCH_MS_MAX: u64 = 120_000;
/// The most folders one walk opens.
const WALK_FOLDERS_MAX: u32 = 20_000;
/// The largest file grep searches; a larger one is skipped.
pub const GREP_FILE_BYTES_MAX: usize = huge_file.NORMAL_BYTES_MAX;
/// The hits, paths and entries shown by default and at most.
pub const GREP_SHOWN_DEFAULT: u32 = 100;
/// expand: match lines outside every definition listed after the rows at most.
const GREP_OUTSIDE_MAX: u32 = 20;
/// find's paths shown when the call gives no limit.
pub const FIND_SHOWN_DEFAULT: u32 = 1000;
pub const LS_SHOWN_DEFAULT: u32 = 500;
pub const SHOWN_MAX: u32 = 5000;
/// Bytes of a hit line in the text; a longer line is cut and ends with "…".
const HIT_BYTES_MAX: usize = 500;
/// The memory one regex run may take.
const REGEX_BYTES_MAX: usize = 16 << 20;
/// The most replacements of one edit call.
pub const EDITS_MAX: u32 = 64;
/// The most lines one file may have for read.
const LINES_MAX: u32 = 1 << 24;

/// Folders a walk never enters: build output and dependency stores. Hidden folders are
/// skipped too.
const SKIPPED_FOLDERS = [_][]const u8{ "node_modules", "zig-out", "target", "__pycache__" };

/// How grep and find pick their files, for one call.
pub const Search = struct {
    /// The backends before the walk; null: the walk alone.
    searcher: ?*Searcher = null,
    stop: Stop,
    /// A folded hint starts with the backend that answered, without another miss hint.
    hint_from: ?Searcher.Backend = null,
    refs_scan: bool = false,
    script: bool = false,
    /// User home folder for `@~/` path queries; empty disables `~` expansion.
    home: []const u8 = "",
    /// Pre-resolved path query from the caller; avoids a second parse.
    path_query: ?PathQuery = null,
};

/// Notified after `write` or `edit` commits new bytes to disk.
pub const WriteObserver = struct {
    context: *anyopaque,
    record_fn: *const fn (context: *anyopaque, full_path: []const u8, content: []const u8) void,
    /// The write of a huge file, whose content is only on the disk; null: unobserved.
    record_file_fn: ?*const fn (context: *anyopaque, full_path: []const u8) void = null,

    pub fn record(observer: WriteObserver, full_path: []const u8, content: []const u8) void {
        observer.record_fn(observer.context, full_path, content);
    }
};

pub const Context = struct {
    file_lease: @import("file_cache.zig").Lease = .none,
    io: Io,
    /// The working folder: an absolute path without a trailing separator.
    root: []const u8,
    /// The user's home, for a path that starts with `~`; "": `~` is a folder name.
    home: []const u8 = "",
    /// The definitions and references of read's and grep's definition forms; null: the line
    /// finder's guesses. It must be safe to call from several threads.
    finder: ?Finder = null,
    library_root: ?[]const u8 = null,
    library_handle: ?Io.Dir = null,
    library_name: []const u8 = "",
    library_scope: ?LibraryRoots.ReadScope = null,
    /// The tool that reads under the root: a grant card names it.
    library_reader: LibraryRoots.ReadScope.Reader = .read,
    /// The hard read lock for a missing file's recovery search; null: no lock. An empty reason
    /// admits the folder.
    read_scope: ?LibraryRoots.ReadScope = null,
    // Optional read scope callback.
    search_scope: ?LibraryRoots.ReadScope = null,
    guess_kind: catalog.Kind = .read,
    /// Set by another thread to cancel the call; null: no cancel.
    stop: ?*const std.atomic.Value(bool) = null,
    /// grep's model rows show the match column (`YMIR_GREP_COL=1`, a bench control arm).
    grep_column: bool = false,
    searcher: ?*Searcher = null,
    /// The outcome pieces on (`YMIR_OUTCOME`): edit takes near=LINE with `near` and applies an
    /// item written against the original file with `staged`.
    outcome: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
    /// The call's spill files, for one call: a wide grep's hit map writes the whole list there;
    /// null: grep keeps its list.
    spill: ?*Spill = null,
    /// The call's spill file (`Spill.path`); the hit list goes next to it
    /// (`<spill without .txt>-hits.txt`). "": none, grep keeps its list.
    spill_file: []const u8 = "",
    /// Optional write target borrowed for the call; null opens directly from the path.
    write_target: ?WriteTarget = null,
    /// `.required`: the policy is on and a write without `write_target` is refused.
    bound_mode: write_target.BoundMode = .optional,
    /// Optional worktree-lane guard: non-null only in isolated worktree subagent lanes.
    worktree_guard: ?WorktreeGuard = null,
    /// Notified after `write` or `edit` commits new bytes to disk; null: unobserved.
    write_observer: ?WriteObserver = null,
};

/// Worktree-isolation bounds for native `write` and `edit` in a worktree subagent lane.
pub const WorktreeGuard = struct {
    root: []const u8,
    scratch: []const u8 = "",
    run_out: []const u8 = "",
};

/// The arguments of one call: a JSON object.
pub const Args = struct {
    object: ?std.json.ObjectMap,

    pub fn parse(arena: std.mem.Allocator, args_json: []const u8) Args {
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            args_json,
            .{},
        ) catch return .{ .object = null };
        return switch (value) {
            .object => |object| .{ .object = object },
            else => .{ .object = null },
        };
    }

    pub fn get(args: Args, name: []const u8) ?std.json.Value {
        const object = args.object orelse return null;
        return object.get(name);
    }

    pub fn string(args: Args, name: []const u8) ?[]const u8 {
        const value = args.get(name) orelse return null;
        return switch (value) {
            .string => |text| text,
            else => null,
        };
    }

    pub fn int(args: Args, name: []const u8) ?i64 {
        const value = args.get(name) orelse return null;
        return switch (value) {
            .integer => |n| n,
            .float => |f| if (f >= -9e15 and f <= 9e15) @intFromFloat(f) else null,
            else => null,
        };
    }

    pub fn number(args: Args, name: []const u8) ?f64 {
        const value = args.get(name) orelse return null;
        return switch (value) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => null,
        };
    }

    pub fn boolean(args: Args, name: []const u8) bool {
        const value = args.get(name) orelse return false;
        return switch (value) {
            .bool => |b| b,
            else => false,
        };
    }
};

pub fn fail(
    arena: std.mem.Allocator,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!Result {
    return .{ .text = try arena.print(format, args), .failed = true };
}

/// The failure of a search whose `fields` hold a NUL byte: C strings and process arguments
/// cannot keep one, so the search stops before any path, file or backend is used.
fn nul_failure(
    arena: std.mem.Allocator,
    args: Args,
    fields: []const []const u8,
) error{OutOfMemory}!?Result {
    for (fields) |field| {
        const text = args.string(field) orelse continue;
        if (std.mem.findScalar(u8, text, 0) != null)
            return try fail(arena, "{s} must not contain NUL bytes", .{field});
    }
    return null;
}

/// A search's limit: `fallback` when missing, else an integer in 1..2^32-1 cut to `max`; null
/// when it is not such an integer.
fn search_limit(args: Args, fallback: u32, max: u32) ?u32 {
    const value = args.get("limit") orelse return fallback;
    const n = switch (value) {
        .integer => |n| n,
        else => return null,
    };
    if (n < 1 or n > std.math.maxInt(u32)) return null;
    return @intCast(@min(n, max));
}

const LIMIT_INVALID = "limit must be an integer from 1 to 4294967295";

/// A count argument: `fallback` when missing, else clamped into 1..`max`.
fn count_arg(args: Args, name: []const u8, fallback: u32, max: u32) u32 {
    const n = args.int(name) orelse return fallback;
    if (n < 1) return 1;
    if (n > max) return max;
    return @intCast(n);
}

/// The absolute path of a tool path: the spaces around it trimmed, `~` the home, under the
/// root when relative. The policy check takes the same path.
pub fn resolve(
    arena: std.mem.Allocator,
    context: *const Context,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    return @import("../platform/paths.zig").tool_path(arena, context.root, context.home, path);
}

/// The path the model reads: relative to the root when inside it.
pub fn display(context: *const Context, full: []const u8) []const u8 {
    const root = context.root;
    if (std.mem.eql(u8, full, root)) return ".";
    if (full.len > root.len and std.mem.startsWith(u8, full, root) and
        std.fs.path.isSep(full[root.len]))
    {
        return full[root.len + 1 ..];
    }
    return full;
}

/// The refusal of a raw read over RAW_BYTES_MAX (read_all's limit): the size and the ways to
/// read the file in parts.
fn raw_too_big(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    shown_path: []const u8,
) error{OutOfMemory}!Result {
    const size = if (Io.Dir.cwd().statFile(context.io, full, .{})) |stat|
        stat.size
    else |_|
        RAW_BYTES_MAX + 1;
    return oversized_read(arena, shown_path, size);
}

fn oversized_read(
    arena: std.mem.Allocator,
    shown_path: []const u8,
    size: u64,
) error{OutOfMemory}!Result {
    return .{
        .text = try arena.print(
            "{s} is {d} bytes, over the {d} of read{{whole=true}}, nothing read: " ++
                "read a part of it with read{{path=..., lines={{a, b}}}}",
            .{ shown_path, size, RAW_BYTES_MAX },
        ),
        .details_json = try std.json.Stringify.valueAlloc(arena, .{ .oversized = size }, .{}),
        .failed = true,
    };
}

/// A page starts at a line, or at the byte given by the page before it.
const PageStart = struct { first: u64, byte: ?u64 = null };

/// Show a path without changing the bytes read from it.
pub fn display_read(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (context.library_root) |root| {
        if (LibraryRoots.relative(root, full)) |part|
            return arena.print("{s}:{s}", .{ context.library_name, part });
    }
    return display(context, full);
}

const RawPage = struct {
    last: u64,
    total: ?u64,
    byte_after: u64,
    content: []const u8,
    at_end: bool,
    added_line_end: bool,

    fn text(page: RawPage, arena: std.mem.Allocator, first: u64) error{OutOfMemory}![]const u8 {
        if (page.total) |total| return arena.print("{d} {d} {d} {d}\n{s}", .{
            first, page.last, total, page.byte_after, page.content,
        });
        return arena.print("{d} {d} -1 {d}\n{s}", .{
            first, page.last, page.byte_after, page.content,
        });
    }
};

const RawPageError = error{ OutOfMemory, ReadFailed, LineTooLong, BinaryFile };
const RAW_SCAN_BYTES_MAX = std.math.maxInt(i64);

// reference: src/harness/read.odin:18
// A read without a starting byte counts to EOF; a byte continuation stops at the page end.
fn scan_raw_page(
    arena: std.mem.Allocator,
    reader: *Io.Reader,
    chunk: []u8,
    start: PageStart,
    limit: u32,
) RawPageError!RawPage {
    assert(start.first >= 1);
    assert(limit >= 1);
    assert(chunk.len > 0);
    var content: std.ArrayList(u8) = .empty;
    var base: u64 = start.byte orelse 0;
    var line_count = if (start.byte != null) start.first - 1 else 0;
    var last = start.first - 1;
    var byte_after = base;
    var kept_start: usize = 0;
    var scan_left: u64 = RAW_SCAN_BYTES_MAX;
    var seen_line_bytes = false;
    var full = false;
    var at_end = false;
    var total: ?u64 = null;
    var added_line_end = false;
    scan: while (scan_left > 0) {
        const want: usize = @intCast(@min(scan_left, chunk.len));
        const count = try reader.readSliceShort(chunk[0..want]);
        const bytes = chunk[0..count];
        const seen = base - (start.byte orelse 0);
        const prefix = bytes[0..@min(bytes.len, READ_BINARY_PROBE -| seen)];
        if (std.mem.findScalar(u8, prefix, 0) != null) return error.BinaryFile;
        const eof = count < want;
        var pos: usize = 0;
        while (pos < count or (eof and seen_line_bytes)) {
            const end = pos + (std.mem.findScalar(u8, bytes[pos..], '\n') orelse (count - pos));
            const part = bytes[pos..end];
            const line = line_count + 1;
            var keep = !full and line >= start.first and line - start.first < limit;
            if (keep and part.len + 1 > RAW_PAGE_BYTES_MAX - content.items.len) {
                if (line == start.first) return error.LineTooLong;
                content.shrinkRetainingCapacity(kept_start);
                full = true;
                keep = false;
                if (start.byte != null) break :scan;
            }
            if (keep) try content.appendSlice(arena, part);
            seen_line_bytes = seen_line_bytes or part.len > 0;
            if (end == count and (!eof or !seen_line_bytes)) break;
            line_count = line;
            if (keep) {
                try content.append(arena, '\n');
                last = line;
                byte_after = base + @min(end + 1, count);
                added_line_end = end == count;
            }
            kept_start = content.items.len;
            seen_line_bytes = false;
            pos = end + 1;
            if (start.byte != null and line >= start.first and line - start.first + 1 >= limit) {
                at_end = eof and pos >= count;
                break :scan;
            }
        }
        if (eof) {
            at_end = last == line_count or line_count < start.first;
            total = line_count;
            break;
        }
        scan_left -= count;
        base += count;
    } else return error.ReadFailed;
    return .{
        .last = last,
        .total = total,
        .byte_after = byte_after,
        .content = content.items,
        .at_end = at_end,
        .added_line_end = added_line_end,
    };
}

fn read_raw_page(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    file: Io.File,
    start: PageStart,
    limit: u32,
    structured: bool,
) error{OutOfMemory}!Result {
    const shown_path = try display_read(arena, context, full);
    var chunk: [RAW_PAGE_BUFFER_BYTES]u8 = undefined;
    var file_reader = file.reader(context.io, &.{});
    if (start.byte) |byte| {
        if (byte > 0) file_reader.seekTo(byte) catch return page_failed(arena, shown_path, null);
    }
    const page = scan_raw_page(arena, &file_reader.interface, &chunk, start, limit) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return page_failed(arena, shown_path, file_reader.err),
            error.BinaryFile => return fail(arena, "{s} is a binary file", .{shown_path}),
            error.LineTooLong => return fail(
                arena,
                "{s}: line {d} is over the {d} bytes of a page",
                .{ shown_path, start.first, RAW_PAGE_BYTES_MAX },
            ),
        };
    const exact = page.content[0 .. page.content.len - @intFromBool(page.added_line_end)];
    if (start.first == 1 and try is_binary(arena, exact))
        return fail(arena, "{s} is a binary file", .{shown_path});
    const Details = struct {
        path: []const u8,
        content: []const u8,
        first: u64,
        last: u64,
        next: ?u64,
        next_byte: ?u64,
    };
    const details = if (!structured) "" else std.json.Stringify.valueAlloc(arena, Details{
        .path = shown_path,
        .content = exact,
        .first = start.first,
        .last = page.last,
        .next = if (page.at_end) null else page.last + 1,
        .next_byte = if (page.at_end) null else page.byte_after,
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    return .{ .text = try page.text(arena, start.first), .details_json = details };
}

/// The failure of a raw page whose read failed.
fn page_failed(
    arena: std.mem.Allocator,
    shown_path: []const u8,
    err: ?Io.File.Reader.Error,
) error{OutOfMemory}!Result {
    if (err) |e| return fail(arena, "{s}: read failed ({t})", .{ shown_path, e });
    return fail(arena, "{s}: read failed", .{shown_path});
}

pub const LoadError = Io.Dir.ReadFileAllocError || error{NotRegularFile};
const StoreError = write_target.WriteError || write_target.UnboundError ||
    write_target.OpenReadError;
/// The failures of a file tool that the model reads as one line.
pub const FileError = LoadError || StoreError || Io.Dir.OpenError || Io.Dir.StatFileError;

pub fn file_error(
    arena: std.mem.Allocator,
    path: []const u8,
    err: FileError,
) error{OutOfMemory}!Result {
    return switch (err) {
        error.FileNotFound => fail(arena, "{s}: no such file", .{path}),
        error.IsDir => fail(arena, "{s} is a folder: use ls", .{path}),
        error.NotDir => fail(arena, "{s}: a part of the path is not a folder", .{path}),
        error.SymLinkParent => fail(arena, "{s}: a parent folder is a symbolic link", .{path}),
        error.NotRegularFile => fail(arena, "{s} is not a regular file", .{path}),
        error.UnresolvedLink => fail(
            arena,
            "{s}: cannot resolve link target (link loop or too many links)",
            .{path},
        ),
        error.CannotBind => fail(
            arena,
            "{s}: cannot bind write target to its parent folder",
            .{path},
        ),
        error.BadPathName => fail(arena, "{s}: invalid file path", .{path}),
        error.NameTooLong => fail(arena, "{s}: path is too long or too deep", .{path}),
        error.AccessDenied, error.PermissionDenied => fail(
            arena,
            "{s}: permission denied",
            .{path},
        ),
        error.StreamTooLong, error.FileTooBig => fail(
            arena,
            "{s} is larger than {d} MiB",
            .{ path, FILE_BYTES_MAX >> 20 },
        ),
        error.NoSpaceLeft => fail(arena, "{s}: the disk is full", .{path}),
        error.OutOfMemory => error.OutOfMemory,
        else => fail(arena, "{s}: {t}", .{ path, err }),
    };
}

/// The failure of a file tool that opens `full`: "cannot VERB PATH: WORD", with the nearest
/// folder that exists when the path does not.
pub fn open_error(
    arena: std.mem.Allocator,
    context: *const Context,
    comptime verb: []const u8,
    full: []const u8,
    err: FileError,
) error{OutOfMemory}!Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const shown_path = try display_read(arena, context, full);
    const near = if (err == error.FileNotFound and context.library_root == null)
        try missing_path.hint(arena, context, full)
    else
        "";
    return fail(
        arena,
        "cannot " ++ verb ++ " {s}: {s}{s}",
        .{ shown_path, missing_path.word(err), near },
    );
}

const ImageType = enum {
    png,
    jpeg,
    gif,
    webp,

    /// The type of the file that starts with `head`; null: no image.
    fn of(head: []const u8) ?ImageType {
        if (std.mem.startsWith(u8, head, "\x89PNG\r\n\x1a\n")) return .png;
        if (std.mem.startsWith(u8, head, "\xff\xd8\xff")) return .jpeg;
        if (std.mem.startsWith(u8, head, "GIF87a") or std.mem.startsWith(u8, head, "GIF89a"))
            return .gif;
        if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and
            std.mem.eql(u8, head[8..12], "WEBP")) return .webp;
        return null;
    }

    fn mime(image: ImageType) []const u8 {
        return switch (image) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

/// A read of an image fails with its type and size and names the text ways to look at it. The
/// details name the file, so the agent can give the image to a model that takes one. Null: no
/// image, or a file that does not open (the read names that failure).
fn image_refusal(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    shown_path: []const u8,
    file: Io.File,
    hit: ?[]u8,
) error{OutOfMemory}!?Result {
    var head: [16]u8 = undefined;
    const prefix = if (hit) |data| data[0..@min(data.len, head.len)] else blk: {
        const count = file.readPositionalAll(context.io, &head, 0) catch return null;
        break :blk head[0..count];
    };
    const image = ImageType.of(prefix) orelse return null;
    const size: u64 = if (file.stat(context.io)) |stat| stat.size else |_| 0;
    return .{
        .text = try arena.print("{s} is an image ({s}, {d} bytes), not text. Look at a headless " ++
            "frame as text with dump and expect; crop a shot with shot F x y w h (scale <= 1) " ++
            "and compare files with cmp; or ask the user to look.", .{
            shown_path,
            image.mime(),
            size,
        }),
        .failed = true,
        .image = true,
        .details_json = try arena.print("{{\"image\":{f},\"mime\":\"{s}\",\"bytes\":{d}}}", .{
            std.json.fmt(full, .{}),
            image.mime(),
            size,
        }),
    };
}

pub fn load(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    max: usize,
) LoadError![]u8 {
    // The shared reader allows `max + 1` bytes so that callers can see an oversized file;
    // this entry gives `error.StreamTooLong` for any read past `max`.
    const data = load_stamped(arena, context, full, max, null) catch |err| switch (err) {
        error.FileTooBig => return error.StreamTooLong,
        else => |rest| return rest,
    };
    if (data.len > max) return error.StreamTooLong;
    return data;
}

const Stamp = @import("defs_cache.zig").Stamp;

fn load_stamped(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    max: usize,
    stamp: ?*?Stamp,
) LoadError![]u8 {
    const file = try open_read(arena, context, full);
    defer file.close(context.io);
    return load_opened(arena, context, full, file, max, stamp, null);
}

fn load_opened(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    file: Io.File,
    max: usize,
    stamp: ?*?Stamp,
    probe_stat: ?Io.File.Stat,
) LoadError![]u8 {
    return load_opened_with_size(arena, context, full, file, max, stamp, probe_stat, .known);
}

const ReadSize = enum { known, zero_is_unknown };

fn load_opened_with_size(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    file: Io.File,
    max: usize,
    stamp: ?*?Stamp,
    probe_stat: ?Io.File.Stat,
    size_mode: ReadSize,
) LoadError![]u8 {
    const before = probe_stat orelse if (stamp != null or context.file_lease != .none)
        file.stat(context.io) catch null
    else
        null;
    if (probe_stat == null) if (before) |stat| {
        if (try context.file_lease.bytes(context.io, arena, full, stat, max)) |data| {
            if (stamp) |out| out.* = Stamp.from_stat(stat);
            return data;
        }
    };
    const size = if (before) |stat| (if (stat.kind == .file) stat.size else null) else null;
    if (size) |known| if (size_mode == .known and known > max) return error.FileTooBig;
    var reader: Io.File.Reader = .initSize(file, context.io, &.{}, size);
    // For a text page, a zero size does not establish EOF. Read the stream to find it.
    if (size == null or (size_mode == .zero_is_unknown and size == 0))
        reader.mode = .positional_simple;
    const bytes = reader.interface.allocRemaining(arena, .limited(max + 1)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |other| return other,
    };
    if (before) |first| {
        const after = file.stat(context.io) catch return bytes;
        if (first.kind == .file and first.size == bytes.len and first.inode == after.inode and
            first.size == after.size and first.mtime.nanoseconds == after.mtime.nanoseconds and
            first.ctime.nanoseconds == after.ctime.nanoseconds)
        {
            if (stamp) |out| out.* = Stamp.from_stat(first);
            context.file_lease.remember(context.io, full, first, after, bytes);
        }
    }
    return bytes;
}

const SearchOpenError = LoadError || error{WrongObject};

fn open_search(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) SearchOpenError!Io.File {
    const real = try search_path(arena, context, full) orelse return error.WrongObject;
    return confine.open_regular_path(context.io, Io.Dir.cwd(), real) catch |err| switch (err) {
        error.Skipped => return error.WrongObject,
        else => return confine_error(err),
    };
}

pub const OutlineFile = struct { path: []const u8, data: []const u8 };

/// Opens `path` as a regular file and returns its bytes up to `bytes_max` for outline reads.
pub fn outline_file(
    arena: std.mem.Allocator,
    context: *const Context,
    path: []const u8,
    bytes_max: u32,
) error{OutOfMemory}!?OutlineFile {
    if (context.stop) |stop| if (stop.load(.acquire)) return null;
    if (std.mem.findScalar(u8, path, 0) != null) return null;
    const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ context.root, path });
    const file = open_search(arena, context, full) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer file.close(context.io);
    const bytes = load_opened(arena, context, full, file, bytes_max, null, null) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    if (bytes.len > bytes_max) return null;
    return .{ .path = full, .data = bytes };
}

fn admitted(arena: std.mem.Allocator, context: *const Context, path: []const u8) LoadError!void {
    const scope = context.library_scope orelse return;
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const reader = context.library_reader;
    if ((try scope.tool_refusal(scratch.allocator(), reader, path)).len > 0)
        return error.AccessDenied;
}

fn confine_error(err: confine.OpenError) LoadError {
    return switch (err) {
        error.Missing => error.FileNotFound,
        error.Canceled => error.Canceled,
        else => error.AccessDenied,
    };
}

/// Opens `full` and rejects folders, FIFOs, sockets and special devices without opening special
/// files seen at stat time. Every open goes through `io` so its admission applies. When the
/// pre-open stat sees a non-regular path, `Io.Dir.access` asks `io` before returning
/// `error.NotRegularFile`, so an `io`-denied special file gets the `io` refusal and is never
/// opened. A path swapped from a regular file to a FIFO between the pre-open stat and the open
/// is a known, data-safe window: Zig 0.17.1 `Io.Dir.OpenFileOptions` has no lock-free
/// non-blocking open flag, and `fstat` on the opened handle still rejects non-regular kinds.
/// Native `fstat` keeps the file cost of a plain read at one `io` open.
fn open_regular_file(io: Io, full: []const u8) LoadError!Io.File {
    assert(full.len > 0);
    if (builtin.os.tag == .windows) {
        const file = try Io.Dir.cwd().openFile(io, full, .{});
        errdefer file.close(io);
        const stat = file.stat(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Unexpected,
        };
        if (stat.kind == .directory) return error.IsDir;
        if (stat.kind != .file) return error.NotRegularFile;
        return file;
    }
    const c = std.c;
    const path_z = std.posix.toPosixPath(full) catch return error.NameTooLong;
    // A failed probe falls through: the open reports the error after its admission.
    if (posix_path_mode(&path_z)) |mode| switch (mode & c.S.IFMT) {
        c.S.IFREG, c.S.IFDIR => {},
        else => {
            try Io.Dir.cwd().access(io, full, .{ .read = true });
            return error.NotRegularFile;
        },
    };
    const file = try Io.Dir.cwd().openFile(io, full, .{});
    errdefer file.close(io);
    const mode = posix_fd_mode(file.handle) orelse return error.Unexpected;
    switch (mode & c.S.IFMT) {
        c.S.IFREG => return file,
        c.S.IFDIR => return error.IsDir,
        else => return error.NotRegularFile,
    }
}

fn posix_path_mode(path: [*:0]const u8) ?u32 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true };
        if (std.c.statx(linux.AT.FDCWD, path, 0, mask, &status) != 0) return null;
        return status.mode;
    }
    var status: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path, &status, 0) != 0) return null;
    return @intCast(status.mode);
}

fn posix_fd_mode(fd: std.c.fd_t) ?u32 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true };
        if (std.c.statx(fd, "", linux.AT.EMPTY_PATH, mask, &status) != 0) return null;
        return status.mode;
    }
    var status: std.c.Stat = undefined;
    if (std.c.fstat(fd, &status) != 0) return null;
    return @intCast(status.mode);
}

fn open_read(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) LoadError!Io.File {
    if (context.library_root != null) try admitted(arena, context, full);
    return open_regular_file(context.io, full);
}

pub fn open_folder(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) LoadError!Io.Dir {
    if (context.library_root != null) try admitted(arena, context, full);
    return Io.Dir.cwd().openDir(context.io, full, .{ .iterate = true });
}

/// A NUL in the first bytes.
pub fn has_nul(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes[0..@min(bytes.len, BINARY_PROBE)], 0) != null;
}

/// A NUL in the first bytes, or mostly invalid text.
pub fn is_binary(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    return binary_prefix(arena, bytes, READ_BINARY_PROBE);
}

/// A NUL in the first `probe_bytes`, or mostly invalid text there.
fn binary_prefix(
    arena: std.mem.Allocator,
    bytes: []const u8,
    probe_bytes: usize,
) error{OutOfMemory}!bool {
    const probe = bytes[0..@min(bytes.len, probe_bytes)];
    if (std.mem.findScalar(u8, probe, 0) != null) return true;
    return (try model_text.clean(arena, probe)).binary;
}

fn json(
    arena: std.mem.Allocator,
    // TODO: Read, grep, find and ls have different detail shapes. Give each a named wire type.
    value: anytype,
) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The details of a write or an edit: `patch` is the unified line diff from the old text to
/// the new one, left out when a side is binary or too long to diff; `patch_coarse` is true
/// (else left out) when the diff search stopped at its budget and the patch removes and adds
/// the changed middle whole.
fn change_details(
    arena: std.mem.Allocator,
    comptime Details: type,
    value: Details,
) error{OutOfMemory}![]const u8 {
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    return std.json.Stringify.valueAlloc(arena, value, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The patch fields of a change's details; null fields are left out.
const ChangePatch = struct { patch: ?[]const u8 = null, patch_coarse: ?bool = null };

const WriteDetails = struct {
    path: []const u8,
    bytes: usize,
    created: bool,
    patch: ?[]const u8,
    patch_coarse: ?bool,
};

const EditDetails = struct {
    path: []const u8,
    edits: usize,
    line: u32,
    patch: ?[]const u8,
    patch_coarse: ?bool,
};

/// The patch from `old` to `new`; no patch when a side is binary or has too many lines.
fn change_patch(
    arena: std.mem.Allocator,
    old: []const u8,
    new: []const u8,
) error{OutOfMemory}!ChangePatch {
    if (try binary_prefix(arena, old, BINARY_PROBE)) return .{};
    if (try binary_prefix(arena, new, BINARY_PROBE)) return .{};
    const made = (try line_diff.patch(arena, old, new)) orelse return .{};
    return .{ .patch = made.text, .patch_coarse = if (made.coarse) true else null };
}

// read ---------------------------------------------------------------------------------------

fn folder_read(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!Result {
    return fail(arena, "{s} is a folder, not a file: list it with grep{{path=...}} or " ++
        "grep{{glob=\"dir/**/*.ext\"}}", .{path});
}

// A byte piece reports the size from the same file that supplies the bytes.
fn read_piece(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    shown: []const u8,
    at: u64,
    binary: bool,
) error{OutOfMemory}!Result {
    const file = open_read(arena, context, full) catch |err| switch (err) {
        error.IsDir => return folder_read(arena, shown),
        else => return open_error(arena, context, "read", full, err),
    };
    defer file.close(context.io);
    const stat = file.stat(context.io) catch |err| return file_error(arena, shown, err);
    if (stat.kind == .directory) return folder_read(arena, shown);
    if (stat.kind != .file) return file_error(arena, shown, error.NotRegularFile);
    if (stat.size > RAW_BYTES_MAX) return oversized_read(arena, shown, stat.size);
    const count: usize = @intCast(@min(stat.size -| at, RAW_PAGE_BYTES_MAX));
    const header = try arena.print("{d}\n", .{stat.size});
    const page = try arena.alloc(u8, header.len + count);
    @memcpy(page[0..header.len], header);
    const n = if (count == 0) 0 else file.readPositionalAll(
        context.io,
        page[header.len..],
        at,
    ) catch |err|
        switch (err) {
            error.Unseekable => return file_error(arena, shown, error.InputOutput),
            else => |rest| return file_error(arena, shown, rest),
        };
    const piece_probe_bytes = 8000;
    if (!binary and at == 0 and has_nul(page[header.len..][0..@min(n, piece_probe_bytes)]))
        return fail(arena, "{s} is a binary file ({d} bytes)", .{ shown, stat.size });
    return .{ .text = page[0 .. header.len + n] };
}

pub fn read(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
) error{OutOfMemory}!Result {
    // No path is the root, as an empty path is.
    const path = args.string("path") orelse "";
    if (read_defs.wanted(args)) return read_defs.read(arena, context, args, structured);
    const full = try resolve(arena, context, path);
    const shown_path = try display_read(arena, context, full);
    const raw = args.boolean("raw");
    const max = if (raw) RAW_BYTES_MAX else FILE_BYTES_MAX;
    if (!raw and args.boolean("whole") and args.get("byte") != null) {
        const at: u64 = @intCast(@max(0, args.int("byte") orelse 0));
        return read_piece(arena, context, full, shown_path, at, args.boolean("bytes"));
    }
    const file = open_read(arena, context, full) catch |err| switch (err) {
        error.IsDir => return folder_read(arena, shown_path),
        else => return open_error(arena, context, "read", full, err),
    };
    defer file.close(context.io);
    var hit: ?[]u8 = null;
    var stamp: ?Stamp = null;
    const paged = raw and args.int("offset") != null;
    const probe_stat = if (context.file_lease != .none and !paged)
        file.stat(context.io) catch null
    else
        null;
    if (probe_stat) |stat| {
        hit = try context.file_lease.bytes(context.io, arena, full, stat, max);
        if (hit != null) stamp = Stamp.from_stat(stat);
    }
    if (!(args.boolean("whole") and args.get("byte") != null)) {
        if (try image_refusal(arena, context, full, shown_path, file, hit)) |refusal|
            return refusal;
    }
    if (raw) {
        if (args.int("offset")) |offset| {
            const first: u64 = if (offset < 1) 1 else @intCast(offset);
            const start: ?u64 = if (args.get("byte") != null)
                @intCast(@max(0, args.int("byte") orelse 0))
            else
                null;
            return read_raw_page(
                arena,
                context,
                full,
                file,
                .{ .first = first, .byte = start },
                count_arg(args, "limit", READ_LINES_MAX, RAW_PAGE_LINES_MAX),
                structured,
            );
        }
    }
    const ranged = args.int("offset") != null or args.int("limit") != null;
    const with_nav = ranged and !structured and !raw;
    const bytes = (hit orelse load_opened_with_size(
        arena,
        context,
        full,
        file,
        max,
        if (with_nav) &stamp else null,
        probe_stat,
        if (raw or structured) .known else .zero_is_unknown,
    )) catch |err| switch (err) {
        error.StreamTooLong, error.FileTooBig => {
            // A large font or archive is told as binary, as a small one is.
            var head: [READ_BINARY_PROBE]u8 = undefined;
            const count = file.readPositionalAll(context.io, &head, 0) catch |failure|
                switch (failure) {
                    error.Unseekable => 0, // Its start cannot be read again: the size decides.
                    else => |rest| return open_error(arena, context, "read", full, rest),
                };
            if (std.mem.findScalar(u8, head[0..count], 0) != null)
                return fail(arena, "{s} is a binary file", .{shown_path});
            if (raw) return raw_too_big(arena, context, full, shown_path);
            return file_error(arena, shown_path, err);
        },
        error.IsDir => return folder_read(arena, shown_path),
        else => return open_error(arena, context, "read", full, err),
    };
    if (try is_binary(arena, bytes))
        return fail(arena, "{s} is a binary file ({d} bytes)", .{ shown_path, bytes.len });
    if (raw) {
        if (bytes.len > RAW_BYTES_MAX) return raw_too_big(arena, context, full, shown_path);
        const details = if (structured)
            try json(arena, .{ .path = shown_path, .content = bytes })
        else
            "";
        return .{ .text = bytes, .details_json = details };
    }
    if (bytes.len > FILE_BYTES_MAX) return file_error(arena, shown_path, error.FileTooBig);
    if (bytes.len > READ_OUTLINE_BYTES_MIN and !structured and !args.boolean("full") and
        args.get("offset") == null and args.get("limit") == null)
    {
        if (context.finder) |finder| {
            if (try read_defs.long_outline(arena, finder, full, shown_path, bytes)) |outline|
                return outline;
        }
    }

    // Every line, without its line end; a last line end starts no line.
    var all: std.ArrayList([]const u8) = .empty;
    var rest: []const u8 = bytes;
    while (rest.len > 0 and all.items.len < LINES_MAX) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        var line = rest[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try all.append(arena, line);
        rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
    }
    const total: u32 = @intCast(all.items.len);
    if (total == 0) return .{ .text = try arena.print("({s} is empty)", .{shown_path}) };
    const offset_arg = args.int("offset") orelse 1;
    const offset: u32 = if (offset_arg < 1) 1 else @intCast(@min(offset_arg, @as(i64, LINES_MAX)));
    // The limit has no clamp: below 1 a page shows no line, above the default it shows more
    // lines, up to READ_TEXT_MAX bytes.
    const limit_arg = args.int("limit") orelse READ_LINES_MAX;
    const asked: u32 = if (limit_arg < 1) 0 else @intCast(@min(limit_arg, @as(i64, LINES_MAX)));
    // Past the end: the last page, said once (a retry with a smaller offset costs a round trip).
    const clamped = offset > total;
    const limit: u32 = if (clamped) @max(asked, 1) else asked;
    const first: u32 = if (clamped) (total -| limit) + 1 else offset;

    var shown: std.ArrayList([]const u8) = .empty;
    var shown_tags: std.ArrayList([2]u8) = .empty;
    var text_bytes: usize = 0;
    var long_lines: u32 = 0;
    var cut = false;
    var index: u32 = first - 1;
    while (index < total and shown.items.len < limit and !cut) : (index += 1) {
        const raw_line = all.items[index];
        const tag = model_text.line_tag(raw_line);
        var line = raw_line;
        if (line.len > LINE_BYTES_MAX) {
            const kept = utf8_prefix(line, LINE_BYTES_MAX);
            line = try arena.print(
                "{s}… [line cut: {d} of {d} bytes shown]",
                .{ kept, kept.len, line.len },
            );
            long_lines += 1;
        }
        // A row's bytes as the text numbers it: the line and about 8 bytes of number and tab.
        text_bytes += line.len + 8;
        try shown.append(arena, line);
        try shown_tags.append(arena, tag);
        cut = text_bytes > READ_TEXT_MAX;
    }
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const last = first + @as(u32, @intCast(shown.items.len)) -| 1;
    write_page(
        writer,
        shown_path,
        display(context, full),
        offset,
        clamped,
        first,
        total,
        shown.items,
        shown_tags.items,
        long_lines,
        cut and last < total,
    ) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        const lines = all.items[first - 1 .. first - 1 + shown.items.len];
        details = try json(
            arena,
            .{ .path = shown_path, .first = first, .last = last, .total = total, .lines = lines },
        );
    }
    const nav = if (with_nav)
        try range_nav(arena, context, full, bytes, offset, stamp)
    else
        null;
    return .{ .text = out.written(), .details_json = details, .nav = nav orelse "" };
}

/// The definition a range read starts in, as `[in Name first-last]`; null: the file has no
/// grammar, or the line is outside every definition.
fn range_nav(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    data: []const u8,
    line: u32,
    stamp: ?Stamp,
) std.mem.Allocator.Error!?[]const u8 {
    const finder = context.finder orelse return null;
    if (finder.language(full) == null) return null;
    const defs = try read_defs.file_defs_stamped(arena, finder, full, data, stamp) orelse
        return null;
    return read_defs.nav_line(arena, defs, line);
}

/// A read page: the clamp line of an offset past the end, the lines, the long line note and the
/// cut note of a page over READ_TEXT_MAX.
fn write_page(
    w: *Io.Writer,
    shown_path: []const u8,
    quote_by: []const u8,
    offset: u32,
    clamped: bool,
    first: u32,
    total: u32,
    lines: []const []const u8,
    tags: []const [2]u8,
    long_lines: u32,
    cut: bool,
) Io.Writer.Error!void {
    if (clamped) try w.print(
        "[offset {d} clamped: the file has {d} lines; its last lines follow]\n",
        .{ offset, total },
    );
    try model_text.read_as_tagged(w, shown_path, quote_by, first, total, lines, tags);
    if (long_lines > 0) try w.print(
        "[{d} long lines cut at {d} bytes; codemode read{{path=..., whole=true}} gives the exact bytes]\n",
        .{ long_lines, LINE_BYTES_MAX },
    );
    const last = first + @as(u32, @intCast(lines.len)) -| 1;
    if (cut) try w.print(
        "[output cut at {d} bytes; read on with lines={{{d}, {d}}}]\n",
        .{ READ_TEXT_MAX, last + 1, total },
    );
}

/// The longest prefix of `text` within `max` bytes that ends on a UTF-8 boundary.
pub fn utf8_prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    var steps: u32 = 0;
    while (end > 0 and steps < 4 and (text[end] & 0xc0) == 0x80) : (steps += 1) end -= 1;
    return text[0..end];
}

// write and edit -----------------------------------------------------------------------------

/// Resolves the active write target: borrows the policy-checked handle when present, or opens
/// an unbound handle directly from `full`. Caller calls `deinit` to close only an owned handle.
const ActiveTarget = struct {
    target: WriteTarget,
    owned: bool,

    fn acquire(
        arena: std.mem.Allocator,
        context: *const Context,
        full: []const u8,
    ) write_target.UnboundError!ActiveTarget {
        if (context.write_target) |bound| return .{ .target = bound, .owned = false };
        if (context.bound_mode == .required) return error.CannotBind;
        return .{ .target = try write_target.open(arena, context.io, full), .owned = true };
    }

    fn deinit(active: *ActiveTarget, io: Io) void {
        if (active.owned) active.target.deinit(io);
        active.* = undefined;
    }
};

fn path_inside(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return false;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    const end = dir[dir.len - 1];
    if (end == '/' or end == '\\') return true;
    return path[dir.len] == '/' or path[dir.len] == '\\';
}

/// Refuses native `write` and `edit` targets outside an isolated worktree subagent lane's
/// worktree (allowing its scratch dir and run output folder). Returns null when allowed.
pub fn check_worktree_write(
    arena: std.mem.Allocator,
    io: Io,
    guard: WorktreeGuard,
    target_real: []const u8,
) error{OutOfMemory}!?[]const u8 {
    for ([_][]const u8{ guard.root, guard.scratch, guard.run_out }) |raw_root| {
        if (raw_root.len == 0) continue;
        const resolved = platform_paths.real_path(arena, io, raw_root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => raw_root,
        };
        if (path_inside(target_real, resolved) or path_inside(target_real, raw_root)) return null;
    }
    return try arena.print(
        "refused: \"{s}\" is outside this lane's worktree ({s}). " ++
            "Edit only inside the worktree, $YMIR_SCRATCH, or the run output folder.",
        .{ target_real, guard.root },
    );
}

/// The `write` of an edit{} on a huge file: `rewrite` has the counted steps, and the file goes
/// through them into the temp file of an atomic write. The old file stays until the end.
pub fn rewrite(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    given: std.json.Value,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}!Result {
    const path = args.string("path") orelse return fail(arena, "path must be a string", .{});
    if (std.mem.findScalar(u8, path, 0) != null)
        return fail(arena, "path must not contain NUL bytes", .{});
    const request = std.json.parseFromValueLeaky(
        huge_edit.Request,
        arena,
        given,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(arena, "invalid write arguments: rewrite: {t}", .{err}),
    };
    if (request.steps.len == 0 or request.steps.len > huge_edit.STEPS_MAX or
        request.counts.len != request.steps.len)
        return fail(arena, "invalid write arguments: rewrite: steps", .{});
    for (request.steps) |step| if (step.find.len == 0 and step.delete.len == 0)
        return fail(arena, "invalid write arguments: rewrite: an empty step", .{});
    const io = context.io;
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    var active = ActiveTarget.acquire(arena, context, full) catch |err|
        return file_error(arena, shown_path, err);
    defer active.deinit(io);
    if (context.worktree_guard) |guard| {
        if (try check_worktree_write(arena, io, guard, active.target.real_path)) |why|
            return .{ .text = why, .failed = true };
    }
    var parent = active.target.prepare_write(io) catch |err|
        return file_error(arena, shown_path, err);
    defer parent.deinit(io);
    const opened = write_target.open_read_nofollow_in(
        io,
        parent.dir,
        active.target.leaf,
    ) catch |err| return file_error(arena, shown_path, err);
    defer opened.file.close(io);
    const changed_text = "\"{s}\" changed after its matches were counted, nothing written: " ++
        "make the same call again";
    if (!huge_edit.Source.of(opened.stat).eql(request.source))
        return fail(arena, changed_text, .{shown_path});

    // The old file and the new one are both on the disk until the end.
    const folder = std.fs.path.dirname(active.target.real_path) orelse "/";
    if (build_gate.free_bytes(folder)) |free| {
        const needed = request.out_bytes +| REWRITE_DISK_RESERVE_BYTES;
        if (free < needed) return fail(
            arena,
            "{s}: the edit needs {d} MiB free on the disk for the new file, {d} MiB are free; " ++
                "nothing written",
            .{ shown_path, needed >> 20, free >> 20 },
        );
    }
    var pending = write_target.PendingWrite.init(io, parent.dir, active.target.leaf) catch |err|
        return file_error(arena, shown_path, err);
    defer pending.deinit(io);
    if (!write_target.keep_owner(opened.file, pending.file)) return fail(
        arena,
        "{s}: the new file cannot keep the owner of the old one, nothing written",
        .{shown_path},
    );
    const buffer = try arena.alloc(u8, REWRITE_BUFFER_BYTES);
    var writer = pending.file.writer(io, buffer);
    var diagnostics: huge_edit.Diagnostics = .{};
    const report = huge_edit.run(
        std.heap.smp_allocator,
        arena,
        io,
        opened.file,
        request.source.size,
        request.steps,
        request.crlf,
        .{ .stop = stop },
        &writer.interface,
        &diagnostics,
    ) catch |err| return fail(arena, "{s}, nothing written", .{
        try huge_edit.error_text(arena, shown_path, err, diagnostics),
    });
    writer.interface.flush() catch return fail(arena, "{s}, nothing written", .{
        try huge_edit.error_text(arena, shown_path, error.WriteFailed, diagnostics),
    });
    // The path must still name the file that was read, with the bytes that were read.
    const after = (write_target.stat_leaf_nofollow(
        io,
        parent.dir,
        active.target.leaf,
    ) catch |err| return file_error(arena, shown_path, err)) orelse
        return fail(arena, changed_text, .{shown_path});
    if (!huge_edit.Source.of(after).eql(request.source) or
        !std.mem.eql(u32, report.counts, request.counts))
        return fail(arena, changed_text, .{shown_path});
    pending.commit(io) catch |err| return file_error(arena, shown_path, err);
    if (context.write_observer) |observer| {
        if (observer.record_file_fn) |record_file| record_file(observer.context, full);
    }
    return .{ .text = try arena.print("Wrote {s}", .{shown_path}) };
}

pub fn write(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
) error{OutOfMemory}!Result {
    if (try write_edit_problem(arena, args, .write)) |problem|
        return fail(arena, "invalid write arguments: {s}", .{problem});
    const path = args.string("path").?;
    const append_text = args.string("append");
    const is_append = append_text != null;
    const given = append_text orelse args.string("content").?;
    if (given.len > FILE_BYTES_MAX)
        return fail(arena, "content is larger than {d} MiB", .{FILE_BYTES_MAX >> 20});
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    var active = ActiveTarget.acquire(arena, context, full) catch |err|
        return file_error(arena, shown_path, err);
    defer active.deinit(context.io);
    if (context.worktree_guard) |guard| {
        if (try check_worktree_write(arena, context.io, guard, active.target.real_path)) |why|
            return .{ .text = why, .failed = true };
    }
    var parent = active.target.prepare_write(context.io) catch |err|
        return file_error(arena, shown_path, err);
    defer parent.deinit(context.io);
    var existed = false;
    var old: []const u8 = "";
    if (is_append or structured) {
        if (write_target.open_read_nofollow_in(
            context.io,
            parent.dir,
            active.target.leaf,
        )) |opened| {
            defer opened.file.close(context.io);
            existed = true;
            if (is_append) {
                old = load_opened(
                    arena,
                    context,
                    full,
                    opened.file,
                    FILE_BYTES_MAX,
                    null,
                    opened.stat,
                ) catch |err| return file_error(arena, shown_path, err);
            } else {
                // The old text for the patch; an unreadable old file shows as empty.
                old = load_opened(
                    arena,
                    context,
                    full,
                    opened.file,
                    FILE_BYTES_MAX,
                    null,
                    opened.stat,
                ) catch "";
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.SymLinkLeaf, error.IsDir, error.NotRegularFile => return file_error(
                arena,
                shown_path,
                err,
            ),
            else => {
                if (is_append) return file_error(arena, shown_path, err);
                existed = (write_target.stat_leaf_nofollow(
                    context.io,
                    parent.dir,
                    active.target.leaf,
                ) catch |stat_err| return file_error(arena, shown_path, stat_err)) != null;
            },
        }
    } else {
        const before = write_target.stat_leaf_nofollow(
            context.io,
            parent.dir,
            active.target.leaf,
        ) catch |err| return file_error(arena, shown_path, err);
        existed = before != null;
    }
    const content: []const u8 = if (is_append and existed) blk: {
        if (old.len +| given.len > FILE_BYTES_MAX)
            return fail(arena, "content is larger than {d} MiB", .{FILE_BYTES_MAX >> 20});
        break :blk try std.mem.concat(arena, u8, &.{ old, given });
    } else given;
    write_target.write_atomic_in(
        context.io,
        parent.dir,
        active.target.leaf,
        content,
    ) catch |err| return file_error(arena, shown_path, err);
    if (context.write_observer) |observer| observer.record(full, content);
    const counted = if (is_append and existed) given else content;
    const lines = std.mem.count(
        u8,
        counted,
        "\n",
    ) + @intFromBool(counted.len > 0 and counted[counted.len - 1] != '\n');
    const text = if (is_append and existed) blk: {
        if (given.len == 0) {
            break :blk try arena.print("Appended {s} (+0 lines)", .{shown_path});
        }
        const old_lines = std.mem.count(
            u8,
            old,
            "\n",
        ) + @intFromBool(old.len > 0 and old[old.len - 1] != '\n');
        const new_total = std.mem.count(
            u8,
            content,
            "\n",
        ) + @intFromBool(content.len > 0 and content[content.len - 1] != '\n');
        const first_line: usize = if (old_lines == 0)
            1
        else if (old[old.len - 1] == '\n')
            old_lines + 1
        else
            old_lines;
        const last_line: usize = @max(first_line, new_total);
        break :blk try arena.print(
            "Appended {s} (+{d} lines, lines {d}-{d} of {d})",
            .{ shown_path, lines, first_line, last_line, new_total },
        );
    } else try arena.print("{s} {s} ({d} lines)", .{
        if (existed) "Wrote" else "Created",
        shown_path,
        lines,
    });
    const change = if (structured) try change_patch(arena, old, content) else ChangePatch{};
    const details = if (structured) try change_details(arena, WriteDetails, .{
        .path = shown_path,
        .bytes = content.len,
        .created = !existed,
        .patch = change.patch,
        .patch_coarse = change.patch_coarse,
    }) else "";
    return .{ .text = text, .details_json = details };
}

const WriteEdit = enum { write, edit };

/// The first problem of a write's or an edit's arguments, found before any path or file is
/// used; null when they are valid. Unknown keys pass, and `edits` wins over the single fields.
fn write_edit_problem(
    arena: std.mem.Allocator,
    args: Args,
    tool: WriteEdit,
) error{OutOfMemory}!?[]const u8 {
    const object = args.object orelse return "arguments must be an object";
    const path = args.string("path") orelse return "path must be a string";
    // OS paths are C strings; content and replacement strings stay byte data.
    if (std.mem.findScalar(u8, path, 0) != null) return "path must not contain NUL bytes";
    const keys = [_][]const u8{ "old", "new" };
    switch (tool) {
        .write => {
            const has_content = object.get("content") != null;
            const has_append = object.get("append") != null;
            if (has_content and has_append) return "pass content or append, not both";
            if (has_append) {
                if (args.string("append") == null) return "append must be a string";
                return null;
            }
            if (args.string("content") == null) return "content must be a string";
            return null;
        },
        .edit => {},
    }
    const edits = object.get("edits") orelse {
        return edit_item_problem(arena, args, null, keys);
    };
    const items = switch (edits) {
        .array => |array| array.items,
        else => return "edits must be an array",
    };
    if (items.len == 0) return "no edits";
    for (items, 1..) |item, number| {
        const one: Args = switch (item) {
            .object => |item_object| .{ .object = item_object },
            else => return try arena.print("edit {d} must be an object", .{number}),
        };
        // A dropped key would change the edit (all=true, a near typo): refuse it.
        const BadPosField = enum { prepend, append };
        for (one.object.?.keys()) |key| {
            if (std.meta.stringToEnum(BadPosField, key) != null) {
                return try arena.print(
                    "edit {d}: use before= or after= with line=/lines= (not {s})",
                    .{ number, key },
                );
            }
            if (std.meta.stringToEnum(EditItemField, key) == null) return try arena.print(
                "edit {d}: unknown field {s}; fields: after, before, force, last, line, lines, " ++
                    "near, new, old, replace, seen",
                .{ number, key },
            );
        }
        if (try edit_item_problem(arena, one, number, keys)) |problem| return problem;
    }
    return null;
}

fn edit_item_problem(
    arena: std.mem.Allocator,
    one: Args,
    number: ?usize,
    keys: [2][]const u8,
) error{OutOfMemory}!?[]const u8 {
    const obj = one.object orelse return "edit must be an object";
    if (obj.get("prepend") != null or obj.get("append") != null) {
        const bad = if (obj.get("prepend") != null) "prepend" else "append";
        return if (number) |n|
            try arena.print(
                "edit {d}: use before= or after= with line=/lines= (not {s})",
                .{ n, bad },
            )
        else
            try arena.print("use before= or after= with line=/lines= (not {s})", .{bad});
    }
    const has_lines = obj.get("lines") != null;
    const has_line = obj.get("line") != null;
    const has_last = obj.get("last") != null;
    const has_pos = has_lines or has_line or has_last;
    const has_replace = obj.get("replace") != null;
    const has_before = obj.get("before") != null;
    const has_after = obj.get("after") != null;
    const has_pos_op = has_replace or has_before or has_after;

    if (!has_pos and !has_pos_op) {
        for (keys) |key| {
            if (one.string(key) == null) return if (number) |n|
                try arena.print("edit {d}: {s} must be a string", .{ n, key })
            else
                try arena.print("{s} must be a string", .{key});
        }
        return null;
    }

    if (!has_pos) {
        return if (number) |n|
            try arena.print("edit {d}: replace/before/after requires line= or lines={{a, b}}", .{n})
        else
            "replace/before/after requires line= or lines={a, b}";
    }
    if (obj.get("old") != null or obj.get("new") != null or
        obj.get("between") != null or obj.get("insert") != null)
    {
        return if (number) |n|
            try arena.print(
                "edit {d}: line/lines cannot be combined with old, new, between, or insert; " ++
                    "use replace=, before=, or after=",
                .{n},
            )
        else
            "line/lines cannot be combined with old, new, between, or insert; " ++
                "use replace=, before=, or after=";
    }
    if (has_lines and (has_line or has_last)) {
        return if (number) |n|
            try arena.print("edit {d}: pass lines={{a, b}} or line=N, not both", .{n})
        else
            "pass lines={a, b} or line=N, not both";
    }
    if (has_last and !has_line) {
        return if (number) |n|
            try arena.print("edit {d}: last= requires line=", .{n})
        else
            "last= requires line=";
    }
    if (parse_pos_range(one) == null) {
        return if (number) |n|
            try arena.print(
                "edit {d}: lines={{a, b}} / line=N requires integers with 1 <= a <= b",
                .{n},
            )
        else
            "lines={a, b} / line=N requires integers with 1 <= a <= b";
    }
    const ops: u8 = @as(u8, @intFromBool(has_replace)) +
        @as(u8, @intFromBool(has_before)) +
        @as(u8, @intFromBool(has_after));
    if (ops != 1) {
        return if (number) |n|
            try arena.print("edit {d}: pass exactly one of replace=, before=, or after=", .{n})
        else
            "pass exactly one of replace=, before=, or after=";
    }
    if (has_replace and one.string("replace") == null) return "replace must be a string";
    if (has_before and one.string("before") == null) return "before must be a string";
    if (has_after and one.string("after") == null) return "after must be a string";
    return null;
}

const PosOp = enum { replace, before, after };

const PosRange = struct { first: u32, last: u32 };

fn parse_pos_range(one: Args) ?PosRange {
    if (one.get("lines")) |lv| {
        const arr = switch (lv) {
            .array => |a| a.items,
            else => return null,
        };
        if (arr.len != 2) return null;
        const a = switch (arr[0]) {
            .integer => |n| n,
            else => return null,
        };
        const b = switch (arr[1]) {
            .integer => |n| n,
            else => return null,
        };
        if (a < 1 or b < a or b > std.math.maxInt(u32)) return null;
        return .{ .first = @intCast(a), .last = @intCast(b) };
    }
    const a = one.int("line") orelse return null;
    const b = one.int("last") orelse a;
    if (a < 1 or b < a or b > std.math.maxInt(u32)) return null;
    return .{ .first = @intCast(a), .last = @intCast(b) };
}

/// The keys of one `edits` item.
const EditItemField = enum {
    old,
    new,
    near,
    lines,
    line,
    last,
    replace,
    before,
    after,
    seen,
    force,
};

/// One replacement; `near`: the line of the wanted match when old repeats (0: none).
const Replacement = struct { old: []const u8, new: []const u8, near: u64 };

const PositionEdit = struct {
    first: u32,
    last: u32,
    op: PosOp,
    text: []const u8,
};

const EditItem = union(enum) {
    text: Replacement,
    position: PositionEdit,
};

fn parse_edit_item(one: Args) EditItem {
    if (parse_pos_range(one)) |r| {
        if (one.string("replace")) |s| {
            return .{ .position = .{
                .first = r.first,
                .last = r.last,
                .op = .replace,
                .text = s,
            } };
        }
        if (one.string("before")) |s| {
            return .{ .position = .{
                .first = r.first,
                .last = r.last,
                .op = .before,
                .text = s,
            } };
        }
        return .{ .position = .{
            .first = r.first,
            .last = r.last,
            .op = .after,
            .text = one.string("after").?,
        } };
    }
    return .{ .text = .{
        .old = one.string("old").?,
        .new = one.string("new").?,
        .near = near_of(one),
    } };
}

/// The line an edit's near= names; 0 when absent or not a line.
fn near_of(args: Args) u64 {
    const n = args.int("near") orelse return 0;
    if (n < 1) return 0;
    return @intCast(n);
}

const EditForm = enum { text, patch, structured };

pub fn edit(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
) error{OutOfMemory}!Result {
    return edit_with_form(arena, context, args, if (structured) .structured else .text);
}

pub fn edit_script(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
) error{OutOfMemory}!Result {
    return edit_with_form(arena, context, args, .patch);
}

fn edit_with_form(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    form: EditForm,
) error{OutOfMemory}!Result {
    var result = try edit_batch(arena, context, args, form);
    if (result.failed)
        result.text = try std.mem.concat(arena, u8, &.{ result.text, edit_match.NOTHING_WRITTEN });
    return result;
}

// Do not advertise a ready anchor from an unverified or changed snapshot.
fn edit_snapshot_matches(
    arena: std.mem.Allocator,
    context: *const Context,
    target: *const WriteTarget,
    full: []const u8,
    original: []const u8,
    original_stamp: ?Stamp,
) bool {
    const before = original_stamp orelse return false;
    var uncached = context.*;
    uncached.file_lease = .none;
    const opened = target.open_read_nofollow(context.io) catch return false;
    defer opened.file.close(context.io);
    var after: ?Stamp = null;
    const current = load_opened(
        arena,
        &uncached,
        full,
        opened.file,
        original.len,
        &after,
        opened.stat,
    ) catch return false;
    defer arena.free(current);
    const stamp = after orelse return false;
    return std.meta.eql(before, stamp) and std.mem.eql(u8, original, current);
}

fn edit_batch(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    form: EditForm,
) error{OutOfMemory}!Result {
    if (try write_edit_problem(arena, args, .edit)) |problem|
        return fail(arena, "invalid edit arguments: {s}", .{problem});
    const path = args.string("path").?;
    var plan_items: std.ArrayList(EditItem) = .empty;
    var has_position = false;
    if (args.get("edits")) |edits| {
        const items = edits.array.items;
        if (items.len > EDITS_MAX)
            return fail(arena, "at most {d} edits in one call", .{EDITS_MAX});
        for (items) |item| {
            const one: Args = .{ .object = item.object };
            const parsed_item = parse_edit_item(one);
            if (parsed_item == .position) has_position = true;
            try plan_items.append(arena, parsed_item);
        }
    } else {
        const parsed_item = parse_edit_item(args);
        if (parsed_item == .position) has_position = true;
        try plan_items.append(arena, parsed_item);
    }
    var replacements: std.ArrayList(Replacement) = .empty;
    if (!has_position) {
        for (plan_items.items) |item| {
            var rep = item.text;
            if (!context.outcome.contains(.near)) rep.near = 0;
            try replacements.append(arena, rep);
        }
    }
    const staging = context.outcome.contains(.staged);
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    var active = ActiveTarget.acquire(arena, context, full) catch |err| switch (err) {
        error.SymLinkParent,
        error.UnresolvedLink,
        error.CannotBind,
        error.BadPathName,
        error.NameTooLong,
        => return file_error(arena, shown_path, err),
        else => return open_error(arena, context, "read", full, err),
    };
    defer active.deinit(context.io);
    if (context.worktree_guard) |guard| {
        if (try check_worktree_write(arena, context.io, guard, active.target.real_path)) |why|
            return .{ .text = why, .failed = true };
    }
    const opened = active.target.open_read_nofollow(context.io) catch |err| switch (err) {
        error.SymLinkLeaf, error.NotRegularFile => return file_error(arena, shown_path, err),
        else => return open_error(arena, context, "read", full, err),
    };
    var original_stamp: ?Stamp = null;
    const original: []const u8 = blk: {
        defer opened.file.close(context.io);
        break :blk load_opened(
            arena,
            context,
            full,
            opened.file,
            FILE_BYTES_MAX,
            &original_stamp,
            opened.stat,
        ) catch |err| return open_error(arena, context, "read", full, err);
    };
    if (original.len > FILE_BYTES_MAX) return file_error(arena, shown_path, error.FileTooBig);
    if (has_position) {
        return apply_position_edits(
            arena,
            context,
            &active,
            full,
            shown_path,
            path,
            original,
            plan_items.items,
            form,
        );
    }
    const single = replacements.items.len == 1;
    var content = original;
    var first_line: u32 = 0;
    // The original spans of the edits so far, and the edits that matched the original text.
    var spans: std.ArrayList(edit_match.Span) = .empty;
    var mapped: std.ArrayList(usize) = .empty;
    for (replacements.items, 1..) |replacement, number| {
        if (replacement.old.len == 0) return fail(arena, "edit {d}: old is empty", .{number});
        var from_original = false;
        var at: usize = 0;
        if (std.mem.find(u8, content, replacement.old)) |found| {
            at = found;
            if (std.mem.findPos(u8, content, found + 1, replacement.old) != null) {
                var pick = if (replacement.near > 0)
                    edit_match.pick_near(content, replacement.old, replacement.near)
                else
                    null;
                if (pick == null and number > 1 and staging) {
                    pick = edit_match.staged_at(
                        original,
                        replacement.old,
                        replacement.near,
                        spans.items,
                    );
                    from_original = pick != null;
                }
                at = pick orelse
                    return .{ .text = try edit_match.repeated(
                        arena,
                        content,
                        replacement.old,
                        number,
                        shown_path,
                        number > 1,
                    ), .failed = true };
            }
        } else {
            const staged = if (number > 1 and staging)
                edit_match.staged_at(original, replacement.old, replacement.near, spans.items)
            else
                null;
            at = staged orelse {
                const candidate = edit_match.exact_indent_span(original, replacement.old);
                const exact_span = if (candidate != null and
                    edit_snapshot_matches(
                        arena,
                        context,
                        &active.target,
                        full,
                        original,
                        original_stamp,
                    ))
                    candidate
                else
                    null;
                return .{ .text = try edit_match.missing(
                    arena,
                    original,
                    replacement.old,
                    replacement.new,
                    number,
                    shown_path,
                    path,
                    .{
                        .offer_retry = single and context.outcome.contains(.near),
                        .exact_span = exact_span,
                    },
                ), .failed = true };
            };
            from_original = true;
        }
        try edit_match.staged_keep(
            arena,
            &spans,
            at,
            at + replacement.old.len,
            replacement.new.len,
        );
        if (from_original) try mapped.append(arena, number);
        if (number == 1) first_line = @intCast(std.mem.count(u8, content[0..at], "\n") + 1);
        content = try std.mem.concat(
            arena,
            u8,
            &.{ content[0..at], replacement.new, content[at + replacement.old.len ..] },
        );
    }
    if (content.len > FILE_BYTES_MAX) return fail(
        arena,
        "the edited {s} would be larger than {d} MiB",
        .{ shown_path, FILE_BYTES_MAX >> 20 },
    );
    active.target.write_atomic(context.io, content) catch |err|
        return file_error(arena, shown_path, err);
    if (context.write_observer) |observer| observer.record(full, content);
    const count = replacements.items.len;
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "Edited {s} ({d} {s}{s})", .{ shown_path, count, if (count == 1)
        "change"
    else
        "changes", try huge_size(arena, content.len) });
    for (mapped.items) |number| {
        if (number == 2) {
            try text.appendSlice(arena, "; edit 2 matched the original text; applied after edit 1");
        } else {
            try text.print(
                arena,
                "; edit {d} matched the original text; applied after edits 1-{d}",
                .{ number, number - 1 },
            );
        }
    }
    const change = if (form == .text) ChangePatch{} else try change_patch(arena, original, content);
    const details = switch (form) {
        .text => "",
        .patch => try change_details(arena, struct { patch: []const u8 }, .{
            .patch = change.patch orelse "",
        }),
        .structured => try change_details(arena, EditDetails, .{
            .path = shown_path,
            .edits = count,
            .line = first_line,
            .patch = change.patch,
            .patch_coarse = change.patch_coarse,
        }),
    };
    return .{ .text = text.items, .details_json = details };
}

/// `, huge file: 11.8 MiB` for the receipt of an edit; "" for a normal file.
fn huge_size(arena: std.mem.Allocator, bytes: usize) error{OutOfMemory}![]const u8 {
    if (bytes <= huge_file.NORMAL_BYTES_MAX) return "";
    return arena.print(", huge file: {s}", .{try huge_file.size_text(arena, bytes)});
}

const LineBound = struct {
    start: usize,
    end_no_nl: usize,
    end_with_nl: usize,
    has_nl: bool,
};

fn compute_line_bounds(arena: std.mem.Allocator, data: []const u8) error{OutOfMemory}![]LineBound {
    var bounds: std.ArrayList(LineBound) = .empty;
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.findScalarPos(u8, data, pos, '\n');
        if (nl) |idx| {
            const end_no_nl = if (idx > pos and data[idx - 1] == '\r') idx - 1 else idx;
            try bounds.append(arena, .{
                .start = pos,
                .end_no_nl = end_no_nl,
                .end_with_nl = idx + 1,
                .has_nl = true,
            });
            pos = idx + 1;
        } else {
            try bounds.append(arena, .{
                .start = pos,
                .end_no_nl = data.len,
                .end_with_nl = data.len,
                .has_nl = false,
            });
            pos = data.len;
        }
    }
    return bounds.items;
}

fn count_lines_written(text: []const u8) u32 {
    if (text.len == 0) return 0;
    var count: u32 = 1;
    for (text) |c| if (c == '\n') {
        count += 1;
    };
    if (text[text.len - 1] == '\n') count -= 1;
    return count;
}

const ResolvedSplice = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
    number: usize,
    is_position: bool,
    op: PosOp = .replace,
    line_first: u32 = 0,
    line_last: u32 = 0,
    old_count: u32 = 0,
    new_count: u32 = 0,
};

fn pos_half_span(first: u32, last: u32, op: PosOp) struct { u64, u64 } {
    return switch (op) {
        .replace => .{ @as(u64, first) * 2, @as(u64, last) * 2 },
        .before => .{ @as(u64, first) * 2 - 1, @as(u64, first) * 2 - 1 },
        .after => .{ @as(u64, last) * 2 + 1, @as(u64, last) * 2 + 1 },
    };
}

fn splice_asc(_: void, a: ResolvedSplice, b: ResolvedSplice) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end < b.end;
    return a.number < b.number;
}

fn apply_position_edits(
    arena: std.mem.Allocator,
    context: *const Context,
    active: *ActiveTarget,
    full: []const u8,
    shown_path: []const u8,
    raw_path: []const u8,
    original: []const u8,
    items: []const EditItem,
    form: EditForm,
) error{OutOfMemory}!Result {
    const bounds = try compute_line_bounds(arena, original);
    const total_lines: u32 = @intCast(bounds.len);
    const use_near = context.outcome.contains(.near);

    var splices: std.ArrayList(ResolvedSplice) = .empty;
    for (items, 1..) |item, number| {
        switch (item) {
            .position => |p| {
                if (p.first == 0 or p.last < p.first or p.last > total_lines) {
                    return fail(
                        arena,
                        "edit {d}: lines {d}-{d} out of range ({s} has {d} lines)",
                        .{ number, p.first, p.last, shown_path, total_lines },
                    );
                }
                const first_b = bounds[p.first - 1];
                const last_b = bounds[p.last - 1];
                var start: usize = 0;
                var end: usize = 0;
                var repl: []const u8 = p.text;
                var old_count: u32 = 0;
                var new_count: u32 = 0;
                switch (p.op) {
                    .replace => {
                        old_count = p.last - p.first + 1;
                        start = first_b.start;
                        if (p.text.len == 0) {
                            end = last_b.end_with_nl;
                            repl = "";
                            new_count = 0;
                        } else if (last_b.has_nl and p.text[p.text.len - 1] == '\n') {
                            end = last_b.end_with_nl;
                            repl = p.text;
                            new_count = count_lines_written(p.text);
                        } else {
                            end = last_b.end_no_nl;
                            repl = p.text;
                            new_count = count_lines_written(p.text);
                        }
                    },
                    .before => {
                        old_count = 0;
                        start = first_b.start;
                        end = first_b.start;
                        repl = if (p.text.len > 0 and p.text[p.text.len - 1] == '\n')
                            p.text
                        else
                            try std.mem.concat(arena, u8, &.{ p.text, "\n" });
                        new_count = count_lines_written(repl);
                    },
                    .after => {
                        old_count = 0;
                        if (last_b.has_nl) {
                            start = last_b.end_with_nl;
                            end = last_b.end_with_nl;
                            repl = if (p.text.len > 0 and p.text[p.text.len - 1] == '\n')
                                p.text
                            else
                                try std.mem.concat(arena, u8, &.{ p.text, "\n" });
                        } else {
                            start = original.len;
                            end = original.len;
                            repl = if (p.text.len == 0)
                                "\n\n"
                            else
                                try std.mem.concat(arena, u8, &.{ "\n", p.text });
                        }
                        new_count = if (p.text.len == 0) 1 else count_lines_written(p.text);
                    },
                }
                try splices.append(arena, .{
                    .start = start,
                    .end = end,
                    .replacement = repl,
                    .number = number,
                    .is_position = true,
                    .op = p.op,
                    .line_first = p.first,
                    .line_last = p.last,
                    .old_count = old_count,
                    .new_count = new_count,
                });
            },
            .text => |t| {
                if (t.old.len == 0) return fail(arena, "edit {d}: old is empty", .{number});
                const found = std.mem.find(u8, original, t.old) orelse {
                    return .{ .text = try edit_match.missing(
                        arena,
                        original,
                        t.old,
                        t.new,
                        number,
                        shown_path,
                        raw_path,
                        .{ .offer_retry = false, .exact_span = null },
                    ), .failed = true };
                };
                var at = found;
                if (std.mem.findPos(u8, original, found + 1, t.old) != null) {
                    const near = if (use_near) t.near else 0;
                    const pick = if (near > 0)
                        edit_match.pick_near(original, t.old, near)
                    else
                        null;
                    at = pick orelse return .{ .text = try edit_match.repeated(
                        arena,
                        original,
                        t.old,
                        number,
                        shown_path,
                        false,
                    ), .failed = true };
                }
                const old_nl = std.mem.countScalar(u8, t.old, '\n');
                const new_nl = std.mem.countScalar(u8, t.new, '\n');
                try splices.append(arena, .{
                    .start = at,
                    .end = at + t.old.len,
                    .replacement = t.new,
                    .number = number,
                    .is_position = false,
                    .old_count = @intCast(old_nl + 1),
                    .new_count = @intCast(new_nl + 1),
                });
            },
        }
    }

    // Sort ascending to verify disjointness (refuse any overlapping byte or line ranges).
    std.mem.sort(ResolvedSplice, splices.items, {}, splice_asc);
    for (splices.items, 0..) |prev, i| {
        if (i + 1 >= splices.items.len) break;
        const curr = splices.items[i + 1];
        const both_empty = prev.start == prev.end and curr.start == curr.end;
        const byte_overlap = prev.end > curr.start or (prev.start == curr.start and both_empty);
        const line_overlap = if (prev.is_position and curr.is_position) blk: {
            const pa = pos_half_span(prev.line_first, prev.line_last, prev.op);
            const pb = pos_half_span(curr.line_first, curr.line_last, curr.op);
            break :blk pa[0] <= pb[1] and pb[0] <= pa[1];
        } else false;
        if (byte_overlap or line_overlap) {
            return fail(
                arena,
                "edits {d} and {d} overlap in {s}; combine or make ranges disjoint",
                .{ prev.number, curr.number, shown_path },
            );
        }
    }

    // Compute exact final length over the sorted, disjoint splices before allocating.
    var final_len: usize = original.len;
    for (splices.items) |s| {
        final_len -= s.end - s.start;
        final_len = std.math.add(usize, final_len, s.replacement.len) catch return fail(
            arena,
            "the edited {s} would be larger than {d} MiB",
            .{ shown_path, FILE_BYTES_MAX >> 20 },
        );
    }
    if (final_len > FILE_BYTES_MAX) return fail(
        arena,
        "the edited {s} would be larger than {d} MiB",
        .{ shown_path, FILE_BYTES_MAX >> 20 },
    );

    // Single O(N) forward pass to assemble the edited content.
    const out_buf = try arena.alloc(u8, final_len);
    var cursor: usize = 0;
    var out_pos: usize = 0;
    for (splices.items) |s| {
        const keep = original[cursor..s.start];
        @memcpy(out_buf[out_pos..][0..keep.len], keep);
        out_pos += keep.len;
        @memcpy(out_buf[out_pos..][0..s.replacement.len], s.replacement);
        out_pos += s.replacement.len;
        cursor = s.end;
    }
    const tail = original[cursor..];
    @memcpy(out_buf[out_pos..][0..tail.len], tail);
    out_pos += tail.len;
    std.debug.assert(out_pos == final_len);
    const content: []const u8 = out_buf;
    active.target.write_atomic(context.io, content) catch |err|
        return file_error(arena, shown_path, err);
    if (context.write_observer) |observer| observer.record(full, content);

    // Build concise position receipt + new changed regions with new line numbers.
    const new_bounds = try compute_line_bounds(arena, content);
    const new_total: u32 = @intCast(new_bounds.len);
    const new_lines = try arena.alloc([]const u8, new_bounds.len);
    for (new_bounds, new_lines) |b, *dst| dst.* = content[b.start..b.end_no_nl];

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const count = splices.items.len;
    w.print("Edited {s} ({d} {s}{s})", .{
        shown_path,
        count,
        if (count == 1) "change" else "changes",
        try huge_size(arena, content.len),
    }) catch return error.OutOfMemory;

    var delta: i64 = 0;
    const OmittedSpan = struct { first: u32, last: u32 };
    var shown_regions: std.ArrayList(model_text.ReadRange) = .empty;
    var omitted_spans: std.ArrayList(OmittedSpan) = .empty;
    var receipt_lines_used: usize = 0;
    const RECEIPT_LINES_MAX: usize = 24;
    var pos_shown: usize = 0;
    var first_line: u32 = 1;
    for (splices.items, 0..) |s, idx| {
        if (idx == 0) {
            first_line = if (s.is_position) s.line_first else @intCast(
                std.mem.count(u8, original[0..s.start], "\n") + 1,
            );
        }
        const item_delta: i64 = @as(i64, s.new_count) - @as(i64, s.old_count);
        if (s.is_position) {
            w.writeAll(if (pos_shown == 0) ": " else ", ") catch return error.OutOfMemory;
            pos_shown += 1;
            const shifted_first: u32 = @intCast(@max(@as(i64, 1), @as(i64, s.line_first) + delta));
            const new_first: u32 = switch (s.op) {
                .replace, .before => shifted_first,
                .after => @intCast(@max(@as(i64, 1), @as(i64, s.line_last) + delta + 1)),
            };
            const new_last: u32 = if (s.new_count > 0) new_first + s.new_count - 1 else 0;
            switch (s.op) {
                .replace => {
                    if (s.new_count > 0) {
                        w.print("lines {d}-{d} ({d}) -> {d}-{d} ({d})", .{
                            s.line_first,
                            s.line_last,
                            s.old_count,
                            new_first,
                            new_last,
                            s.new_count,
                        }) catch return error.OutOfMemory;
                    } else {
                        w.print("lines {d}-{d} ({d}) -> deleted (0)", .{
                            s.line_first,
                            s.line_last,
                            s.old_count,
                        }) catch return error.OutOfMemory;
                    }
                },
                .before => {
                    w.print("before line {d} -> {d}-{d} ({d})", .{
                        s.line_first,
                        new_first,
                        new_last,
                        s.new_count,
                    }) catch return error.OutOfMemory;
                },
                .after => {
                    w.print("after line {d} -> {d}-{d} ({d})", .{
                        s.line_last,
                        new_first,
                        new_last,
                        s.new_count,
                    }) catch return error.OutOfMemory;
                },
            }
            if (s.new_count > 0 and new_first >= 1 and new_first <= new_total) {
                const actual_last = @min(new_total, new_last);
                if (receipt_lines_used < RECEIPT_LINES_MAX) {
                    const rem: u32 = @intCast(RECEIPT_LINES_MAX - receipt_lines_used);
                    const capped_end = @min(actual_last, new_first + rem - 1);
                    if (capped_end >= new_first) {
                        const slice = new_lines[new_first - 1 .. capped_end];
                        try shown_regions.append(arena, .{ .first = new_first, .lines = slice });
                        receipt_lines_used += slice.len;
                    }
                    if (capped_end < actual_last) {
                        try omitted_spans.append(arena, .{
                            .first = capped_end + 1,
                            .last = actual_last,
                        });
                    }
                } else {
                    try omitted_spans.append(arena, .{
                        .first = new_first,
                        .last = actual_last,
                    });
                }
            }
        }
        delta += item_delta;
    }
    if (shown_regions.items.len > 0) {
        w.writeByte('\n') catch return error.OutOfMemory;
        model_text.read_ranges(w, shown_path, new_total, shown_regions.items) catch
            return error.OutOfMemory;
    }
    if (omitted_spans.items.len > 0) {
        w.writeAll("\n... receipt omitted lines ") catch return error.OutOfMemory;
        for (omitted_spans.items, 0..) |span, oidx| {
            if (oidx > 0) w.writeAll(", ") catch return error.OutOfMemory;
            if (span.first == span.last) {
                w.print("{d}", .{span.first}) catch return error.OutOfMemory;
            } else {
                w.print("{d}-{d}", .{ span.first, span.last }) catch return error.OutOfMemory;
            }
        }
        w.print(" (cap {d} lines; read{{path=", .{RECEIPT_LINES_MAX}) catch
            return error.OutOfMemory;
        std.json.Stringify.encodeJsonString(shown_path, .{}, w) catch return error.OutOfMemory;
        if (omitted_spans.items.len == 1) {
            w.print(", lines={{{d}, {d}}}}} to inspect)", .{
                omitted_spans.items[0].first,
                omitted_spans.items[0].last,
            }) catch return error.OutOfMemory;
        } else {
            w.writeAll(", lines={") catch return error.OutOfMemory;
            for (omitted_spans.items, 0..) |span, oidx| {
                if (oidx > 0) w.writeAll(", ") catch return error.OutOfMemory;
                w.print("{{{d}, {d}}}", .{ span.first, span.last }) catch
                    return error.OutOfMemory;
            }
            w.writeAll("}} to inspect)") catch return error.OutOfMemory;
        }
    }

    const change = if (form == .text) ChangePatch{} else try change_patch(arena, original, content);
    const details = switch (form) {
        .text => "",
        .patch => try change_details(arena, struct { patch: []const u8 }, .{
            .patch = change.patch orelse "",
        }),
        .structured => try change_details(arena, EditDetails, .{
            .path = shown_path,
            .edits = count,
            .line = first_line,
            .patch = change.patch,
            .patch_coarse = change.patch_coarse,
        }),
    };
    return .{ .text = out.written(), .details_json = details };
}

// walks --------------------------------------------------------------------------------------

pub const Walk = struct {
    failure: ?Result = null,
    /// Paths relative to the walk's start, in name order (depth first).
    files: std.ArrayList([]const u8) = .empty,
    truncated: bool = false,
    /// Who listed the files.
    backend: Searcher.Backend = .builtin,
    /// The first folder the walk could not open: a search would miss its files, so grep and
    /// find fail with it.
    unlisted: ?Unlisted = null,

    pub const Unlisted = struct { path: []const u8, cause: Io.Dir.OpenError };
};

pub fn unlisted_failure(
    arena: std.mem.Allocator,
    unlisted: Walk.Unlisted,
) error{OutOfMemory}!Result {
    return fail(arena, "cannot list {s}: {s}", .{
        unlisted.path,
        missing_path.word(unlisted.cause),
    });
}

/// A link in a walk: its target can be gone or a folder, and grep skips it.
pub fn is_link(io: Io, full: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

pub fn skipped_folder(name: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return true;
    for (SKIPPED_FOLDERS) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

/// A folder the `@` file finder never enters: VCS internals and heavy generated trees.
/// Unlike `skipped_folder` (used by `grep` and `find`), hidden folders such as `.config` or
/// `.github` are entered so dotfiles repositories and config trees appear in `@` mentions.
fn finder_skipped_folder(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".git")) return true;
    for (SKIPPED_FOLDERS) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

fn finder_skipped_subfolder(relative: []const u8, name: []const u8) bool {
    if (finder_skipped_folder(name)) return true;
    if (std.mem.eql(u8, name, "local") and
        (std.mem.eql(u8, relative, ".ymir") or std.mem.endsWith(u8, relative, "/.ymir")))
    {
        return true;
    }
    return false;
}

const WalkVisibility = enum(u8) { visible, include_hidden };

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The files under `start` (a folder), depth first in name order, without recursion: the
/// pending folders are a stack. The `.rgignore`, `.ignore` and `.gitignore` files from `start`
/// down and the `.git/info/exclude` of `start` apply (search/ignore.zig).
pub fn walk(arena: std.mem.Allocator, io: Io, start: []const u8) error{OutOfMemory}!Walk {
    return walk_until(arena, io, start, start, .{ .io = io }, null, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // A stop with no flag and no deadline never ends a walk.
        error.Canceled, error.Timeout => unreachable,
    };
}

/// Walks `start` under `context.root`, honoring ignore files in parent folders between
/// `context.root` and `start`, and stopping on `stop`.
pub fn walk_under(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
    stop: Stop,
) Searcher.Error!Walk {
    const top = if (context.root.len > 0) context.root else start;
    const scoped = context.search_scope != null or context.library_scope != null;
    const access: ?*const Context = if (scoped) context else null;
    return walk_until(arena, context.io, top, start, stop, access, null);
}

pub fn walk_for(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
) std.mem.Allocator.Error!Walk {
    if (context.library_root == null) return walk(arena, context.io, start);
    const stop: Stop = .{ .io = context.io };
    return walk_until(arena, context.io, start, start, stop, context, null) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled, error.Timeout => unreachable,
        };
}

/// The files find lists under `start` (a folder) for `pattern`: the walk with the pattern as an
/// override. Both routes omit `.git`; only rg omits `.ymir/local`.
pub fn walk_matching(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
    pattern: []const u8,
) std.mem.Allocator.Error!Walk {
    return list_matching(arena, context, start, pattern, .{
        .searcher = context.searcher,
        .stop = .after_ms(context.io, context.stop, SEARCH_MS_MAX),
    });
}

fn rg_exclusions(
    _: std.mem.Allocator,
    context: *const Context,
    _: []const u8,
) error{OutOfMemory}!?[]const []const u8 {
    return if (context.search_scope == null) &.{} else null;
}

fn list_matching(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
    pattern: []const u8,
    search: Search,
) error{OutOfMemory}!Walk {
    const library: ?*const Context = if (context.library_root == null) null else context;
    const top = if (library == null) context.root else start;
    const stop = search.stop;
    if (library == null) if (search.searcher) |searcher| {
        const excludes = try rg_exclusions(arena, context, start);
        var answering: Searcher.Backend = .rg;
        const output = (if (excludes) |globs|
            searcher.rg_paths(arena, start, pattern, globs, stop)
        else if (searcher.order.load(.acquire) != .builtin)
            scoped_rg(arena, context, searcher, start, pattern, null, stop, &answering)
        else
            null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => |cause| return .{
                .backend = answering,
                .failure = try listing_stopped(arena, .rg, cause),
            },
        };
        if (output) |answer| switch (answer) {
            .failure => |note| return .{
                .backend = answering,
                .failure = .{ .failed = true, .text = note },
            },
            .bytes => |bytes| {
                var result: Walk = .{ .backend = .rg };
                // rg enters no linked folder: a listed path is the real folder and its name.
                const real_start = Io.Dir.cwd().realPathFileAlloc(
                    context.io,
                    start,
                    arena,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return result,
                };
                var paths = std.mem.splitScalar(u8, bytes, 0);
                while (paths.next()) |path| {
                    const name = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
                    if (!safe_search_path(name)) continue;
                    stop.check() catch |err| return .{
                        .backend = .rg,
                        .failure = try listing_stopped(arena, .rg, err),
                    };
                    if (!try listed_admits(arena, context, start, real_start, name))
                        continue;
                    if (result.files.items.len >= WALK_FILES_MAX) {
                        result.truncated = true;
                        break;
                    }
                    try result.files.append(arena, name);
                }
                std.mem.sort([]const u8, result.files.items, {}, path_less);
                return result;
            },
        };
    };
    const override = override_of(pattern, .grep);
    return walk_until(arena, context.io, top, start, stop, context, override) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => |cause| return .{
                .failure = try stopped(arena, .find, cause),
            },
        };
}

/// `search_admits` for an entry of the walk folder `full` (`relative` from the start): a link
/// is left out, and the real path of any other entry comes from the real start. An entry of
/// unknown kind takes the full lookup.
fn entry_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    real_start: ?[]const u8,
    relative: []const u8,
    entry: Io.Dir.Entry,
) error{OutOfMemory}!bool {
    switch (entry.kind) {
        .sym_link => return false,
        .unknown => return try search_path(
            arena,
            context,
            try std.fs.path.join(arena, &.{ full, entry.name }),
        ) != null,
        else => {},
    }
    const base = real_start orelse return false;
    const real = if (relative.len == 0)
        try std.fs.path.join(arena, &.{ base, entry.name })
    else
        try std.fs.path.join(arena, &.{ base, relative, entry.name });
    return canonical_search_admits(arena, context, real);
}

/// `search_admits` for a file that rg listed under `start`, whose real path is `real_start`.
fn listed_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
    real_start: []const u8,
    name: []const u8,
) error{OutOfMemory}!bool {
    const full = try std.fs.path.join(arena, &.{ start, name });
    const stat = Io.Dir.cwd().statFile(context.io, full, .{ .follow_symlinks = false }) catch
        return false;
    if (stat.kind == .sym_link) return false;
    return canonical_search_admits(arena, context, try std.fs.path.join(arena, &.{
        real_start, name,
    }));
}

fn search_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) error{OutOfMemory}!bool {
    return try search_path(arena, context, full) != null;
}

fn search_path(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) error{OutOfMemory}!?[]const u8 {
    const real = Io.Dir.cwd().realPathFileAlloc(context.io, full, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (is_link(context.io, full)) return null;
    if (!try canonical_search_admits(arena, context, real)) return null;
    return real;
}

fn canonical_search_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    real: []const u8,
) error{OutOfMemory}!bool {
    if (context.search_scope orelse context.library_scope) |scope| {
        if ((try scope.check(scope.context, arena, real)).len > 0) return false;
    }
    return true;
}

fn listing_stopped(
    arena: std.mem.Allocator,
    backend: Searcher.Backend,
    cause: Stop.Error,
) error{OutOfMemory}!Result {
    if (backend == .rg and cause == error.Canceled)
        return .{ .failed = true, .text = "search cancelled" };
    return stopped(arena, .find, cause);
}

pub fn guess_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    path: []const u8,
) error{OutOfMemory}!bool {
    return search_admits(arena, context, path);
}

fn ignore_for(context: ?*const Context) Ignore {
    const access = context orelse return .{};
    return .{ .scope = .{ .context = @constCast(access), .check = ignore_refusal } };
}

fn ignore_refusal(
    ptr: *anyopaque,
    arena: std.mem.Allocator,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    const context: *const Context = @ptrCast(@alignCast(ptr));
    return if (try search_admits(arena, context, path)) "" else "denied";
}

fn safe_search_path(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    var parts = std.fs.path.componentIterator(path);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, "..")) return false;
    }
    return true;
}

/// A find pattern or a grep glob that is not negated works as an rg `-g` override: a file it
/// matches is kept even when an ignore rule leaves it out, and a folder it matches is entered
/// even when hidden, skipped or ignored. `.git` stays out, and for find also `.ymir/local`
/// under the start (ymir's own state). The reference chooses rg for both when rg is on PATH:
/// a0301b53d:src/harness/search.odin:26-44 (fff first), fff declines a find (270-272) and a
/// grep with a glob (fff_search.odin:95); rg runs them at search.odin:343-344 and 357-358.
const Override = struct {
    glob: []const u8,
    tool: OverrideTool,

    /// The path (from the start, `/` separators) is never listed or entered.
    fn excluded(override: Override, relative: []const u8) bool {
        const slash = std.mem.findScalarLast(u8, relative, '/');
        const name = if (slash) |at| relative[at + 1 ..] else relative;
        if (std.mem.eql(u8, name, ".git")) return true;
        return switch (override.tool) {
            .find => std.mem.eql(u8, relative, ".ymir/local"),
            .grep => false,
        };
    }
};

const OverrideTool = enum { find, grep };

fn override_of(glob: ?[]const u8, tool: OverrideTool) ?Override {
    const pattern = glob orelse return null;
    if (pattern.len == 0 or pattern[0] == '!') return null;
    return .{ .glob = pattern, .tool = tool };
}

/// A folder the walk will open: its path from the start and the ignore rules of its entries.
const Pending = struct { relative: []const u8, rules: Ignore.Folder };

/// `a/b`, or one of them when the other is empty.
fn join_relative(
    arena: std.mem.Allocator,
    a: []const u8,
    b: []const u8,
) error{OutOfMemory}![]const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return arena.print("{s}/{s}", .{ a, b });
}

/// `walk` with the ignore rules of `top` (the project root: rg's and fff's top), checked
/// against `stop` at each folder. A `start` under `top` gets the ignore files of the folders
/// between them too; a `start` outside it is its own top.
fn walk_until(
    arena: std.mem.Allocator,
    io: Io,
    top: []const u8,
    start: []const u8,
    stop: Stop,
    access: ?*const Context,
    override: ?Override,
) Searcher.Error!Walk {
    return walk_until_with(arena, io, top, start, stop, access, override, .visible);
}

fn walk_until_with(
    arena: std.mem.Allocator,
    io: Io,
    top: []const u8,
    start: []const u8,
    stop: Stop,
    access: ?*const Context,
    override: ?Override,
    visibility: WalkVisibility,
) Searcher.Error!Walk {
    const library = if (access != null and access.?.library_root != null) access else null;
    const under = Searcher.scope_of(top, start);
    const ignore_top = if (under != null) top else start;
    // The rules read paths with `/` separators.
    const scope = if (std.fs.path.sep == '/' or under == null)
        under orelse ""
    else
        try std.mem.replaceOwned(u8, arena, under.?, "\\", "/");
    var ignore = ignore_for(access);
    const outer: Ignore.Folder = if (library == null)
        try ignore.above_levels(arena, io, ignore_top, scope, .folder)
    else
        .{};
    var result: Walk = .{};
    // The walk enters no link: the real path of an entry is the real start, the folders
    // between and the name. Resolved once; null admits no entry, as each lookup would fail.
    const real_start: ?[]const u8 = if (access == null) null else blk: {
        const resolved = Io.Dir.cwd().realPathFileAlloc(io, start, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk null,
        };
        const disp = platform_paths.display_path(
            arena,
            platform_paths.Os.native,
            resolved,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :blk null,
        };
        break :blk canonical_real_path(io, disp);
    };
    var stack: std.ArrayList(Pending) = .empty;
    try stack.append(arena, .{ .relative = "", .rules = outer });
    var opened: u32 = 0;
    var visited: u32 = 0;
    var names: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    while (stack.pop()) |pending| {
        try stop.check();
        opened += 1;
        if (opened > WALK_FOLDERS_MAX or visited == WALK_FILES_MAX) {
            result.truncated = true;
            break;
        }
        const relative = pending.relative;
        const full = if (relative.len == 0)
            start
        else
            try std.fs.path.join(arena, &.{ start, relative });
        var dir = if (library) |context|
            open_folder(arena, context, full) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            }
        else
            Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch |err| {
                if (result.unlisted == null) result.unlisted = .{ .path = full, .cause = err };
                continue;
            };
        defer dir.close(io);
        names.clearRetainingCapacity();
        folders.clearRetainingCapacity();
        var ignore_files: std.EnumSet(Ignore.Kind) = .empty;
        var git_here = false;
        var iterator = dir.iterate();
        while (iterator.next(io) catch |err| walk_end(err)) |entry| {
            try stop.check();
            if (visited == WALK_FILES_MAX) {
                result.truncated = true;
                break;
            }
            visited += 1;
            if (std.mem.eql(u8, entry.name, ".git")) git_here = true;
            if (access) |context| {
                if (!try entry_admits(arena, context, full, real_start, relative, entry))
                    continue;
            }
            if (library != null and entry.kind != .directory and entry.kind != .file) continue;
            const name = try arena.dupe(u8, entry.name);
            if (entry.kind == .directory) {
                const skip = switch (visibility) {
                    .visible => skipped_folder(name),
                    .include_hidden => finder_skipped_subfolder(relative, name),
                };
                if (override != null or !skip) try folders.append(arena, name);
            } else {
                if (Ignore.kind_of_name(name)) |kind| ignore_files.insert(kind);
                try names.append(arena, name);
            }
        }
        // The folder's path from the ignore top: the base of its own ignore file.
        const from_top = try join_relative(arena, scope, relative);
        const here = if (library == null) try ignore.enter_folder(
            arena,
            io,
            full,
            from_top,
            pending.rules,
            ignore_files,
            git_here,
        ) else pending.rules;
        const ruled = !Ignore.levels_empty(here.levels);
        std.mem.sort([]const u8, names.items, {}, less_than);
        std.mem.sort([]const u8, folders.items, {}, less_than);
        for (names.items) |name| {
            var forced = false;
            if (override) |kept| {
                const path = try join_relative(arena, relative, name);
                if (kept.excluded(path)) continue;
                forced = glob_matches(kept.glob, path);
            }
            if (!forced and visibility == .visible and is_hidden(name)) continue;
            if (!forced and ruled and ignore.ignored_by(
                here.levels,
                try join_relative(arena, from_top, name),
                false,
            ))
                continue;
            if (library) |context| {
                var scratch: std.heap.ArenaAllocator = .init(arena);
                defer scratch.deinit();
                const path = try std.fs.path.join(scratch.allocator(), &.{ full, name });
                admitted(scratch.allocator(), context, path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
            }
            if (result.files.items.len >= WALK_FILES_MAX) {
                result.truncated = true;
                return result;
            }
            try result.files.append(arena, try join_relative(arena, relative, name));
        }
        if (result.truncated) break;
        // Reverse order on the stack: the first name comes out first.
        var index = folders.items.len;
        while (index > 0) {
            index -= 1;
            const name = folders.items[index];
            const path = try join_relative(arena, relative, name);
            var forced = false;
            if (override) |kept| {
                if (kept.excluded(path)) continue;
                forced = glob_matches(kept.glob, path);
                if (!forced and skipped_folder(name)) continue;
            }
            if (!forced and ruled and ignore.ignored_by(
                here.levels,
                try join_relative(arena, from_top, name),
                true,
            ))
                continue;
            try stack.append(
                arena,
                .{ .relative = try join_relative(arena, relative, name), .rules = here },
            );
        }
    }
    return result;
}

/// The files a search reads under `start` (a folder under `top`, the project root, or outside
/// it): from the first backend that answers, else from the walk. A backend's files get the
/// walk's folder rules and order.
fn search_files(
    arena: std.mem.Allocator,
    io: Io,
    search: Search,
    top: []const u8,
    start: []const u8,
    query: Searcher.Query,
) Searcher.Error!Walk {
    const searcher = search.searcher orelse
        return walk_until(arena, io, top, start, search.stop, null, null);
    var found = try searcher.files(arena, start, query, WALK_FILES_MAX, search.stop) orelse
        return walk_until(arena, io, top, start, search.stop, null, null);
    if (found.backend == .fff) {
        if (!try fff_covers(arena, io, searcher, top, start, search.stop)) {
            found = try searcher.files_after_fff(
                arena,
                start,
                query,
                WALK_FILES_MAX,
                search.stop,
            ) orelse
                return walk_until(arena, io, top, start, search.stop, null, null);
        }
    }
    var result: Walk = .{ .truncated = found.truncated, .backend = found.backend };
    try result.files.ensureTotalCapacity(arena, found.paths.len);
    for (found.paths) |path| {
        if (walk_leaves_out(path)) continue;
        result.files.appendAssumeCapacity(path);
    }
    std.mem.sort([]const u8, result.files.items, {}, walk_order);
    return result;
}

/// fff searches only the files of its index, with its own ignore rules, and its grep skips the
/// ones it calls binary. So its answer counts only when its index under `start` (outside the
/// walk's skipped folders) holds the files the walk keeps and no other, and each indexed one it
/// calls binary grep skips too. A walk or an index past its limit is not covered. The check
/// costs a walk (no file reads but the binary ones' first bytes), so the searcher keeps its
/// verdict per folder until the next rescan or `Searcher.COVER_MS_MAX`.
fn fff_covers(
    arena: std.mem.Allocator,
    io: Io,
    searcher: *Searcher,
    top: []const u8,
    start: []const u8,
    stop: Stop,
) Searcher.Error!bool {
    const rescans = switch (try searcher.cover_get(start)) {
        .kept => |covered| return covered,
        .check => |rescans| rescans,
    };
    const covered = covered: {
        const walked = try walk_until(arena, io, top, start, stop, null, null);
        if (walked.truncated) break :covered false;
        const indexed = try searcher.fff_indexed(
            arena,
            start,
            WALK_FILES_MAX,
            stop,
        ) orelse break :covered false;
        break :covered try fff_covered(arena, io, start, walked.files.items, indexed);
    };
    try searcher.cover_put(start, rescans, covered);
    return covered;
}

/// `files` (the walk's, from `start`) and the files of `indexed` outside the skipped folders are
/// the same set, and each indexed one marked binary is a file grep skips.
fn fff_covered(
    arena: std.mem.Allocator,
    io: Io,
    start: []const u8,
    files: []const []const u8,
    indexed: []const fff.IndexedFile,
) error{OutOfMemory}!bool {
    assert(indexed.len <= fff.RESULTS_MAX);
    var walked: std.hash_map.String(void) = .empty;
    try walked.ensureTotalCapacity(arena, @intCast(files.len));
    for (files) |file| walked.putAssumeCapacity(file, {});
    // The index holds each path once: a count equal to the walk's means the same set.
    var kept: usize = 0;
    for (indexed) |file| {
        if (walk_leaves_out(file.path)) continue;
        if (!walked.contains(file.path)) return false;
        kept += 1;
        if (file.binary and !grep_skips(io, try std.fs.path.join(arena, &.{ start, file.path })))
            return false;
    }
    return kept == files.len;
}

/// grep reads no line of the file: it does not open, it is over GREP_FILE_BYTES_MAX, or its
/// first BINARY_PROBE bytes hold a NUL.
fn grep_skips(io: Io, path: []const u8) bool {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return true;
    defer file.close(io);
    const stat = file.stat(io) catch return true;
    if (stat.size > GREP_FILE_BYTES_MAX) return true;
    var probe: [BINARY_PROBE]u8 = undefined;
    const length = file.readPositionalAll(io, &probe, 0) catch return true;
    return has_nul(probe[0..length]);
}

/// A client's file finder: at most `limit` files under `root`, best first for `query`.
pub const Ranked = struct { paths: []const []const u8, backend: Searcher.Backend };

/// The files of a client's file finder: fff ranks them when it is the first backend and its
/// index covers the walk's files (the kept verdict, as for a search), else the first backend
/// that lists them (or the walk) gives them and `rank` orders them. So an ignore rule fff does
/// not follow (`.git/info/exclude`, a `.gitignore`) hides a file here too. A path with a link at
/// any part is left out (search/confine.zig): the finder never names a file outside the project.
fn fff_covers_finder(
    arena: std.mem.Allocator,
    io: Io,
    searcher: *Searcher,
    root: []const u8,
    stop: Stop,
) Searcher.Error!bool {
    const rescans = switch (try searcher.finder_cover_get()) {
        .kept => |covered| return covered,
        .check => |rescans| rescans,
    };
    const covered = covered: {
        const walked = try walk_until_with(
            arena,
            io,
            root,
            root,
            stop,
            null,
            null,
            .include_hidden,
        );
        if (walked.truncated) break :covered false;
        const indexed = try searcher.fff_indexed(
            arena,
            root,
            WALK_FILES_MAX,
            stop,
        ) orelse break :covered false;
        break :covered try fff_covered_finder(arena, walked.files.items, indexed);
    };
    try searcher.finder_cover_put(rescans, covered);
    return covered;
}

fn fff_covered_finder(
    arena: std.mem.Allocator,
    files: []const []const u8,
    indexed: []const fff.IndexedFile,
) error{OutOfMemory}!bool {
    assert(indexed.len <= fff.RESULTS_MAX);
    var walked: std.hash_map.String(void) = .empty;
    try walked.ensureTotalCapacity(arena, @intCast(files.len));
    for (files) |file| walked.putAssumeCapacity(file, {});
    var kept: usize = 0;
    for (indexed) |file| {
        if (finder_leaves_out(file.path)) continue;
        if (!walked.contains(file.path)) return false;
        kept += 1;
    }
    return kept == files.len;
}

fn search_files_finder(
    arena: std.mem.Allocator,
    io: Io,
    search: Search,
    root: []const u8,
) Searcher.Error!Walk {
    const searcher = search.searcher orelse
        return walk_until_with(arena, io, root, root, search.stop, null, null, .include_hidden);
    const found = try searcher.files_after_fff(
        arena,
        root,
        .finder,
        WALK_FILES_MAX,
        search.stop,
    ) orelse
        return walk_until_with(arena, io, root, root, search.stop, null, null, .include_hidden);
    var result: Walk = .{ .truncated = found.truncated, .backend = found.backend };
    try result.files.ensureTotalCapacity(arena, found.paths.len);
    for (found.paths) |path| {
        if (finder_leaves_out(path)) continue;
        result.files.appendAssumeCapacity(path);
    }
    std.mem.sort([]const u8, result.files.items, {}, walk_order);
    return result;
}

const PATH_LS_MAX: u32 = 5000;
const PATH_DEEP_WALK_MS_MAX: u64 = 250;
const MACOS_DATA_VOLUME = "/System/Volumes/Data";

/// Parsed path query (`~/`, `/`, `../`, `~`, `..`) with its canonical real base folder.
pub const PathQuery = struct {
    base: []const u8,
    prefix: []const u8,
    rest: []const u8,
    wide: bool,
};

/// Result of resolving a mention query as a filesystem path query.
pub const PathQueryResolution = union(enum) {
    not_path,
    unavailable,
    resolved: struct {
        query: PathQuery,
        /// Real path before macOS firmlink normalization, when different from `query.base`.
        raw_real: ?[]const u8 = null,
    },
};

/// On macOS, `/System/Volumes/Data/<rest>` aliases `/<rest>` across APFS firmlinks. When both
/// paths resolve to the same inode, return `/<rest>` so policy locks and rules apply uniformly.
fn canonical_real_path(io: Io, real: []const u8) []const u8 {
    if (builtin.os.tag != .macos) return real;
    if (!std.mem.startsWith(u8, real, MACOS_DATA_VOLUME ++ "/")) return real;
    const alias = real[MACOS_DATA_VOLUME.len..];
    const real_stat = Io.Dir.cwd().statFile(io, real, .{}) catch return real;
    const alias_stat = Io.Dir.cwd().statFile(io, alias, .{}) catch return real;
    if (real_stat.inode == alias_stat.inode) return alias;
    return real;
}

/// Resolves a path query (`~/`, `/`, `../`, `~`, `..`) to the canonical real path of its base
/// folder and splits the typed prefix from the remaining filter.
pub fn resolve_path_query(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    home: []const u8,
    query: []const u8,
) error{OutOfMemory}!PathQueryResolution {
    const is_path = std.mem.startsWith(u8, query, "~/") or
        std.mem.startsWith(u8, query, "/") or
        std.mem.startsWith(u8, query, "../") or
        std.mem.eql(u8, query, "~") or
        std.mem.eql(u8, query, "..");
    if (!is_path) return .not_path;
    const prefix, const rest = if (std.mem.findScalarLast(u8, query, '/')) |cut|
        .{ query[0 .. cut + 1], query[cut + 1 ..] }
    else
        .{ try std.fmt.allocPrint(arena, "{s}/", .{query}), "" };
    const raw = if (std.mem.startsWith(u8, prefix, "~/")) blk: {
        if (home.len == 0) return .unavailable;
        break :blk try std.fmt.allocPrint(arena, "{s}{s}", .{ home, prefix[1..] });
    } else if (std.mem.startsWith(u8, prefix, "/"))
        prefix
    else
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, prefix });
    if (std.mem.findScalar(u8, raw, 0) != null) return .unavailable;
    const lexical = try std.fs.path.resolve(arena, &.{raw});
    const resolved = Io.Dir.cwd().realPathFileAlloc(io, lexical, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unavailable,
    };
    const disp = platform_paths.display_path(
        arena,
        platform_paths.Os.native,
        resolved,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unavailable,
    };
    const base = canonical_real_path(io, disp);
    const raw_real: ?[]const u8 = if (base.ptr != disp.ptr) disp else null;
    const real_home: []const u8 = if (home.len == 0) "" else blk: {
        const home_res = Io.Dir.cwd().realPathFileAlloc(io, home, arena) catch break :blk home;
        const home_disp = platform_paths.display_path(
            arena,
            platform_paths.Os.native,
            home_res,
        ) catch break :blk home;
        break :blk canonical_real_path(io, home_disp);
    };
    const wide = rest.len == 0 or
        (home.len > 0 and (std.mem.eql(u8, base, home) or std.mem.eql(u8, base, real_home))) or
        std.mem.eql(u8, base, "/") or
        (builtin.os.tag == .macos and std.mem.eql(u8, base, MACOS_DATA_VOLUME));
    return .{ .resolved = .{
        .query = .{ .base = base, .prefix = prefix, .rest = rest, .wide = wide },
        .raw_real = raw_real,
    } };
}

const LsEntry = struct {
    name: []const u8,
    dir: bool,
};

fn ls_entry_less(_: void, a: LsEntry, b: LsEntry) bool {
    if (a.dir != b.dir) return a.dir;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn ranked_path_query(
    arena: std.mem.Allocator,
    io: Io,
    search: Search,
    q: PathQuery,
    limit: u32,
) Searcher.Error!Ranked {
    var dir = Io.Dir.cwd().openDir(io, q.base, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .paths = &.{}, .backend = .builtin },
    };
    defer dir.close(io);
    var entries: std.ArrayList(LsEntry) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        try search.stop.check();
        if (entries.items.len >= PATH_LS_MAX) break;
        if (entry.kind == .sym_link) continue;
        const full = try std.fs.path.join(arena, &.{ q.base, entry.name });
        var is_dir = entry.kind == .directory;
        if (entry.kind == .unknown) {
            const st = Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch
                continue;
            if (st.kind == .sym_link) continue;
            is_dir = st.kind == .directory;
        }
        try entries.append(arena, .{
            .name = try arena.dupe(u8, entry.name),
            .dir = is_dir,
        });
    }
    std.mem.sort(LsEntry, entries.items, {}, ls_entry_less);
    const hidden = std.mem.startsWith(u8, q.rest, ".");
    var names: std.ArrayList([]const u8) = .empty;
    var map: std.ArrayList(usize) = .empty;
    for (entries.items, 0..) |e, idx| {
        if (!hidden and std.mem.startsWith(u8, e.name, ".")) continue;
        try names.append(arena, e.name);
        try map.append(arena, idx);
    }
    var out: std.ArrayList([]const u8) = .empty;
    if (q.rest.len == 0) {
        const count = @min(names.items.len, limit);
        try out.ensureTotalCapacity(arena, count);
        for (0..count) |i| {
            const e = entries.items[map.items[i]];
            const suffix: []const u8 = if (e.dir) "/" else "";
            out.appendAssumeCapacity(
                try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ q.prefix, e.name, suffix }),
            );
        }
        return .{ .paths = out.items, .backend = .builtin };
    }
    const immediate = try rank.best(arena, q.rest, names.items, limit);
    if (q.wide or immediate.len > 0) {
        try out.ensureTotalCapacity(arena, immediate.len);
        for (immediate) |matched_name| {
            var is_dir = false;
            for (names.items, map.items) |n, idx| {
                if (n.ptr == matched_name.ptr) {
                    is_dir = entries.items[idx].dir;
                    break;
                }
            }
            const suffix: []const u8 = if (is_dir) "/" else "";
            out.appendAssumeCapacity(
                try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ q.prefix, matched_name, suffix }),
            );
        }
        return .{ .paths = out.items, .backend = .builtin };
    }
    // Deep fallback only when no immediate child matches; cap its budget so browsing large
    // folders like ~/projects never stalls a find thread for seconds on a typo.
    const bounded_stop = Stop.after_ms(
        io,
        search.stop.flag,
        search.stop.left_ms(PATH_DEEP_WALK_MS_MAX),
    );
    const walked = try walk_until_with(
        arena,
        io,
        q.base,
        q.base,
        bounded_stop,
        null,
        null,
        .visible,
    );
    const best = try rank.best(arena, q.rest, walked.files.items, limit);
    var deep_out = try arena.alloc([]const u8, best.len);
    for (best, 0..) |rel, i| {
        deep_out[i] = try std.fmt.allocPrint(arena, "{s}{s}", .{ q.prefix, rel });
    }
    return .{ .paths = deep_out, .backend = walked.backend };
}

pub fn ranked_files(
    arena: std.mem.Allocator,
    io: Io,
    search: Search,
    root: []const u8,
    query: []const u8,
    limit: u32,
) Searcher.Error!Ranked {
    assert(limit >= 1);
    assert(query.len <= rank.QUERY_BYTES_MAX);
    if (search.path_query) |pq| {
        return ranked_path_query(arena, io, search, pq, limit);
    }
    switch (try resolve_path_query(arena, io, root, search.home, query)) {
        .not_path => {},
        .unavailable => return .{ .paths = &.{}, .backend = .builtin },
        .resolved => |res| {
            return ranked_path_query(arena, io, search, res.query, limit);
        },
    }
    if (search.searcher) |searcher| {
        if (try searcher.ranked(arena, query, limit, search.stop)) |paths| covered: {
            if (!try fff_covers_finder(arena, io, searcher, root, search.stop)) break :covered;
            var kept: std.ArrayList([]const u8) = try .initCapacity(arena, paths.len);
            for (paths) |path| {
                if (!finder_leaves_out(path)) kept.appendAssumeCapacity(path);
            }
            return .{
                .paths = try plain_files(arena, io, root, kept.items, search.stop),
                .backend = .fff,
            };
        }
    }
    const listed = try search_files_finder(arena, io, search, root);
    const best = try rank.best(arena, query, listed.files.items, limit);
    return .{
        .paths = try plain_files(arena, io, root, best, search.stop),
        .backend = listed.backend,
    };
}

/// The paths of `paths`, in order, that name a regular file under `root` with no link at any
/// part; none when the root does not open.
fn plain_files(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    paths: []const []const u8,
    stop: Stop,
) Searcher.Error![]const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return &.{},
    };
    defer dir.close(io);
    var kept: std.ArrayList([]const u8) = try .initCapacity(arena, paths.len);
    for (paths) |path| {
        try stop.check();
        const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (st.kind == .file) kept.appendAssumeCapacity(path);
    }
    return kept.items;
}

/// A walk never lists `relative` (a file path with `/` separators): its name is hidden, or a
/// folder on its path is one a walk never enters.
fn walk_leaves_out(relative: []const u8) bool {
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        // The last part is the file.
        if (parts.index == null) return is_hidden(part);
        if (skipped_folder(part)) return true;
    }
    return false;
}

/// A path the `@` file finder never lists: under `.git`, under `.ymir/local`, or under a
/// skipped folder.
fn finder_leaves_out(relative: []const u8) bool {
    var parts = std.mem.splitScalar(u8, relative, '/');
    var prev: []const u8 = "";
    while (parts.next()) |part| {
        if (parts.index == null) return false;
        if (finder_skipped_folder(part)) return true;
        if (std.mem.eql(u8, prev, ".ymir") and std.mem.eql(u8, part, "local")) return true;
        prev = part;
    }
    return false;
}

/// A name with a leading dot. A walk leaves such files out, as rg does without `--hidden`; the
/// reference walk does the same (a0301b53d:src/harness/search_walk.odin:24, 319).
fn is_hidden(name: []const u8) bool {
    return name.len > 0 and name[0] == '.';
}

/// The order of grep's files and find's paths: by part, so `a/b` comes before `a-b` (`/` sorts
/// before every other byte), then byte order; as rg --sort path. The reference sorts hits and
/// paths this way (a0301b53d:src/harness/search.odin:420, grep_format, find_format).
fn path_less(_: void, a: []const u8, b: []const u8) bool {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        if (x == y) continue;
        if (x == '/') return true;
        if (y == '/') return false;
        return x < y;
    }
    return a.len < b.len;
}

/// The walk's order: at each level the files in name order, then each folder's files.
fn walk_order(_: void, a: []const u8, b: []const u8) bool {
    var a_rest = a;
    var b_rest = b;
    // Each pass drops one path part.
    for (0..a.len + 1) |_| {
        const a_cut = std.mem.findScalar(u8, a_rest, '/');
        const b_cut = std.mem.findScalar(u8, b_rest, '/');
        const a_part = a_rest[0 .. a_cut orelse a_rest.len];
        const b_part = b_rest[0 .. b_cut orelse b_rest.len];
        if (!std.mem.eql(u8, a_part, b_part) or a_cut == null or b_cut == null) {
            const a_file = a_cut == null;
            const b_file = b_cut == null;
            if (a_file != b_file) return a_file;
            return std.mem.order(u8, a_part, b_part) == .lt;
        }
        a_rest = a_rest[a_cut.? + 1 ..];
        b_rest = b_rest[b_cut.? + 1 ..];
    }
    return false;
}

pub const GREP_CANCELED: Result = .{ .text = "search cancelled", .failed = true };

/// The result of a grep or find that a stop ended.
fn stopped(
    arena: std.mem.Allocator,
    tool: enum { grep, find },
    err: Stop.Error,
) error{OutOfMemory}!Result {
    return switch (err) {
        error.Canceled => switch (tool) {
            .grep => GREP_CANCELED,
            .find => .{ .text = catalog.INTERRUPTED, .failed = true },
        },
        error.Timeout => fail(
            arena,
            "{s} stopped at its {d} s limit: narrow the path or the pattern",
            .{ @tagName(tool), SEARCH_MS_MAX / 1000 },
        ),
    };
}

/// The display prefix of the walk's files: the start's display path and a `/`, or "" at the
/// root.
pub fn walk_prefix(
    arena: std.mem.Allocator,
    context: *const Context,
    start: []const u8,
) error{OutOfMemory}![]const u8 {
    const shown = try display_read(arena, context, start);
    if (std.mem.eql(u8, shown, ".")) return "";
    if (context.library_root) |root| {
        if (std.mem.eql(u8, root, start)) return shown;
    }
    return arena.print("{s}/", .{shown});
}

/// A folder read that fails ends the list: the entries read so far stay.
fn walk_end(err: Io.Dir.Iterator.Error) ?Io.Dir.Entry {
    std.log.debug("files: folder read: {t}", .{err});
    return null;
}

pub fn kind_of_path(io: Io, full: []const u8) ?Io.File.Kind {
    const stat = Io.Dir.cwd().statFile(io, full, .{}) catch return null;
    return stat.kind;
}

pub const OpenCheckError = Io.Dir.OpenError || Io.File.OpenError;

/// Opens a folder or a file that stats and closes it again. The stat of the reference opens the
/// path, so a path that stats but does not open (mode 000) fails as its stat: with the open
/// error. Other kinds (a pipe, a socket) are not opened: an open can block on them.
pub fn open_check(io: Io, full: []const u8, kind: Io.File.Kind) OpenCheckError!void {
    switch (kind) {
        .directory => {
            var dir = try Io.Dir.cwd().openDir(io, full, .{ .iterate = true });
            dir.close(io);
        },
        .file => {
            const file = try Io.Dir.cwd().openFile(io, full, .{});
            file.close(io);
        },
        else => {},
    }
}

/// A search root as grep and find check it before they search: its kind, or the failure that
/// names a root that is not there (with the nearest folder that exists) or, for find, a root
/// that is no folder. A missing root is not a result with no match.
const SearchRoot = union(enum) { kind: Io.File.Kind, failed: Result };

fn search_root(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    comptime directory: bool,
) error{OutOfMemory}!SearchRoot {
    const shown = try display_read(arena, context, full);
    const stat = Io.Dir.cwd().statFile(context.io, full, .{}) catch |err| {
        const near = if (err == error.FileNotFound and context.library_root == null)
            try missing_path.hint(arena, context, full)
        else
            "";
        return .{ .failed = try fail(
            arena,
            "search path \"{s}\": {s}; verify the path before searching{s}",
            .{ shown, missing_path.word(err), near },
        ) };
    };
    open_check(context.io, full, stat.kind) catch |err| return .{ .failed = try fail(
        arena,
        "search path \"{s}\": {s}; verify the path before searching",
        .{ shown, missing_path.word(err) },
    ) };
    if (directory and stat.kind != .directory) return .{ .failed = try fail(
        arena,
        "find path \"{s}\" is not a directory; use its parent directory and a filename pattern",
        .{shown},
    ) };
    return .{ .kind = stat.kind };
}

// grep ---------------------------------------------------------------------------------------

const Matcher = struct {
    literal: ?[]const u8,
    ignore_case: bool,
    program: pike.Program = undefined,
    machine: pike.Machine = undefined,
    unicode: bool = true,
    disabled: bool = false,

    /// Exact case-sensitive single-line literal needle eligible for whole-file pre-scan.
    fn fast_literal(matcher: *const Matcher) ?[]const u8 {
        const needle = matcher.literal orelse return null;
        if (matcher.disabled or matcher.ignore_case or needle.len == 0) return null;
        if (std.mem.findScalar(u8, needle, '\n') != null) return null;
        return needle;
    }

    /// The 0-based byte column of the first match in `line`, or null.
    fn find(matcher: *Matcher, arena: std.mem.Allocator, line: []const u8) ?usize {
        if (matcher.disabled) return null;
        if (matcher.literal) |needle| {
            if (!matcher.ignore_case) return std.mem.find(u8, line, needle);
            return std.ascii.findIgnoreCase(line, needle);
        }
        const run = pike.run(
            arena,
            &matcher.machine,
            &matcher.program,
            line,
            0,
            matcher.unicode,
        ) catch |err| switch (err) {
            // A line over the match budget, or with no memory for it, counts as no match.
            error.OutOfMemory, error.Over => return null,
        };
        if (!run.matched) return null;
        return @intCast(@max(run.saved[0], 0));
    }
};

/// How grep writes its matches. `model`: the rows grouped per file with their roles and
/// enclosing definitions (no expand). `plain`: `path:line:text` lines (expand=none or false, or
/// a context). `definition`: the plain lines with their enclosing definitions (expand=definition
/// or true). `count`: one `path: N` line for each file with a match (count=true).
const GrepForm = enum { model, plain, definition, body, count };

/// The match lines that a grep with a context names the definition of.
const NAV_TAG_HITS: u32 = 50;
/// The files whose tree one grep reads for the rows' definitions; later files get the line
/// finder's guesses, because a parse costs more than the scan.
const TREE_FILES_MAX: u32 = 20;
/// The context lines grep shows on each side of a match at most.
const CONTEXT_MAX: u32 = 1000;
/// A text grep (no expand, no context, not literal) with more than GREP_MAP_AT shown hit lines
/// and a pattern of GREP_MAP_ALTS or more alternatives ("where do these words live") prints a
/// hit map, not the list: per file its hit count, per enclosing definition its name, line
/// range and hit lines, and its first GREP_MAP_FIRST hits. The list goes to a spill file. A
/// one-pattern audit, a literal, list=true, a structured call, a call with no spill file and a
/// map not under 3/4 of the list keep the list.
const GREP_MAP_AT: u32 = 40;
const GREP_MAP_ALTS: u32 = 3;
/// Hit texts a map shows per file.
const GREP_MAP_FIRST: u32 = 3;
/// Minimum candidate files before native fallback grep splits work across pool threads.
const NATIVE_GREP_PARALLEL_MIN: usize = 64;
/// Upper bound on pool threads for parallel native fallback grep.
const NATIVE_GREP_THREADS_MAX: usize = 8;
/// Candidate files claimed per atomic work-stealing batch in parallel native fallback grep.
const NATIVE_GREP_BATCH_SIZE: usize = 4;
/// Scratch arena capacity retained per thread across non-matching files.
const NATIVE_GREP_SCRATCH_RETAIN_MAX: usize = 512 * 1024;

/// Oracle line-by-line scanner: splits `bytes` into up to `LINES_MAX` lines and records the
/// first match column per matching line using `matcher`.
fn scan_lines_matcher(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    bytes: []const u8,
    matcher: *Matcher,
    source: *std.ArrayList([]const u8),
    matches: *std.ArrayList(Match),
) error{OutOfMemory}!void {
    var rest = bytes;
    while (rest.len > 0 and source.items.len < LINES_MAX) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..end];
        rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
        if (matcher.find(arena, line)) |column| {
            try matches.append(scratch, .{
                .index = @intCast(source.items.len),
                .column = @intCast(column),
            });
        }
        try source.append(scratch, line);
    }
}

/// Fast exact case-sensitive single-line literal scanner: skips non-matching files with a
/// whole-buffer `std.mem.find` pre-scan before splitting lines, then jumps across hit offsets.
fn scan_lines_literal(
    scratch: std.mem.Allocator,
    bytes: []const u8,
    needle: []const u8,
    source: *std.ArrayList([]const u8),
    matches: *std.ArrayList(Match),
) error{OutOfMemory}!void {
    assert(needle.len > 0);
    assert(std.mem.findScalar(u8, needle, '\n') == null);
    var next_hit = std.mem.find(u8, bytes, needle) orelse return;
    var line_start: usize = 0;
    while (line_start < bytes.len and source.items.len < LINES_MAX) {
        const end_abs = std.mem.findScalarPos(u8, bytes, line_start, '\n') orelse bytes.len;
        const line = bytes[line_start..end_abs];
        if (next_hit >= line_start and next_hit < end_abs) {
            try matches.append(scratch, .{
                .index = @intCast(source.items.len),
                .column = @intCast(next_hit - line_start),
            });
            next_hit = if (end_abs < bytes.len)
                std.mem.findPos(u8, bytes, end_abs + 1, needle) orelse bytes.len
            else
                bytes.len;
        }
        try source.append(scratch, line);
        line_start = if (end_abs < bytes.len) end_abs + 1 else bytes.len;
    }
}

const NativeScanSlot = struct {
    outcome: Outcome = .skip,

    const Outcome = union(enum) {
        skip,
        matched: Matched,
        read_error: ReadError,
    };

    const Matched = struct {
        file: []const u8,
        file_full: []const u8,
        stamp: ?Stamp,
        bytes: []u8,
        lines: []const []const u8,
        matches: []const Match,
    };

    const ReadError = struct {
        file_full: []const u8,
        cause: LoadError,
    };
};

const NativeStopKind = enum(u8) { none, canceled, timeout };

const NativeScanThread = struct {
    shared: *NativeScanShared,
    kept: std.heap.ArenaAllocator,
};

const GrepLineRange = struct {
    first: u32,
    last: u32,

    fn contains(self: GrepLineRange, line_num: u32) bool {
        return line_num >= self.first and line_num <= self.last;
    }
};

fn parse_grep_line_range(args: Args) error{InvalidLines}!?GrepLineRange {
    const val = args.get("lines") orelse return null;
    if (val == .null) return null;
    if (val != .array) return error.InvalidLines;
    const items = val.array.items;
    if (items.len != 1 and items.len != 2) return error.InvalidLines;
    if (items[0] != .integer) return error.InvalidLines;
    const raw_first = items[0].integer;
    const raw_last = if (items.len == 2) blk: {
        if (items[1] != .integer) return error.InvalidLines;
        break :blk items[1].integer;
    } else raw_first;
    if (raw_first < 1 or raw_last < raw_first or raw_last > std.math.maxInt(u32)) {
        return error.InvalidLines;
    }
    return .{
        .first = @intCast(raw_first),
        .last = @intCast(raw_last),
    };
}

fn filter_matches_by_line_range(matches: *std.ArrayList(Match), range: GrepLineRange) void {
    var write_idx: usize = 0;
    for (matches.items) |m| {
        const line_num: u32 = m.index + 1;
        if (range.contains(line_num)) {
            matches.items[write_idx] = m;
            write_idx += 1;
        }
    }
    matches.items.len = write_idx;
}

const NativeScanShared = struct {
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
    candidates: []const []const u8,
    template_matcher: *const Matcher,
    line_range: ?GrepLineRange = null,
    stop: Stop,
    slots: []NativeScanSlot,
    next_index: std.atomic.Value(usize) = .init(0),
    min_error_index: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    oom: std.atomic.Value(bool) = .init(false),
    stop_kind: std.atomic.Value(u8) = .init(@backingInt(NativeStopKind.none)),
    fn record_stop(shared: *NativeScanShared, err: error{ Canceled, Timeout }) void {
        const value: u8 = @backingInt(switch (err) {
            error.Canceled => NativeStopKind.canceled,
            error.Timeout => NativeStopKind.timeout,
        });
        _ = shared.stop_kind.cmpxchgStrong(
            @backingInt(NativeStopKind.none),
            value,
            .release,
            .monotonic,
        );
    }

    fn stopped_now(shared: *const NativeScanShared) bool {
        return shared.oom.load(.acquire) or
            shared.stop_kind.load(.acquire) != @backingInt(NativeStopKind.none);
    }

    fn run(slot: *NativeScanThread) void {
        const shared = slot.shared;
        var file_scratch: std.heap.ArenaAllocator = .init(shared.arena);
        defer file_scratch.deinit();

        var local_matcher: Matcher = .{
            .literal = shared.template_matcher.literal,
            .ignore_case = shared.template_matcher.ignore_case,
            .program = shared.template_matcher.program,
            .unicode = shared.template_matcher.unicode,
            .disabled = shared.template_matcher.disabled,
        };
        if (local_matcher.literal == null and !local_matcher.disabled) {
            local_matcher.machine = pike.Machine.init(
                slot.kept.allocator(),
                &local_matcher.program,
                REGEX_BYTES_MAX,
            ) catch {
                shared.oom.store(true, .release);
                return;
            };
        }
        const literal_needle = local_matcher.fast_literal();

        while (!shared.stopped_now()) {
            const start = shared.next_index.fetchAdd(NATIVE_GREP_BATCH_SIZE, .monotonic);
            if (start >= shared.candidates.len) break;
            if (start >= shared.min_error_index.load(.acquire)) break;
            const end = @min(start + NATIVE_GREP_BATCH_SIZE, shared.candidates.len);
            for (start..end) |index| {
                if (shared.stopped_now()) return;
                if (index >= shared.min_error_index.load(.acquire)) return;
                shared.stop.check() catch |err| {
                    shared.record_stop(err);
                    return;
                };
                _ = file_scratch.reset(.{ .retain_with_limit = NATIVE_GREP_SCRATCH_RETAIN_MAX });
                const scratch = file_scratch.allocator();
                const file = shared.candidates[index];
                const file_full = std.fs.path.join(scratch, &.{ shared.full, file }) catch {
                    shared.oom.store(true, .release);
                    return;
                };
                var stamp: ?Stamp = null;
                const loaded: SearchOpenError![]u8 = blk: {
                    const opened = open_search(
                        scratch,
                        shared.context,
                        file_full,
                    ) catch |e| break :blk e;
                    defer opened.close(shared.context.io);
                    break :blk load_opened(
                        scratch,
                        shared.context,
                        file_full,
                        opened,
                        GREP_FILE_BYTES_MAX,
                        &stamp,
                        null,
                    );
                };
                const data = loaded catch |err| switch (err) {
                    error.WrongObject, error.FileNotFound => continue,
                    error.StreamTooLong, error.FileTooBig => continue,
                    error.OutOfMemory => {
                        shared.oom.store(true, .release);
                        return;
                    },
                    else => |cause| {
                        if (shared.context.library_root != null or
                            is_link(shared.context.io, file_full)) continue;
                        const kept_full = slot.kept.allocator().dupe(u8, file_full) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                        shared.slots[index] = .{ .outcome = .{ .read_error = .{
                            .file_full = kept_full,
                            .cause = cause,
                        } } };
                        _ = shared.min_error_index.fetchMin(index, .release);
                        return;
                    },
                };
                if (data.len > GREP_FILE_BYTES_MAX) continue;
                if (has_nul(data)) continue;

                var source: std.ArrayList([]const u8) = .empty;
                var matches: std.ArrayList(Match) = .empty;
                if (literal_needle) |needle| {
                    scan_lines_literal(scratch, data, needle, &source, &matches) catch {
                        shared.oom.store(true, .release);
                        return;
                    };
                } else {
                    scan_lines_matcher(
                        slot.kept.allocator(),
                        scratch,
                        data,
                        &local_matcher,
                        &source,
                        &matches,
                    ) catch {
                        shared.oom.store(true, .release);
                        return;
                    };
                }
                if (shared.line_range) |range| {
                    filter_matches_by_line_range(&matches, range);
                }
                if (matches.items.len == 0) continue;

                const kept = slot.kept.allocator();
                const kept_full = kept.dupe(u8, file_full) catch {
                    shared.oom.store(true, .release);
                    return;
                };
                const kept_bytes = kept.dupe(u8, data) catch {
                    shared.oom.store(true, .release);
                    return;
                };
                const kept_lines = kept.alloc([]const u8, source.items.len) catch {
                    shared.oom.store(true, .release);
                    return;
                };
                const data_base = @intFromPtr(data.ptr);
                for (source.items, kept_lines) |line, *dst| {
                    const off = @intFromPtr(line.ptr) - data_base;
                    dst.* = kept_bytes[off .. off + line.len];
                }
                const kept_matches = kept.dupe(Match, matches.items) catch {
                    shared.oom.store(true, .release);
                    return;
                };
                shared.slots[index] = .{ .outcome = .{ .matched = .{
                    .file = file,
                    .file_full = kept_full,
                    .stamp = stamp,
                    .bytes = kept_bytes,
                    .lines = kept_lines,
                    .matches = kept_matches,
                } } };
            }
        }
    }
};

/// Bytes of a hit text the map shows.
const GREP_MAP_TEXT: usize = 160;
const NO_MATCHES = "No matches";
const LITERAL_HINT = "literal=true searched these characters as text (| ( * \\ are not regex " ++
    "here): drop literal for a regex.";

/// One line of the plain forms: `path:line:text` for a match, `path-line-text` for context.
const PlainLine = struct {
    path: []const u8,
    line: u32,
    context: bool,
    /// A `--` line goes before it: it does not follow the line before.
    separated: bool,
    text: []const u8,
    /// Written after the text: `  [in Name first-last...]`.
    suffix: []const u8,
};

/// One match as the structured result gives it.
const GrepItem = struct {
    path: []const u8,
    line: u32,
    col: u32,
    text: []const u8,
    symbol: ?[]const u8 = null,
    kind: ?HitKind = null,
    last: ?u32 = null,
    def: ?read_defs.Enclosing = null,
};

const HitKind = enum {
    definition,
    call,
    use,
    comment,
    string,
    @"test",

    fn of(role: hit_role.Role) HitKind {
        return switch (role) {
            .def => .definition,
            .ref => .use,
            .call => .call,
            .comment => .comment,
            .string => .string,
            .@"test" => .@"test",
        };
    }
};

/// A matched line of one file: its index (from 0) and the byte column of the match.
const Match = struct { index: u32, column: u32 };

/// One searched file with matches.
const GrepFile = struct {
    stamp: ?Stamp,
    full: []const u8,
    shown: []const u8,
    data: []const u8,
    lines: []const []const u8,
    matches: []const Match,
    records: ?[]const Record = null,
    source_lines: []const []const u8 = &.{},
    /// A grammar reads the file.
    grammar: bool,
};

/// What one grep gathers over its files.
const GrepRun = struct {
    arena: std.mem.Allocator,
    finder: Finder,
    /// The line finder, for the files past `TREE_FILES_MAX`.
    guesses: Finder,
    form: GrepForm,
    /// The plain lines with a context name their definitions (no expand).
    nav: bool,
    context_lines: u32,
    limit: u32,
    /// The model rows show the match column.
    column: bool = false,
    rows: std.ArrayList(model_text.Hit) = .empty,
    /// The count form: every file with a match, in the file order.
    counts: std.ArrayList(model_text.FileCount) = .empty,
    plain: std.ArrayList(PlainLine) = .empty,
    items: std.ArrayList(GrepItem) = .empty,
    bodies: ?read_defs.GrepBodies = null,
    auto_bodies: ?read_defs.GrepBodies = null,
    auto_targets: model_text.BodyTargets = .{},
    structured: bool,
    /// expand: the shown matches outside every definition, as "path:line:text".
    outside: std.ArrayList([]const u8) = .empty,
    outside_count: u32 = 0,
    /// expand: the files with a match whose references refs cannot read (read_defs.refs_skip).
    unparsed: std.ArrayList([]const u8) = .empty,
    refs: std.ArrayList(GrepItem) = .empty,
    refs_files: u32 = 0,
    refs_partial: bool = false,
    total: u64 = 0,
    files: u64 = 0,
    /// The plain lines: matches and their context, shown or not.
    line_total: u64 = 0,
    trees: u32 = 0,
    named: u32 = 0,
    /// The match lines with a context not named after `NAV_TAG_HITS` or `TREE_FILES_MAX`.
    left: u32 = 0,
    /// The shown match lines in files that a grammar reads.
    code_hits: u32 = 0,
    /// The call may print a hit map: `map_hits` gathers the shown hits.
    map: bool = false,
    map_hits: std.ArrayList(MapHit) = .empty,

    /// A shown hit for the map, with its innermost definition (the doc lines not counted).
    fn add_map_hit(
        run: *GrepRun,
        path: []const u8,
        line: u32,
        text: []const u8,
        entries: []const read_defs.Entry,
    ) error{OutOfMemory}!void {
        assert(run.map);
        const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
        const shown = if (trimmed.len > GREP_MAP_TEXT)
            try std.mem.concat(run.arena, u8, &.{ utf8_prefix(trimmed, GREP_MAP_TEXT), "…" })
        else
            try run.arena.dupe(u8, trimmed);
        var hit: MapHit = .{ .path = path, .line = line, .text = shown };
        if (read_defs.innermost(entries, line, false)) |entry| {
            hit.name = try run.arena.dupe(u8, entry.name);
            hit.first = entry.first;
            hit.last = entry.last;
        }
        try run.map_hits.append(run.arena, hit);
    }

    /// The definitions of `file`: from its tree while the budget lasts, else guessed from lines.
    fn defs_of(
        run: *GrepRun,
        scratch: std.mem.Allocator,
        file: GrepFile,
    ) error{OutOfMemory}!?read_defs.FileDefs {
        const use_tree = file.grammar and run.trees < TREE_FILES_MAX;
        if (file.grammar and use_tree) run.trees += 1;
        return read_defs.file_defs_stamped(
            scratch,
            if (use_tree) run.finder else run.guesses,
            file.full,
            file.data,
            file.stamp,
        );
    }

    /// The model rows of `file`'s matches, each with its role and enclosing definition.
    fn add_rows(run: *GrepRun, scratch: std.mem.Allocator, file: GrepFile) error{OutOfMemory}!void {
        var defs: ?read_defs.FileDefs = null;
        var picks: std.ArrayList(read_defs.Entry) = .empty;
        for (file.matches, 0..) |match, index| {
            if (run.rows.items.len >= run.limit) return;
            if (index == 0) defs = try run.defs_of(scratch, file);
            const line = if (file.records) |records| records[match.index].line else match.index + 1;
            const text = std.mem.trimEnd(u8, file.lines[match.index], "\r");
            const entries: []const read_defs.Entry = if (defs) |found| found.entries else &.{};
            const owner = read_defs.innermost(entries, line, false);
            const enclosing = if (owner) |entry|
                entry.name
            else
                "";
            const shown_text = try hit_text(run.arena, text);
            const role = hit_role.of(file.shown, text, match.column, entries, enclosing, line);
            const symbol = try run.arena.dupe(u8, enclosing);
            try run.rows.append(run.arena, .{
                .path = file.shown,
                .line = line,
                .text = shown_text,
                .role = role,
                .enclosing = symbol,
                .col = if (run.column) match.column + 1 else null,
                .tag = model_text.line_tag(text),
            });
            try run.items.append(run.arena, .{
                .path = file.shown,
                .line = line,
                .col = match.column + 1,
                .text = shown_text,
                .symbol = if (symbol.len > 0) symbol else null,
                .last = if (owner) |entry| entry.last else null,
                .kind = .of(role),
            });
            if (file.grammar) run.code_hits += 1;
            if (run.map) try run.add_map_hit(file.shown, line, text, entries);
            if (run.auto_bodies != null) {
                if (run.auto_targets.add(file.shown, symbol)) {
                    if (owner) |entry| try read_defs.keep_grep_body(scratch, &picks, entry);
                }
            }
        }
        if (run.auto_bodies) |*bodies| {
            if (!run.auto_targets.rejected and picks.items.len > 0) {
                if (file.source_lines.len == 0) {
                    run.auto_targets.rejected = true;
                } else {
                    try bodies.add(
                        run.arena,
                        scratch,
                        file.shown,
                        file.source_lines,
                        picks.items,
                        false,
                    );
                }
            }
        }
    }

    /// The plain lines of `file`: each match with `context_lines` around it, a `--` between the
    /// groups when there is a context.
    fn add_lines(
        run: *GrepRun,
        scratch: std.mem.Allocator,
        file: GrepFile,
    ) error{OutOfMemory}!void {
        const matched = try scratch.alloc(bool, file.lines.len);
        @memset(matched, false);
        for (file.matches) |match| matched[match.index] = true;
        var defs: ?read_defs.FileDefs = null;
        var defs_read = false;
        var picks: std.ArrayList(read_defs.Entry) = .empty;
        var next: usize = 0;
        for (file.matches) |match| {
            // rg already selected the context. Its rows need no second window.
            const low = match.index -| run.context_lines;
            const start = if (file.records != null) next else @max(next, low);
            const high = @as(usize, match.index) + run.context_lines + 1;
            const end = if (file.records != null) file.lines.len else @min(file.lines.len, high);
            for (start..end) |index| {
                run.line_total += 1;
                if (run.plain.items.len >= run.limit) continue;
                const ordinal: u32 = @intCast(index + 1);
                const line = if (file.records) |records| records[index].line else ordinal;
                const context = !matched[index];
                var suffix: []const u8 = "";
                var definition: ?read_defs.Enclosing = null;
                if (!context and run.form == .definition) {
                    if (!defs_read) {
                        defs_read = true;
                        defs = try run.defs_of(scratch, file);
                    }
                    if (defs) |found| {
                        if (try read_defs.enclosing(run.arena, found, line)) |expanded| {
                            suffix = expanded.suffix;
                            definition = expanded.def;
                        }
                    }
                } else if (!context and run.nav and file.grammar) {
                    if (run.named == NAV_TAG_HITS or (!defs_read and run.trees == TREE_FILES_MAX)) {
                        run.left += 1;
                    } else {
                        if (!defs_read) {
                            defs_read = true;
                            run.trees += 1;
                            defs = try read_defs.file_defs_stamped(
                                scratch,
                                run.finder,
                                file.full,
                                file.data,
                                file.stamp,
                            );
                        }
                        if (defs) |found|
                            suffix = (try read_defs.nav_tag(run.arena, found, line)) orelse "";
                        run.named += 1;
                    }
                }
                const previous: ?PlainLine = if (run.plain.items.len > 0)
                    run.plain.items[run.plain.items.len - 1]
                else
                    null;
                const separated = if (previous) |last| run.context_lines > 0 and
                    (!std.mem.eql(u8, last.path, file.shown) or line > last.line + 1) else false;
                const text = try hit_text(run.arena, file.lines[index]);
                try run.plain.append(run.arena, .{
                    .path = file.shown,
                    .line = line,
                    .context = context,
                    .separated = separated,
                    .text = text,
                    .suffix = suffix,
                });
                if (context) continue;
                if (run.map) {
                    if (!defs_read) {
                        defs_read = true;
                        defs = try run.defs_of(scratch, file);
                    }
                    const entries: []const read_defs.Entry =
                        if (defs) |found| found.entries else &.{};
                    try run.add_map_hit(file.shown, line, file.lines[index], entries);
                }
                if (run.form == .body) {
                    if (!defs_read) {
                        defs_read = true;
                        if (file.data.len <= read_defs.REFS_FILE_BYTES_MAX) {
                            defs = try read_defs.file_defs_stamped(
                                scratch,
                                run.finder,
                                file.full,
                                file.data,
                                file.stamp,
                            );
                        }
                    }
                    if (defs) |found| {
                        if (read_defs.innermost(found.entries, line, true)) |entry| {
                            try read_defs.keep_grep_body(scratch, &picks, entry);
                            continue;
                        }
                    }
                    try run.add_outside(file.shown, line, text);
                    continue;
                }
                if (file.grammar) run.code_hits += 1;
                if (run.form == .definition and definition == null) {
                    try run.add_outside(file.shown, line, text);
                    continue;
                }
                if (!defs_read and run.structured) {
                    defs_read = true;
                    defs = try run.defs_of(scratch, file);
                }
                const column = matched_column(file.matches, index);
                const entries: []const read_defs.Entry = if (defs) |found| found.entries else &.{};
                const owner = read_defs.innermost(entries, line, false);
                const symbol = if (owner) |entry|
                    try run.arena.dupe(u8, entry.name)
                else
                    null;
                const role = hit_role.of(file.shown, text, column, entries, symbol orelse "", line);
                try run.items.append(run.arena, .{
                    .path = file.shown,
                    .line = line,
                    .col = column + 1,
                    .text = text,
                    .symbol = symbol,
                    .last = if (owner) |entry| entry.last else null,
                    .kind = .of(role),
                    .def = definition,
                });
            }
            next = end;
        }
        if (run.bodies) |*bodies| {
            try bodies.add(
                run.arena,
                scratch,
                file.shown,
                file.source_lines,
                picks.items,
                run.structured,
            );
        }
    }

    fn add_outside(run: *GrepRun, path: []const u8, line: u32, text: []const u8) error{OutOfMemory}!void {
        run.outside_count += 1;
        if (run.outside.items.len < GREP_OUTSIDE_MAX) try run.outside.append(
            run.arena,
            try run.arena.print("{s}:{d}:{s}", .{ path, line, text }),
        );
    }
};

/// A shown hit of a grep that may print a hit map. `name` "": outside every definition.
const MapHit = struct {
    path: []const u8,
    line: u32,
    name: []const u8 = "",
    first: u32 = 0,
    last: u32 = 0,
    /// The line without its outer blanks, cut at GREP_MAP_TEXT bytes with a last "…".
    text: []const u8,
};

pub const REFS_FILES_MAX: u32 = 200;
const REF_TEXT_BYTES_MAX: usize = 160;

/// The internal refs helper supplies its escaped word pattern, not an arbitrary regex.
fn refs_name(arena: std.mem.Allocator, pattern: []const u8) error{OutOfMemory}![]const u8 {
    if (pattern.len <= 4 or !std.mem.startsWith(u8, pattern, "\\b") or
        !std.mem.endsWith(u8, pattern, "\\b")) return "";
    const word = pattern[2 .. pattern.len - 2];
    if (std.mem.findScalar(u8, word, '\\') == null) return word;
    return std.mem.replaceOwned(u8, arena, word, "\\$", "$");
}

fn refs_line_text(line: []const u8) []const u8 {
    if (line.len <= REF_TEXT_BYTES_MAX) return line;
    var end = REF_TEXT_BYTES_MAX;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

fn add_named_refs(
    run: *GrepRun,
    scratch: std.mem.Allocator,
    file: GrepFile,
    name: []const u8,
    available: bool,
) error{OutOfMemory}!void {
    if (run.files > REFS_FILES_MAX) {
        run.refs_partial = true;
        return;
    }
    const scanned = if (available and !has_nul(file.data))
        try TreeFinder.named_refs(run.finder, scratch, file.full, file.data, name)
    else
        null;
    const found = scanned orelse {
        try run.unparsed.append(run.arena, file.shown);
        return;
    };
    run.refs_files += 1;
    run.refs_partial = run.refs_partial or found.partial;
    if (found.rows.len == 0) return;
    const defs = try read_defs.file_defs_stamped(
        scratch,
        run.finder,
        file.full,
        file.data,
        file.stamp,
    );
    const entries = if (defs) |value| value.entries else &.{};
    for (found.rows) |row| {
        const start = row.byte - (row.col - 1);
        const end = std.mem.findScalarPos(u8, file.data, row.byte, '\n') orelse file.data.len;
        const line = std.mem.trim(u8, file.data[start..end], " \t\r\n\x0b\x0c");
        const owner = read_defs.innermost(entries, row.line, false);
        try run.refs.append(run.arena, .{
            .path = file.shown,
            .line = row.line,
            .col = row.col,
            .text = try run.arena.dupe(u8, refs_line_text(line)),

            .symbol = if (owner) |entry|
                if (row.kind == .definition and entry.first == row.line)
                    null
                else
                    try run.arena.dupe(u8, entry.name)
            else
                null,
            .kind = switch (row.kind) {
                .definition => .definition,
                .call => .call,
                .use => .use,
            },
        });
    }
}

/// The top-level alternatives of a regex: the `|` outside `[]`, `()` and escapes, plus one.
fn grep_alternatives(pattern: []const u8) u32 {
    var count: u32 = 1;
    var depth: u32 = 0;
    var class = false;
    var index: usize = 0;
    while (index < pattern.len) : (index += 1) {
        const byte = pattern[index];
        if (byte == '\\') {
            index += 1;
        } else if (class) {
            if (byte == ']') class = false;
        } else switch (byte) {
            '[' => class = true,
            '(' => depth += 1,
            ')' => depth -|= 1,
            '|' => if (depth == 0) {
                count += 1;
            },
            else => {},
        }
    }
    return count;
}

/// The hit map of `hits` instead of the list `list`, which goes next to the call's spill file
/// `spill_file` (`<spill_file without .txt>-hits.txt`); null when the call keeps its list:
/// GREP_MAP_AT hits or fewer, no spill file, a map not under 3/4 of the list, or a list that
/// could not be written. `total`: all hit lines, shown or not.
fn hit_map(
    arena: std.mem.Allocator,
    spill: *Spill,
    spill_file: []const u8,
    hits: []const MapHit,
    total: u64,
    list: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (hits.len <= GREP_MAP_AT or spill_file.len == 0) return null;
    const stem = if (std.mem.endsWith(u8, spill_file, ".txt"))
        spill_file[0 .. spill_file.len - ".txt".len]
    else
        spill_file;
    const hits_file = try arena.print("{s}-hits.txt", .{stem});
    var files: u32 = 0;
    for (hits, 0..) |hit, index| {
        if (index == 0 or !std.mem.eql(u8, hits[index - 1].path, hit.path)) files += 1;
    }
    var out: Io.Writer.Allocating = .init(arena);
    write_hit_map(&out.writer, hits, total, files, hits_file) catch return error.OutOfMemory;
    const map = out.written();
    if (map.len * 4 >= list.len * 3) return null;
    if (!try spill.write_at(arena, hits_file, list)) return null;
    return map;
}

fn write_hit_map(
    w: *Io.Writer,
    hits: []const MapHit,
    total: u64,
    files: u32,
    hits_file: []const u8,
) Io.Writer.Error!void {
    try w.writeAll("[hit map: ");
    if (total > hits.len) {
        try w.print("the first {d} of {d} hit lines (limit) in {d} files", .{
            hits.len,
            total,
            files,
        });
    } else try w.print("{d} hit lines in {d} files", .{ hits.len, files });
    try w.print(", more than {d}: per file its hits, each enclosing definition with its lines " ++
        "and hit lines, the first {d} hits. Every hit line: {s} (read or grep it), or narrow " ++
        "the pattern or path]\n", .{ GREP_MAP_AT, GREP_MAP_FIRST, hits_file });
    var start: usize = 0;
    while (start < hits.len) {
        var end = start + 1;
        while (end < hits.len and std.mem.eql(u8, hits[end].path, hits[start].path)) end += 1;
        const group = hits[start..end];
        try w.print("{s}: {d} hit{s}\n", .{
            group[0].path,
            group.len,
            if (group.len == 1) "" else "s",
        });
        // Each definition once, in the order of its first hit, with all its hit lines.
        for (group, 0..) |hit, index| {
            const seen = for (group[0..index]) |before| {
                if (same_definition(before, hit)) break true;
            } else false;
            if (seen) continue;
            if (hit.name.len == 0) {
                try w.writeAll("  (no definition):");
            } else try w.print("  {s} {d}-{d}:", .{ hit.name, hit.first, hit.last });
            for (group[index..]) |other| {
                if (same_definition(other, hit)) try w.print(" {d}", .{other.line});
            }
            try w.writeByte('\n');
        }
        for (group[0..@min(group.len, GREP_MAP_FIRST)]) |hit| {
            try w.print("  {d}: {s}\n", .{ hit.line, hit.text });
        }
        start = end;
    }
}

fn same_definition(a: MapHit, b: MapHit) bool {
    return a.first == b.first and std.mem.eql(u8, a.name, b.name);
}

/// The byte column of the match on line `index` (from 0).
fn matched_column(matches: []const Match, index: usize) u32 {
    for (matches) |match| {
        if (match.index == index) return match.column;
    }
    return 0;
}

/// A hit's text: without its line end, cut at `HIT_BYTES_MAX` with a last "…".
fn hit_text(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    const text = std.mem.trimEnd(u8, line, "\r");
    if (text.len <= HIT_BYTES_MAX) return arena.dupe(u8, text);
    return std.mem.concat(arena, u8, &.{ utf8_prefix(text, HIT_BYTES_MAX), "…" });
}

/// A pattern that searches text, not a name: it holds a byte outside names and no regex syntax.
fn text_search(pattern: []const u8, literal: bool) bool {
    if (!literal and std.mem.findAny(u8, pattern, "\\^$.|?*+()[]{}") != null) return false;
    for (pattern) |byte| {
        if (!(byte == '_' or std.ascii.isAlphanumeric(byte) or byte >= 0x80)) return true;
    }
    return false;
}

/// `hint: codemode grep{pattern="...", regex=false}: the definitions that hold it`.
fn where_hint(w: *Io.Writer, pattern: []const u8) Io.Writer.Error!void {
    try w.writeAll("hint: codemode grep{pattern=");
    try model_text.key(w, pattern);
    try w.writeAll(", regex=false}: the definitions that hold it\n");
}

/// The plain lines; when cut, the cut is said first and last, so a reader of either end sees it.
fn write_plain(w: *Io.Writer, run: *const GrepRun, one: bool) Io.Writer.Error!void {
    const shown = run.plain.items.len;
    try write_grep_cut_head(w, shown, run.line_total);
    for (run.plain.items) |line| {
        if (line.separated) try w.writeAll("--\n");
        const mark: u8 = if (line.context) '-' else ':';
        if (!one) try w.print("{s}{c}", .{ line.path, mark });
        try w.print("{d}{c}{s}{s}\n", .{ line.line, mark, line.text, line.suffix });
    }
    try write_grep_cut(w, run, shown, run.line_total);
}

fn write_grep_cut_head(w: *Io.Writer, shown: usize, total: u64) Io.Writer.Error!void {
    if (total > shown) try w.print(
        "[cut: {d} of {d} lines shown; the last line says more]\n",
        .{ shown, total },
    );
}

fn write_grep_cut(
    w: *Io.Writer,
    run: *const GrepRun,
    shown: usize,
    total: u64,
) Io.Writer.Error!void {
    if (total > shown) try w.print(
        "[{d} more lines: {d} of {d} lines shown ({d} matching lines in {d} files); narrow the " ++
            "pattern or the path, or raise limit]\n",
        .{ total - shown, shown, total, run.total, run.files },
    );
}

const ScriptGrep = struct { items: []const GrepItem, limit_cut: bool };

/// A script's structured grep reads the plain list up to the script text cap. Only the list's
/// own limit notice sets `truncated`; the separate script cut marker does not.
fn script_grep(run: *const GrepRun, one: bool) error{OutOfMemory}!ScriptGrep {
    const items = run.items.items;
    const rows = run.rows.items;
    assert(items.len == rows.len);
    assert(rows.len <= run.limit);
    var plain: Io.Writer.Allocating = .init(run.arena);
    defer plain.deinit();
    const w = &plain.writer;
    write_grep_cut_head(w, rows.len, run.total) catch return error.OutOfMemory;
    const header_lines: usize = @intFromBool(run.total > rows.len);
    for (rows) |row| {
        if (!one) w.print("{s}:", .{row.path}) catch return error.OutOfMemory;
        w.print("{d}:{s}\n", .{ row.line, row.text }) catch return error.OutOfMemory;
    }
    const footer = plain.written().len;
    write_grep_cut(w, run, rows.len, run.total) catch return error.OutOfMemory;
    const text = plain.written();
    const cut = try cap.script_cut(run.arena, text, .of_text(text), "") orelse
        return .{ .items = items, .limit_cut = run.total > rows.len };
    const kept_lines = std.mem.count(u8, cut.kept, "\n");
    const count = @min(items.len, kept_lines -| header_lines);
    const limit_cut = if (footer < cut.kept.len)
        std.mem.find(u8, cut.kept[footer..], " more lines") != null
    else
        false;
    return .{ .items = items[0..count], .limit_cut = limit_cut };
}

fn write_grep_bodies(w: *Io.Writer, run: *const GrepRun) Io.Writer.Error!void {
    try run.bodies.?.write(w);
    const shown = run.plain.items.len;
    if (run.outside_count == 0 and run.line_total <= shown) return;
    if (run.bodies.?.shown > 0) try w.writeByte('\n');
    if (run.outside_count > 0) {
        try w.print("[{d} matches outside every definition]\n", .{run.outside_count});
        for (run.outside.items) |line| try w.print("{s}\n", .{line});
        if (run.outside_count > run.outside.items.len) {
            try w.print("[{d} more]\n", .{run.outside_count - run.outside.items.len});
        }
    }
    try write_grep_cut(w, run, shown, run.line_total);
}

const LUA_ESCAPE_NOTE = "; %( %. %[ are Lua pattern escapes: the search takes a regex, as " ++
    "\\( \\. \\[";

/// The note for a pattern with a Lua pattern escape (%( %. ...), which a regex reads as a %
/// before a bare ( . or [.
fn lua_escape_note(pattern: []const u8) []const u8 {
    if (pattern.len < 2) return "";
    for (pattern[0 .. pattern.len - 1], pattern[1..]) |c, next| {
        if (c == '%' and std.mem.findScalar(u8, "().[]{}*+?-^$", next) != null) {
            return LUA_ESCAPE_NOTE;
        }
    }
    return "";
}

/// text in double quotes with escapes: \" and \\; \a \b \e \f \n \r \t \v; \xHH for another
/// ASCII control and for a byte that starts no UTF-8 sequence; \uHHHH or \UHHHHHHHH for a code
/// point that is not printable.
fn quote_escaped(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    var i: usize = 0;
    while (i < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const code_point: ?u21 = if (width == 0 or i + width > text.len)
            null
        else
            std.unicode.utf8Decode(text[i..][0..width]) catch null;
        const c = code_point orelse {
            try out.print(arena, "\\x{x:0>2}", .{text[i]});
            i += 1;
            continue;
        };
        i += width;
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            0x07 => try out.appendSlice(arena, "\\a"),
            0x08 => try out.appendSlice(arena, "\\b"),
            0x1B => try out.appendSlice(arena, "\\e"),
            0x0C => try out.appendSlice(arena, "\\f"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0x0B => try out.appendSlice(arena, "\\v"),
            else => if (unicode_print.is_print(c)) {
                try out.appendSlice(arena, text[i - width .. i]);
            } else if (c <= 0x7F) {
                try out.print(arena, "\\x{x:0>2}", .{c});
            } else if (c <= 0xFFFF) {
                try out.print(arena, "\\u{x:0>4}", .{c});
            } else {
                try out.print(arena, "\\U{x:0>8}", .{c});
            },
        }
    }
    try out.append(arena, '"');
    return out.items;
}

/// The failure text of a pattern grep_syntax refuses.
fn refusal_text(
    arena: std.mem.Allocator,
    pattern: []const u8,
    refusal: grep_syntax.Refusal,
) error{OutOfMemory}![]const u8 {
    const bytes = pattern[refusal.start..refusal.end];
    const why = switch (refusal.kind) {
        .nul => return "search failed: pattern contains \"\\0\" but it is impossible to match",
        .escape_invalid,
        .word_boundary_brace,
        .escape_unknown,
        .class_posix_unknown,
        .class_escape,
        => bytes,
        .class_unclosed => "an unclosed [",
        .class_range_invalid => try arena.print("an invalid range {s}", .{bytes}),
        .paren_unmatched => "an unmatched )",
        .repetition_invalid => try arena.print(
            "an invalid repetition at {s} (a literal {{ is written \\{{)",
            .{try quote_escaped(arena, bytes)},
        ),
        .class_nested => "a class in a class",
        .class_range_from_class => "a range from a class",
        .class_set_operation => "a class set operation (&&, -- or ~~)",
        .group_kind => try arena.print(
            "{s} (a flag or group kind; only (?: and a leading (?i) are known)",
            .{bytes},
        ),
        .too_many => "too many classes and escapes",
        .zero_count_repeated => "a {0} count on a repetition",
    };
    const quoted = try quote_escaped(arena, pattern);
    if (refusal.kind.invalid()) {
        return arena.print(
            "search failed: regex parse error in {s}: {s}{s}",
            .{ quoted, why, lua_escape_note(pattern) },
        );
    }
    return arena.print(
        "search failed: unsupported regex syntax in {s}: {s}; rewrite the pattern without it",
        .{ quoted, why },
    );
}

/// The failure text of a pattern pike does not compile. A refusal that comes after the parse
/// (a {0} count, NUL) comes before the compile limit. Pike refuses every {0} count, which grep
/// takes: with a repeated {0} count, its refusal comes first.
fn compile_failure_text(
    arena: std.mem.Allocator,
    pattern: []const u8,
    reason: pike.Reason,
    refusal: ?grep_syntax.Refusal,
) error{OutOfMemory}![]const u8 {
    if (refusal) |refused| {
        assert(refused.kind.after_parse());
        const first = reason == .too_big or
            (refused.kind == .zero_count_repeated and reason == .invalid_repetition);
        if (first) return refusal_text(arena, pattern, refused);
    }
    const quoted = try quote_escaped(arena, pattern);
    const why = switch (reason) {
        .too_big => return arena.print(
            "search failed: regex parse error in {s}: the pattern is too large",
            .{quoted},
        ),
        .expected_token => "a token is missing (an unclosed group?)",
        .invalid_repetition => "invalid repetition",
        .invalid_token => "a token in the wrong place (a repetition with nothing before it?)",
        .invalid_unicode => "invalid UTF-8",
        .too_many_capture_groups => "too many groups",
        .backreference => "backreferences (\\1..\\9) are not supported",
        .unexpected_eof => "unexpected end (an unclosed [, ( or {, or a trailing \\?)",
    };
    return arena.print(
        "search failed: regex parse error in {s}: {s}{s}",
        .{ quoted, why, lua_escape_note(pattern) },
    );
}

fn search_details(
    arena: std.mem.Allocator,
    used: Searcher.Backend,
    wanted: Searcher.Backend,
) error{OutOfMemory}![]const u8 {
    const names = std.enums.EnumArray(Searcher.Backend, []const u8).init(.{
        .fff = "fff",
        .rg = "rg",
        .builtin = Searcher.ENV_WALK,
    });
    if (used == wanted) return json(arena, .{ .search = names.get(used) });
    return json(arena, .{ .search = names.get(used), .wanted = names.get(wanted) });
}

const Record = struct { line: u32, value: []const u8, matched: bool };
const LineHits = std.ArrayList(Record);
const PathHits = std.hash_map.String(LineHits);
const GrepRoute = union(enum) {
    walk,
    fff: Searcher.Found,
    rg: PathHits,
    failure: struct { backend: Searcher.Backend, text: []const u8 },
};

// An index cannot enforce the read floor before searching. For a scoped directory, enumerate
// once with the same admission check as the walk. rg receives only the retained file names.
fn scoped_rg(
    arena: std.mem.Allocator,
    context: *const Context,
    searcher: *Searcher,
    full: []const u8,
    pattern: []const u8,
    request: ?Searcher.GrepRequest,
    stop: Stop,
    answering: *Searcher.Backend,
) Searcher.Error!?Searcher.Output {
    if (searcher.rg == null) return null;
    answering.* = .builtin;
    const override = override_of(pattern, if (request == null) .find else .grep);
    const walked = try walk_until(arena, context.io, context.root, full, stop, context, override);
    if (walked.unlisted) |failure| {
        const note = try unlisted_failure(arena, failure);
        return .{ .failure = note.text };
    }
    // Let the walk format its normal incomplete result at the file limit.
    if (walked.truncated) return null;
    var allowed: std.ArrayList([]const u8) = .empty;
    for (walked.files.items) |file| {
        try stop.check();
        if (pattern.len == 0 or glob_keeps(pattern, file)) try allowed.append(arena, file);
    }
    answering.* = .rg;
    return searcher.rg_admitted(arena, full, allowed.items, if (request) |g|
        .{ .grep = g }
    else
        .{ .find = pattern }, stop);
}

fn grep_route(
    arena: std.mem.Allocator,
    context: *const Context,
    search: Search,
    full: []const u8,
    request: Searcher.GrepRequest,
) Searcher.Error!GrepRoute {
    const searcher = search.searcher orelse return .walk;
    if (context.library_root != null) return .walk;
    const order: Searcher.Order = if (search.hint_from) |used| switch (used) {
        .fff, .rg => .rg, // fff cannot search with folded case.
        .builtin => .builtin,
    } else searcher.order.load(.acquire);
    if (request.one and order == .fff) return .walk;
    const excludes = try rg_exclusions(arena, context, full);
    var answering: Searcher.Backend = .rg;
    const output = for (order.backends()) |backend| switch (backend) {
        .builtin => return .walk,
        .rg => {
            const output = if (excludes != null or request.one)
                try searcher.rg_lines(arena, full, request, excludes orelse &.{}, search.stop)
            else
                try scoped_rg(
                    arena,
                    context,
                    searcher,
                    full,
                    request.glob,
                    request,
                    search.stop,
                    &answering,
                );
            if (output) |value| break value;
        },
        .fff => if (excludes != null and !request.one and request.glob.len == 0 and
            request.context == 0)
        {
            const query: Searcher.Query = .{ .grep = .{
                .pattern = request.pattern,
                .literal = request.literal,
                .ignore_case = request.ignore_case,
            } };
            if (try searcher.by_fff(arena, full, query, WALK_FILES_MAX, search.stop)) |found| {
                if (!found.truncated and
                    try fff_covers(arena, context.io, searcher, context.root, full, search.stop))
                    return .{ .fff = found };
            }
        },
    } else return .walk;
    const bytes = switch (output) {
        .failure => |message| return .{ .failure = .{ .backend = answering, .text = message } },
        .bytes => |data| data,
    };
    var paths: PathHits = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const path, const row = std.mem.cutScalar(u8, line, 0) orelse continue;
        const name = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        if (request.one) {
            if (!std.mem.eql(u8, path, full)) continue;
        } else if (!safe_search_path(name)) continue;
        const split = std.mem.findAny(u8, row, ":-") orelse continue;
        const n = std.fmt.parseUnsigned(u32, row[0..split], 10) catch continue;
        if (n == 0) continue;
        const file = try paths.getOrPut(arena, name);
        if (!file.found_existing) file.value_ptr.* = .empty;
        try file.value_ptr.append(arena, .{
            .line = n,
            .value = row[split + 1 ..],
            .matched = row[split] == ':',
        });
    }
    return .{ .rg = paths };
}

pub fn grep(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured_asked: bool,
    search: Search,
) error{OutOfMemory}!Result {
    if (try nul_failure(arena, args, &.{ "pattern", "path", "glob" })) |failed| return failed;
    const context_given: i64 = switch (args.get("context") orelse std.json.Value{ .integer = 0 }) {
        .integer => |n| n,
        else => -1,
    };
    if (context_given < 0 or context_given > std.math.maxInt(u32)) {
        return fail(arena, "context must be an integer from 0 to 4294967295", .{});
    }
    const context_lines: u32 = @intCast(@min(context_given, CONTEXT_MAX));
    const line_range = parse_grep_line_range(args) catch {
        return fail(arena, "lines must be [first, last] with 1 <= first <= last", .{});
    };
    const requested_limit = search_limit(args, 0, SHOWN_MAX) orelse
        return fail(arena, LIMIT_INVALID, .{});
    const pattern = args.string("pattern") orelse "";
    if (pattern.len == 0) return fail(arena, "pattern is empty", .{});
    const glob = args.string("glob");
    const scope = GrepScope.parse(args) orelse return fail(arena, GrepScope.INVALID, .{});
    var form: GrepForm = switch (args.get("expand") orelse .null) {
        .bool => |on| if (on) .definition else .plain,
        .string => |text| if (text.len == 0)
            .model
        else switch (std.meta.stringToEnum(read_defs.Expand, text) orelse
            return fail(
                arena,
                "expand takes \"definition\" or \"none\" (got {s})",
                .{try quote_escaped(arena, text)},
            )) {
            .none => .plain,
            .definition => .definition,
        },
        else => .model,
    };
    if (form != .plain and args.boolean("body")) form = .body;
    // The tool's schema does not name count: grep{} of a script sends it.
    if (args.boolean("count")) form = .count;
    // json=true with the bodies: the text is the structured result's JSON.
    const json_text = !structured_asked and form == .body and args.boolean("json");
    const structured = structured_asked or json_text;
    const default_limit = if (structured and form != .count) SHOWN_MAX else GREP_SHOWN_DEFAULT;
    const limit = if (requested_limit == 0) default_limit else requested_limit;
    // A context shows the plain lines; without expand they name their definitions.
    const nav = form == .model and context_lines > 0;
    if (nav) form = .plain;
    var lines_state: line_finder.LineFinder = .{ .guess_unknown = structured };
    const finder = context.finder orelse lines_state.finder();
    var matcher: Matcher = .{ .literal = null, .ignore_case = args.boolean("ignoreCase") };
    const full = try resolve(arena, context, args.string("path") orelse ".");
    var files: []const []const u8 = &.{};
    var prefix: []const u8 = "";
    var truncated = false;
    var single: [1][]const u8 = undefined;
    const kind = switch (try search_root(arena, context, full, false)) {
        .kind => |kind| kind,
        .failed => |failed| return failed,
    };
    var probed: ?Io.File = null;
    defer if (probed) |file| file.close(context.io);
    if (kind != .directory) {
        if (open_search(arena, context, full)) |file| {
            probed = file;
            var probe: [64 << 10]u8 = undefined;
            const bytes = file.readPositionalAll(context.io, &probe, 0) catch 0;
            if (std.mem.findScalar(u8, probe[0..bytes], 0) != null)
                return .{ .text = "Binary file (NUL bytes): not searched" };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WrongObject => return .{ .text = NO_MATCHES },
            else => {}, // The selected backend reports the read error.
        }
    }
    // The pattern is checked after the path, as the search reads it there.
    const literal = args.boolean("literal");
    // rg has no lookaround; pike reads it, with its own syntax and errors.
    const lookaround = !literal and grep_syntax.has_lookaround(pattern);
    const route: GrepRoute = if (lookaround) .walk else grep_route(arena, context, search, full, .{
        .one = kind != .directory,
        .pattern = pattern,
        .glob = glob orelse "",
        .literal = literal,
        .ignore_case = matcher.ignore_case,
        .context = @intCast(context_given),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled, error.Timeout => |stop| return stopped(arena, .grep, stop),
    };
    const used: Searcher.Backend = switch (route) {
        .rg => .rg,
        .failure => |failed| failed.backend,
        .fff => .fff,
        .walk => .builtin,
    };
    const first = if (search.searcher) |searcher| searcher.order.load(.acquire) else .builtin;
    const fff_takes = kind == .directory and (glob == null or glob.?.len == 0) and
        context_lines == 0 and !matcher.ignore_case and Searcher.fff_word(pattern, literal);
    const capable = !lookaround and (first != .fff or fff_takes);
    const wanted = if (capable) first.backends()[0] else used;
    const backend_details = try search_details(arena, used, wanted);
    if (route == .failure) return .{
        .text = route.failure.text,
        .failed = true,
        .details_json = backend_details,
    };
    const refusal = if (route == .rg or lookaround) null else grep_syntax.check(
        pattern,
        literal,
        matcher.ignore_case,
    );
    if (refusal) |refused| if (!refused.kind.after_parse()) {
        return fail(arena, "{s}", .{try refusal_text(arena, pattern, refused)});
    };
    if (literal) {
        matcher.literal = pattern;
    } else {
        const case_blind = std.mem.startsWith(u8, pattern, grep_syntax.CASE_BLIND_PREFIX);
        const flags: pike.Flags = .{
            .case_insensitive = matcher.ignore_case or case_blind,
            .hash_comments = false,
        };
        const source = if (case_blind) pattern[grep_syntax.CASE_BLIND_PREFIX.len..] else pattern;
        var diagnostic: pike.Diagnostic = .{};
        if (pike.create_diagnosed(arena, source, flags, &diagnostic)) |program| {
            matcher.program = program;
            matcher.machine = try pike.Machine.init(arena, &matcher.program, REGEX_BYTES_MAX);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadRegex, error.ProgramTooBig => if (route == .rg) {
                matcher.disabled = true;
            } else return fail(
                arena,
                "{s}",
                .{try compile_failure_text(arena, pattern, diagnostic.reason, refusal)},
            ),
        }
        if (refusal) |refused| {
            return fail(arena, "{s}", .{try refusal_text(arena, pattern, refused)});
        }
        matcher.unicode = flags.unicode;
    }
    if (route == .rg or route == .fff) {
        var selected: std.ArrayList([]const u8) = .empty;
        if (route == .rg) {
            var keys = route.rg.keyIterator();
            while (keys.next()) |key| try selected.append(arena, key.*);
        } else {
            var seen: std.hash_map.String(void) = .empty;
            for (route.fff.paths) |path| {
                // fff indexes hidden files: its hits get the walk's rules, as its listing.
                if (!safe_search_path(path) or walk_leaves_out(path)) continue;
                const entry = try seen.getOrPut(arena, path);
                if (!entry.found_existing) try selected.append(arena, path);
            }
        }
        std.mem.sort([]const u8, selected.items, {}, path_less);
        files = selected.items;
        if (kind == .directory) prefix = try walk_prefix(arena, context, full);
    } else if (kind == .directory) {
        const top = if (context.library_root != null) full else context.root;
        const override = override_of(glob, .grep);
        const walked = walk_until(
            arena,
            context.io,
            top,
            full,
            search.stop,
            context,
            override,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => |stop| return stopped(arena, .grep, stop),
        };
        if (walked.unlisted) |unlisted| return unlisted_failure(arena, unlisted);
        // Rows, the limit cut and the spill file follow the file order.
        std.mem.sort([]const u8, walked.files.items, {}, path_less);
        files = walked.files.items;
        truncated = walked.truncated;
        prefix = try walk_prefix(arena, context, full);
    } else {
        single[0] = try display_read(arena, context, full);
        files = &single;
    }
    if (scope.narrows()) {
        // After the backend's answer: rg and fff take neither field.
        var kept: std.ArrayList([]const u8) = try .initCapacity(arena, files.len);
        for (files) |file| {
            const keeps = if (kind == .directory) scope.keeps(file) else scope.keeps_one(full);
            if (keeps) kept.appendAssumeCapacity(file);
        }
        files = kept.items;
    }

    const reference_name = if (search.refs_scan) try refs_name(arena, pattern) else "";
    var run: GrepRun = .{
        .arena = arena,
        .finder = finder,
        .guesses = lines_state.finder(),
        .form = form,
        .bodies = if (form == .body) .{ .report = .init(arena) } else null,
        .auto_bodies = if (form == .model and !structured and !args.boolean("list")) .{
            .report = .init(arena),
            .remaining = read_defs.AUTO_BODY_BYTES_MAX,
            .cap_bytes = read_defs.AUTO_BODY_BYTES_MAX,
            .line_cap = read_defs.AUTO_BODY_LINES_MAX,
        } else null,
        .structured = structured,
        .nav = nav,
        .context_lines = context_lines,
        .limit = limit,
        .column = context.grep_column,
        .map = context.spill != null and !structured and !args.boolean("literal") and
            !args.boolean("list") and context_lines == 0 and
            (form == .model or form == .plain) and grep_alternatives(pattern) >= GREP_MAP_ALTS,
    };
    const scope_thread_safe = context.search_scope == null and context.library_scope == null;
    var parallel_candidates: std.ArrayList([]const u8) = .empty;
    if (route == .walk and kind == .directory and probed == null and scope_thread_safe and
        files.len >= NATIVE_GREP_PARALLEL_MIN)
    {
        try parallel_candidates.ensureTotalCapacity(arena, files.len);
        for (files) |file| {
            if (glob) |g| {
                if (!glob_keeps(g, file)) continue;
            }
            parallel_candidates.appendAssumeCapacity(file);
        }
    }

    const cpu_count: usize = std.Thread.getCpuCount() catch 4;
    const thread_count: usize = if (parallel_candidates.items.len >= NATIVE_GREP_PARALLEL_MIN)
        @min(@min(cpu_count, NATIVE_GREP_THREADS_MAX), parallel_candidates.items.len / 16)
    else
        1;

    if (thread_count > 1) {
        const candidates = parallel_candidates.items;
        const slots = try arena.alloc(NativeScanSlot, candidates.len);
        @memset(slots, .{});

        var shared: NativeScanShared = .{
            .arena = arena,
            .context = context,
            .full = full,
            .candidates = candidates,
            .template_matcher = &matcher,
            .line_range = line_range,
            .stop = search.stop,
            .slots = slots,
        };
        var pool_threads: [NATIVE_GREP_THREADS_MAX]NativeScanThread = undefined;
        for (0..thread_count) |w| {
            pool_threads[w] = .{
                .shared = &shared,
                .kept = .init(arena),
            };
        }
        defer for (0..thread_count) |w| pool_threads[w].kept.deinit();

        var threads: [NATIVE_GREP_THREADS_MAX]?std.Thread = @splat(null);
        for (1..thread_count) |w| {
            threads[w] = std.Thread.spawn(
                .{},
                NativeScanShared.run,
                .{&pool_threads[w]},
            ) catch null;
        }
        defer for (1..thread_count) |w| {
            if (threads[w]) |thread| thread.join();
        };

        NativeScanShared.run(&pool_threads[0]);
        for (1..thread_count) |w| {
            if (threads[w]) |thread| {
                thread.join();
                threads[w] = null;
            }
        }

        if (shared.oom.load(.acquire)) return error.OutOfMemory;
        switch (@as(NativeStopKind, @fromBackingInt(@intCast(shared.stop_kind.load(.acquire))))) {
            .none => {},
            .canceled => return stopped(arena, .grep, error.Canceled),
            .timeout => return stopped(arena, .grep, error.Timeout),
        }

        var merge_scratch: std.heap.ArenaAllocator = .init(arena);
        defer merge_scratch.deinit();
        for (slots) |slot| {
            search.stop.check() catch |err| return stopped(arena, .grep, err);
            switch (slot.outcome) {
                .skip => continue,
                .read_error => |read_err| return fail(arena, "cannot read {s}: {s}", .{
                    read_err.file_full,
                    missing_path.word(read_err.cause),
                }),
                .matched => |matched| {
                    _ = merge_scratch.reset(.{
                        .retain_with_limit = NATIVE_GREP_SCRATCH_RETAIN_MAX,
                    });
                    const scratch = merge_scratch.allocator();
                    run.total += matched.matches.len;
                    run.files += 1;
                    const shown_path = try std.mem.concat(arena, u8, &.{ prefix, matched.file });
                    if (form == .definition and !search.refs_scan) {
                        if (try read_defs.refs_skip(
                            scratch,
                            context,
                            finder,
                            matched.file_full,
                        ) != null) {
                            try run.unparsed.append(arena, shown_path);
                        }
                    }
                    const searched: GrepFile = .{
                        .stamp = matched.stamp,
                        .full = matched.file_full,
                        .shown = shown_path,
                        .data = matched.bytes,
                        .lines = matched.lines,
                        .matches = matched.matches,
                        .records = null,
                        .source_lines = matched.lines,
                        .grammar = finder.language(matched.file_full) != null,
                    };
                    if (search.refs_scan) try add_named_refs(
                        &run,
                        scratch,
                        searched,
                        reference_name,
                        true,
                    );
                    switch (form) {
                        .model => try run.add_rows(scratch, searched),
                        .plain, .definition, .body => try run.add_lines(scratch, searched),
                        .count => try run.counts.append(arena, .{
                            .path = shown_path,
                            .count = matched.matches.len,
                        }),
                    }
                },
            }
        }
    } else for (files) |file| {
        search.stop.check() catch |err| return stopped(arena, .grep, err);
        if (route != .rg and kind == .directory) if (glob) |g| {
            if (!glob_keeps(g, file)) continue;
        };
        const file_full = if (kind == .directory)
            try std.fs.path.join(arena, &.{ full, file })
        else
            full;
        var scratch_state: std.heap.ArenaAllocator = .init(arena);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        var stamp: ?Stamp = null;
        const loaded: SearchOpenError![]u8 = blk: {
            const opened = (probed orelse
                open_search(scratch, context, file_full)) catch |e| break :blk e;
            defer if (probed == null) opened.close(context.io);
            break :blk load_opened(
                scratch,
                context,
                file_full,
                opened,
                GREP_FILE_BYTES_MAX,
                &stamp,
                null,
            );
        };
        const records = if (route == .rg) route.rg.get(file).?.items else null;
        const data = loaded catch |err| switch (err) {
            error.WrongObject => continue,
            // A file gone since the walk listed it is not searched; rg's rows print as given.
            error.FileNotFound => if (records != null) "" else continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => if (records != null) "" else continue,
            else => |cause| if (records != null) "" else {
                if (context.library_root != null or is_link(context.io, file_full)) continue;
                if (cause == error.FileTooBig and kind == .directory) continue;
                return fail(arena, "cannot read {s}: {s}", .{
                    file_full,
                    missing_path.word(cause),
                });
            },
        };
        const fits = data.len <= GREP_FILE_BYTES_MAX;
        const bytes = if (fits) data else if (records != null) "" else continue;
        if (records == null and has_nul(bytes)) {
            if (kind != .directory) return .{ .text = "Binary file (NUL bytes): not searched" };
            continue;
        }
        var source: std.ArrayList([]const u8) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        var matches: std.ArrayList(Match) = .empty;
        if (records) |rows| {
            for (rows, 0..) |row, index| {
                try lines.append(scratch, row.value);
                if (!row.matched) continue;
                if (line_range) |range| if (!range.contains(row.line)) continue;
                try matches.append(scratch, .{
                    .index = @intCast(index),
                    .column = @intCast(matcher.find(arena, row.value) orelse 0),
                });
            }
        }
        if (records == null) {
            if (matcher.fast_literal()) |needle| {
                try scan_lines_literal(scratch, bytes, needle, &source, &matches);
            } else {
                try scan_lines_matcher(arena, scratch, bytes, &matcher, &source, &matches);
            }
            if (line_range) |range| {
                filter_matches_by_line_range(&matches, range);
            }
            lines = source;
        } else if (form == .body or (run.auto_bodies != null and !run.auto_targets.rejected)) {
            var rest = bytes;
            while (rest.len > 0 and source.items.len < LINES_MAX) {
                const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                const line = rest[0..end];
                rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
                try source.append(scratch, line);
            }
        }
        if (matches.items.len == 0) continue;
        run.total += matches.items.len;
        run.files += 1;
        const shown_path = if (kind == .directory)
            try std.mem.concat(arena, u8, &.{ prefix, file })
        else
            try display_read(arena, context, full);
        if (form == .definition and !search.refs_scan) {
            if (try read_defs.refs_skip(scratch, context, finder, file_full) != null)
                try run.unparsed.append(arena, shown_path);
        }
        const searched: GrepFile = .{
            .stamp = stamp,
            .full = file_full,
            .shown = shown_path,
            .data = bytes,
            .lines = lines.items,
            .matches = matches.items,
            .records = records,
            .source_lines = source.items,
            .grammar = finder.language(file_full) != null,
        };
        if (search.refs_scan) try add_named_refs(
            &run,
            scratch,
            searched,
            reference_name,
            (loaded catch null) != null and fits,
        );
        switch (form) {
            .model => try run.add_rows(scratch, searched),
            .plain, .definition, .body => try run.add_lines(scratch, searched),
            .count => try run.counts.append(arena, .{
                .path = shown_path,
                .count = matches.items.len,
            }),
        }
    }
    if (form == .count) {
        const counted = run.counts.items;
        assert(counted.len == run.files);
        const rows = counted[0..@min(counted.len, limit)];
        var counts_text: Io.Writer.Allocating = .init(arena);
        const w = &counts_text.writer;
        if (run.total > 0 or !truncated)
            model_text.grep_counts(w, rows, run.files, run.total) catch return error.OutOfMemory;
        if (truncated) w.print(
            "note: the search stopped at {d} files\n",
            .{WALK_FILES_MAX},
        ) catch return error.OutOfMemory;
        const paths = try arena.alloc([]const u8, counted.len);
        for (paths, counted) |*path, file| path.* = file.path;
        return .{
            .text = counts_text.written(),
            .details_json = if (structured_asked) try json(arena, .{
                .mode = form,
                .total = run.total,
                .truncated = truncated or rows.len < counted.len,
                .paths = paths,
                .rows = rows,
            }) else backend_details,
            .wire_details = if (structured_asked) backend_details else "",
        };
    }
    if (run.total == 0) {
        if (truncated) return .{
            .text = try arena.print("note: the search stopped at {d} files\n", .{WALK_FILES_MAX}),
            .details_json = if (structured_asked)
                try json(arena, .{ .items = [_]GrepItem{}, .truncated = true })
            else
                backend_details,
            .wire_details = if (structured_asked) backend_details else "",
        };
        if (search.hint_from != null) return .{ .text = NO_MATCHES };
        const literal_hint = args.boolean("literal") and
            std.mem.findAny(u8, pattern, "|*+?()[]\\") != null;
        var text: []const u8 = if (literal_hint)
            NO_MATCHES ++ ". " ++ LITERAL_HINT
        else if (kind == .directory)
            try empty_glob_hint(arena, context, search, full, glob)
        else
            NO_MATCHES;
        if (text.ptr == NO_MATCHES.ptr and !matcher.ignore_case) {
            var folded = search;
            folded.hint_from = used;
            if (try case_hint(arena, context, args, pattern, folded)) |hint| {
                text = try arena.print(NO_MATCHES ++ ". {s}", .{hint});
            }
        }
        const details = if (structured_asked)
            try json(arena, .{ .items = [_]GrepItem{}, .truncated = truncated })
        else
            backend_details;
        return .{
            .text = text,
            .details_json = details,
            .wire_details = if (structured_asked) backend_details else "",
        };
    }
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const searches_text = text_search(pattern, args.boolean("literal"));
    var auto_bodies_shown = false;
    switch (form) {
        .model => {
            if (run.auto_bodies != null and run.auto_targets.ok() and
                run.total == run.rows.items.len and !truncated and
                run.auto_bodies.?.shown > 0)
            {
                run.auto_bodies.?.write(w) catch return error.OutOfMemory;
                auto_bodies_shown = true;
            } else {
                model_text.grep(
                    w,
                    pattern,
                    run.total,
                    run.files,
                    run.rows.items,
                    run.rows.items.len,
                ) catch return error.OutOfMemory;
                if (searches_text and run.code_hits > 0)
                    where_hint(w, pattern) catch return error.OutOfMemory;
            }
        },
        .body => if (!structured) write_grep_bodies(w, &run) catch return error.OutOfMemory,
        .count => unreachable, // Returned above.
        .plain, .definition => {
            write_plain(w, &run, kind != .directory) catch return error.OutOfMemory;
            if (nav and run.code_hits > 0) {
                if (run.left > 0) w.print(
                    "hint: {d} more hits not named; expand=\"definition\" names them all\n",
                    .{run.left},
                ) catch return error.OutOfMemory;
                if (searches_text) where_hint(w, pattern) catch return error.OutOfMemory;
            }
        },
    }
    var text: []const u8 = out.written();
    if (run.map and !auto_bodies_shown) {
        const hits = run.map_hits.items;
        const map = try hit_map(arena, context.spill.?, context.spill_file, hits, run.total, text);
        if (map) |shown| text = shown;
    }
    if (truncated) text = try arena.print(
        "{s}note: the search stopped at {d} files\n",
        .{ text, WALK_FILES_MAX },
    );
    var details = backend_details;
    if (structured) {
        const shown_all = switch (form) {
            .model => run.rows.items.len >= run.total,
            .plain, .definition, .body => run.plain.items.len >= run.line_total,
            .count => unreachable, // Returned above.
        };
        details = if (form == .body)
            try run.bodies.?.json(arena, run.outside.items)
        else if (form == .definition)
            std.json.Stringify.valueAlloc(arena, .{
                .items = if (search.refs_scan) run.refs.items else run.items.items,
                .outside = run.outside.items,
                .unparsed = run.unparsed.items,
                .reference_files = if (search.refs_scan) run.refs_files else null,
                .candidate_files = if (search.refs_scan) run.files else null,
                .truncated = truncated or if (search.refs_scan)
                    run.refs_partial
                else
                    !shown_all,
            }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory
        else plain: {
            const visible: ScriptGrep = if (search.script and form == .model)
                try script_grep(&run, kind != .directory)
            else
                .{ .items = run.items.items, .limit_cut = !shown_all };
            break :plain std.json.Stringify.valueAlloc(
                arena,
                .{ .items = visible.items, .truncated = truncated or visible.limit_cut },
                .{ .emit_null_optional_fields = false },
            ) catch return error.OutOfMemory;
        };
    }
    if (json_text) return .{ .text = details };
    return .{
        .text = text,
        .details_json = details,
        .wire_details = if (structured) backend_details else "",
        // A structured list makes its own outline call; the summary already counts it.
        .outline_read = structured and !args.boolean("list") and form != .body and
            run.items.items.len > 0,
    };
}

/// For a grep with no match: the count and the first of the lines that the same grep with
/// ignoreCase=true finds, as "With ignoreCase=true: N lines, the first LINE"; null when the
/// pattern has no ASCII letter or still finds nothing.
fn case_hint(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    pattern: []const u8,
    search: Search,
) error{OutOfMemory}!?[]const u8 {
    const letters = for (pattern) |byte| {
        if (std.ascii.isAlphabetic(byte)) break true;
    } else false;
    if (!letters) return null;
    const request = std.json.Stringify.valueAlloc(arena, .{
        .pattern = pattern,
        .path = args.string("path"),
        .glob = args.string("glob"),
        .ext = args.string("ext"),
        .depth = args.int("depth"),
        .literal = args.boolean("literal"),
        .ignoreCase = true,
        .limit = 1,
        .expand = "none",
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    const again = try grep(arena, context, Args.parse(arena, request), false, search);
    if (again.failed or std.mem.startsWith(u8, again.text, NO_MATCHES)) return null;
    var lines = std.mem.splitScalar(u8, again.text, '\n');
    var first = lines.first();
    var count: u64 = 1;
    if (std.mem.startsWith(u8, first, "[cut:")) {
        first = lines.next() orelse "";
        const of = std.mem.find(u8, again.text, " of ") orelse return null;
        count = 0;
        for (again.text[of + 4 ..]) |byte| {
            if (!std.ascii.isDigit(byte)) break;
            count = count *| 10 +| (byte - '0');
        }
    }
    return try arena.print("With ignoreCase=true: {d} line{s}, the first {s}", .{
        count,
        if (count == 1) "" else "s",
        first,
    });
}

/// A grep backend can return only files that contain the needle. Use the file list to tell
/// a glob that matched nothing from a search that missed in files selected by the glob.
fn empty_glob_hint(
    arena: std.mem.Allocator,
    context: *const Context,
    search: Search,
    full: []const u8,
    glob: ?[]const u8,
) std.mem.Allocator.Error![]const u8 {
    const pattern = glob orelse return NO_MATCHES;
    if (pattern.len == 0) return NO_MATCHES;
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const files = try list_matching(scratch, context, full, pattern, search);
    if (files.failure != null) return NO_MATCHES;
    if (files.truncated) return NO_MATCHES;
    for (files.files.items) |file| {
        if (files.backend == .rg or glob_keeps(pattern, file)) return NO_MATCHES;
    }
    return arena.print(NO_MATCHES ++
        ". No file under {s} matches glob {q}: widen the glob or drop it.", .{
        display(context, full), pattern,
    });
}

/// The files a grep searches besides its glob. The tool's schema names neither field: grep{}
/// of a script sends them.
const GrepScope = struct {
    /// Extensions split by commas; "": every file.
    ext: []const u8,
    /// The levels under the search folder, whose own files are level 1; null: every level.
    depth: ?u32,

    const DEPTH_MAX = 256;
    const INVALID = "ext must be a string, and depth an integer from 0 to 256";

    /// Null: a field has a value outside its type or range.
    fn parse(args: Args) ?GrepScope {
        var scope: GrepScope = .{ .ext = "", .depth = null };
        if (args.get("ext")) |given| switch (given) {
            .string => |text| scope.ext = text,
            .null => {},
            else => return null,
        };
        if (args.get("depth")) |given| switch (given) {
            .integer => |n| {
                if (n < 0 or n > DEPTH_MAX) return null;
                scope.depth = @intCast(n);
            },
            .null => {},
            else => return null,
        };
        return scope;
    }

    fn narrows(scope: GrepScope) bool {
        return scope.ext.len > 0 or scope.depth != null;
    }

    /// `relative`: the file's path from the search folder, with `/` separators.
    fn keeps(scope: GrepScope, relative: []const u8) bool {
        if (scope.depth) |depth| {
            if (std.mem.count(u8, relative, "/") >= depth) return false;
        }
        return scope.keeps_one(relative);
    }

    /// The search of one file: it has no level under itself.
    fn keeps_one(scope: GrepScope, path: []const u8) bool {
        return scope.ext.len == 0 or glob_util.extension_matches(path, scope.ext);
    }
};

/// A glob without `/` matches the file's name at any depth; one with `/` the whole relative
/// path.
fn glob_matches(glob: []const u8, relative: []const u8) bool {
    if (std.mem.findScalar(u8, glob, '/') != null) return glob_util.glob_match(glob, relative);
    const slash = std.mem.findScalarLast(u8, relative, '/');
    const name = if (slash) |at| relative[at + 1 ..] else relative;
    return glob_util.glob_match(glob, name);
}

/// A find pattern or a grep glob keeps the file at `relative`. Supports comma-separated
/// patterns (preserving `{a,b}` brace groups) with `!glob` exclusions (matching ripgrep `-g`
/// semantics: any matching `!glob` excludes the file or its ancestor folder; if positive globs
/// are present, at least one must match).
fn glob_keeps(glob: []const u8, relative: []const u8) bool {
    if (glob.len == 0) return glob_matches(glob, relative);
    var has_positive = false;
    var matched_positive = false;
    var brace_depth: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= glob.len) : (i += 1) {
        if (i < glob.len) {
            if (glob[i] == '{') {
                brace_depth += 1;
                continue;
            }
            if (glob[i] == '}') {
                brace_depth -|= 1;
                continue;
            }
            if (glob[i] != ',' or brace_depth > 0) continue;
        }
        const token = std.mem.trim(u8, glob[start..i], " \t");
        start = i + 1;
        if (token.len == 0) continue;
        if (token[0] == '!') {
            if (!glob_keeps_one(token, relative)) return false;
        } else {
            has_positive = true;
            if (!matched_positive and glob_matches(token, relative)) matched_positive = true;
        }
    }
    return !has_positive or matched_positive;
}

fn glob_keeps_one(glob: []const u8, relative: []const u8) bool {
    if (glob.len == 0 or glob[0] != '!') return glob_matches(glob, relative);
    const left_out = glob[1..];
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, relative, start, '/')) |slash| : (start = slash + 1) {
        if (glob_matches(left_out, relative[0..slash])) return false;
    }
    return !glob_matches(left_out, relative);
}
// find and ls --------------------------------------------------------------------------------

pub fn find(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
    search: Search,
) error{OutOfMemory}!Result {
    if (try nul_failure(arena, args, &.{ "pattern", "path" })) |failed| return failed;
    // The listing is bounded by WALK_FILES_MAX, so an explicit limit is not cut.
    const limit = search_limit(args, FIND_SHOWN_DEFAULT, std.math.maxInt(u32)) orelse
        return fail(arena, LIMIT_INVALID, .{});
    const pattern = args.string("pattern") orelse "";
    if (pattern.len == 0) return fail(arena, "pattern is empty", .{});
    const full = try resolve(arena, context, args.string("path") orelse ".");
    switch (try search_root(arena, context, full, true)) {
        .kind => {},
        .failed => |failed| return failed,
    }
    const walked = try list_matching(arena, context, full, pattern, search);
    const first = if (search.searcher) |searcher| searcher.order.load(.acquire) else .builtin;
    const wanted = if (first == .rg) Searcher.Backend.rg else walked.backend;
    const backend_details = try search_details(arena, walked.backend, wanted);
    if (walked.failure) |failure| return .{
        .text = failure.text,
        .failed = true,
        .details_json = backend_details,
    };
    if (walked.unlisted) |unlisted| {
        var failure = try unlisted_failure(arena, unlisted);
        failure.details_json = backend_details;
        return failure;
    }
    const prefix = try walk_prefix(arena, context, full);
    // Sorted before the limit: the cut keeps the first paths in this order.
    std.mem.sort([]const u8, walked.files.items, {}, path_less);
    var paths: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    for (walked.files.items) |file| {
        if (walked.backend != .rg and !glob_keeps(pattern, file)) continue;
        total += 1;
        if (paths.items.len < limit)
            try paths.append(arena, try std.mem.concat(arena, u8, &.{ prefix, file }));
    }
    var out: Io.Writer.Allocating = .init(arena);
    if (total == 0 and !walked.truncated) {
        const skipped: Skipped = if (context.library_root == null)
            try skipped_folders(arena, context, context.root, full)
        else
            .{};
        out.writer.writeAll(try find_skip_text(arena, prefix, skipped)) catch
            return error.OutOfMemory;
    } else if (total != 0) {
        const root_bytes = if (context.library_root != null) context.library_name.len + 1 else 0;
        model_text.find(&out.writer, arena, paths.items, total, root_bytes) catch
            return error.OutOfMemory;
    }
    if (walked.truncated) out.writer.print(
        "note: the search stopped at {d} files\n",
        .{WALK_FILES_MAX},
    ) catch return error.OutOfMemory;
    const details = if (structured) try json(
        arena,
        .{ .paths = paths.items, .total = total, .truncated = walked.truncated or
            paths.items.len < total },
    ) else backend_details;
    return .{
        .text = out.written(),
        .details_json = details,
    };
}

/// Skipped folders an empty find names at most.
const FIND_SKIPPED_SHOWN: u32 = 5;
/// Entries the walk for an empty find's skipped folders reads at most.
const FIND_SKIP_VISITS: u32 = 20_000;

/// The folders a walk does not enter, relative to its start: the first shown, and the count
/// of the rest.
const Skipped = struct {
    names: []const []const u8 = &.{},
    more: u32 = 0,
};

/// An empty find's text: "No files", and the hidden and ignored folders it did not enter
/// with how to reach them.
fn find_skip_text(
    arena: std.mem.Allocator,
    prefix: []const u8,
    skipped: Skipped,
) error{OutOfMemory}![]const u8 {
    if (skipped.names.len == 0) return "No files";
    var out: Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll("No files. find skips hidden and ignored folders; here it skipped ") catch
        return error.OutOfMemory;
    for (skipped.names, 0..) |name, index| {
        if (index > 0) writer.writeAll(", ") catch return error.OutOfMemory;
        writer.print("{s}{s}/", .{ prefix, name }) catch return error.OutOfMemory;
    }
    if (skipped.more > 0) writer.print(" and {d} more", .{skipped.more}) catch
        return error.OutOfMemory;
    const first = try std.mem.concat(arena, u8, &.{ prefix, skipped.names[0] });
    writer.print(". List one with grep{{path={f}}} or read a direct path.", .{
        std.json.fmt(first, .{}),
    }) catch return error.OutOfMemory;
    return out.written();
}

/// The folders under `start` that a walk does not enter (hidden, skipped or ignored; `.git`
/// left out), breadth first and sorted, with the ignore rules of `top` as `walk_until` reads
/// them. It reads FIND_SKIP_VISITS entries at most.
fn skipped_folders(
    arena: std.mem.Allocator,
    context: *const Context,
    top: []const u8,
    start: []const u8,
) error{OutOfMemory}!Skipped {
    const io = context.io;
    const under = Searcher.scope_of(top, start);
    const ignore_top = if (under != null) top else start;
    const scope = if (std.fs.path.sep == '/' or under == null)
        under orelse ""
    else
        try std.mem.replaceOwned(u8, arena, under.?, "\\", "/");
    var ignore = ignore_for(context);
    var queue: std.ArrayList(Pending) = .empty;
    try queue.append(arena, .{
        .relative = "",
        .rules = try ignore.above_levels(arena, io, ignore_top, scope, .folder),
    });
    var names: std.ArrayList([]const u8) = .empty;
    var more: u32 = 0;
    var left: u32 = FIND_SKIP_VISITS;
    var folders: std.ArrayList([]const u8) = .empty;
    var next: usize = 0;
    while (next < queue.items.len and left > 0) : (next += 1) {
        const pending = queue.items[next];
        const full = if (pending.relative.len == 0)
            start
        else
            try std.fs.path.join(arena, &.{ start, pending.relative });
        var dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        folders.clearRetainingCapacity();
        var ignore_files: std.EnumSet(Ignore.Kind) = .empty;
        var git_here = false;
        var iterator = dir.iterate();
        while (left > 0) : (left -= 1) {
            const entry = (iterator.next(io) catch |err| walk_end(err)) orelse break;
            if (std.mem.eql(u8, entry.name, ".git")) git_here = true;
            const candidate = try std.fs.path.join(arena, &.{ full, entry.name });
            if (!try search_admits(arena, context, candidate)) continue;
            if (entry.kind == .directory) {
                if (!std.mem.eql(u8, entry.name, ".git"))
                    try folders.append(arena, try arena.dupe(u8, entry.name));
            } else if (Ignore.kind_of_name(entry.name)) |kind| {
                ignore_files.insert(kind);
            }
        }
        const from_top = try join_relative(arena, scope, pending.relative);
        const here = try ignore.enter_folder(
            arena,
            io,
            full,
            from_top,
            pending.rules,
            ignore_files,
            git_here,
        );
        const ruled = !Ignore.levels_empty(here.levels);
        std.mem.sort([]const u8, folders.items, {}, less_than);
        for (folders.items) |name| {
            const relative = try join_relative(arena, pending.relative, name);
            const ignored = ruled and
                ignore.ignored_by(here.levels, try join_relative(arena, from_top, name), true);
            if (!skipped_folder(name) and !ignored) {
                try queue.append(arena, .{ .relative = relative, .rules = here });
            } else if (names.items.len < FIND_SKIPPED_SHOWN) {
                try names.append(arena, relative);
            } else {
                more += 1;
            }
        }
    }
    if (left == 0) return .{};
    std.mem.sort([]const u8, names.items, {}, less_than);
    return .{ .names = names.items, .more = more };
}

fn entry_less_than(_: void, a: model_text.Entry, b: model_text.Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn ls(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
) error{OutOfMemory}!Result {
    const limit = count_arg(args, "limit", LS_SHOWN_DEFAULT, SHOWN_MAX);
    const full = try resolve(arena, context, args.string("path") orelse ".");
    const shown_path = try display_read(arena, context, full);
    var dir = open_folder(arena, context, full) catch |err| switch (err) {
        error.NotDir => return fail(arena, "{s} is a file: use read", .{shown_path}),
        else => return open_error(arena, context, "list", full, err),
    };
    defer dir.close(context.io);
    var entries: std.ArrayList(model_text.Entry) = .empty;
    var total: u64 = 0;
    var iterator = dir.iterate();
    const scan_limit: u64 = if (context.library_root != null)
        LIBRARY_LS_ENTRIES_MAX
    else
        std.math.maxInt(u64);
    while (total < scan_limit) {
        const entry = (iterator.next(context.io) catch |err| walk_end(err)) orelse break;
        total += 1;
        if (entries.items.len >= WALK_FILES_MAX) continue;
        if (context.library_root != null) {
            if (entry.kind == .sym_link) continue;
            var scratch: std.heap.ArenaAllocator = .init(arena);
            defer scratch.deinit();
            const path = try std.fs.path.join(scratch.allocator(), &.{ full, entry.name });
            admitted(scratch.allocator(), context, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        }
        var folder = entry.kind == .directory;
        if (entry.kind == .sym_link) {
            const target = try std.fs.path.join(arena, &.{ full, entry.name });
            folder = kind_of_path(context.io, target) == .directory;
        }
        try entries.append(arena, .{ .name = try arena.dupe(u8, entry.name), .folder = folder });
    }
    std.mem.sort(model_text.Entry, entries.items, {}, entry_less_than);
    const shown = entries.items[0..@min(entries.items.len, limit)];
    const capped = total == scan_limit and context.library_root != null and
        (iterator.next(context.io) catch |err| walk_end(err)) != null;
    var out: Io.Writer.Allocating = .init(arena);
    if (capped) out.writer.print(
        "shown: {d} of at least {d} entries (scan limit reached)\n",
        .{ shown.len, total + 1 },
    ) catch return error.OutOfMemory;
    model_text.ls(&out.writer, arena, shown, if (capped) shown.len else total) catch
        return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        const Item = struct { name: []const u8, folder: bool };
        const items = try arena.alloc(Item, shown.len);
        for (shown, items) |entry, *item| item.* = .{ .name = entry.name, .folder = entry.folder };
        details = try json(
            arena,
            .{ .entries = items, .total = total, .truncated = capped or shown.len < total },
        );
    }
    return .{ .text = out.written(), .details_json = details };
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    context: Context = undefined,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buffer);
        fixture.context = .{ .io = testing.io, .root = fixture.root_buffer[0..length] };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    const Tool = fn (std.mem.Allocator, *const Context, Args, bool) error{OutOfMemory}!Result;
    const SearchTool = fn (
        std.mem.Allocator,
        *const Context,
        Args,
        bool,
        Search,
    ) error{OutOfMemory}!Result;

    fn call(
        fixture: *Fixture,
        comptime tool: Tool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(arena, &fixture.context, Args.parse(arena, args_json), structured);
    }

    /// grep or find with the walk alone.
    fn search(
        fixture: *Fixture,
        comptime tool: SearchTool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(
            arena,
            &fixture.context,
            Args.parse(arena, args_json),
            structured,
            .{ .stop = .{ .io = testing.io } },
        );
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

fn reference_search(
    fixture: *Fixture,
    searcher: *Searcher,
    comptime tool: Fixture.SearchTool,
    args: []const u8,
) error{OutOfMemory}!Result {
    const arena = fixture.arena_state.allocator();
    return tool(arena, &fixture.context, Args.parse(arena, args), false, .{
        .searcher = searcher,
        .stop = .after_ms(testing.io, null, 20_000),
    });
}

// reference: src/harness/search_regression_test.odin:204
test "reference search: bounds and catalog" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const context: Context = .{ .io = testing.io, .root = "." };
    const maximum = 4_294_967_295;
    const specs = [_]struct { kind: catalog.Kind, field: []const u8, minimum: u32 }{
        .{ .kind = .grep, .field = "context", .minimum = 0 },
        .{ .kind = .grep, .field = "limit", .minimum = 1 },
        .{ .kind = .find, .field = "limit", .minimum = 1 },
    };
    const bad_values = [_][]const u8{
        "-1", "4294967296", "9223372036854775807", "1.5", "1e100", "null", "\"2\"",
    };
    for (specs) |spec| {
        const tool = catalog.TOOLS[@backingInt(spec.kind)];
        const schema = Args.parse(arena, tool.schema_json);
        const properties = schema.get("properties") orelse return error.TestUnexpectedResult;
        const field = properties.object.get(spec.field) orelse return error.TestUnexpectedResult;
        const bounds: Args = .{ .object = field.object };
        errdefer std.debug.print("{s} {s}: expected minimum {d} and maximum {d}; got {s}\n", .{
            tool.name, spec.field, spec.minimum, maximum, tool.schema_json,
        });
        try testing.expectEqual(@as(?i64, spec.minimum), bounds.int("minimum"));
        try testing.expectEqual(@as(?i64, maximum), bounds.int("maximum"));
        for (bad_values) |bad| {
            const args = Args.parse(arena, try arena.print("{{\"pattern\":\"x\",{f}:{s}}}", .{
                std.json.fmt(spec.field, .{}), bad,
            }));
            const route: Search = .{ .stop = .{ .io = testing.io } };
            const result = switch (spec.kind) {
                .grep => try grep(arena, &context, args, false, route),
                .find => try find(arena, &context, args, false, route),
                .read, .write, .edit, .bash, .powershell, .ls => unreachable,
            };
            const want = try arena.print("{s} must be an integer", .{spec.field});
            try testing.expect(result.failed);
            try testing.expect(std.mem.find(u8, result.text, want) != null);
        }
    }
    for ([_]i64{ 0, 1, maximum, maximum + 1, -1 }) |value| {
        const args = Args.parse(arena, try arena.print("{{\"limit\":{d}}}", .{value}));
        const valid = search_limit(args, 200, maximum) != null;
        try testing.expectEqual(value >= 1 and value <= maximum, valid);
    }
    const absent = Args.parse(arena, "{}");
    try testing.expectEqual(@as(?u32, 200), search_limit(absent, 200, maximum));
    try testing.expectEqual(null, search_limit(
        Args.parse(arena, "{\"limit\":null}"),
        200,
        maximum,
    ));
    const schema = Args.parse(arena, catalog.TOOLS[@backingInt(catalog.Kind.grep)].schema_json);
    const properties = schema.get("properties") orelse return error.TestUnexpectedResult;
    const literal = properties.object.get("literal") orelse return error.TestUnexpectedResult;
    const kind = literal.object.get("type") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("boolean", kind.string);
}

fn disk(fixture: *Fixture, path: []const u8) ![]const u8 {
    return fixture.tmp.dir.readFileAlloc(
        testing.io,
        path,
        fixture.arena_state.allocator(),
        .limited(1 << 20),
    );
}

fn expect_edit_text(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("expected substring {q}, got {q}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

// no reference test: git grep 'old (exact file bytes' at a0301b53d.
test "harness edit: exact indentation hint uses only a unique original disk span" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const original = "\t\tanchor(\"file\")\n";
    try fixture.put("f.txt", original);
    const miss = try fixture.call(edit,
        \\{"path":"f.txt","old":"\t\t\tanchor(\"file\")\n","new":"x"}
    , false);
    try testing.expect(miss.failed);
    try expect_edit_text(
        miss.text,
        "\nold (exact file bytes, Lua string): \"\\t\\tanchor(\\\"file\\\")\\n\"\n",
    );
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));

    const batch = try fixture.call(edit,
        \\{"path":"f.txt","edits":[{"old":"\t\t","new":" "},
    ++
        \\{"old":"\t\t\tanchor(\"file\")","new":"x"}]}
    , false);
    try testing.expect(batch.failed);
    try expect_edit_text(
        batch.text,
        "\nold (exact file bytes, Lua string): \"\\t\\tanchor(\\\"file\\\")\"\n",
    );
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));

    const ambiguous = original ++ "    anchor(\"file\")\n";
    try fixture.put("f.txt", ambiguous);
    const repeated = try fixture.call(edit,
        \\{"path":"f.txt","old":"\t\t\tanchor(\"file\")","new":"x"}
    , false);
    try testing.expect(repeated.failed);
    try testing.expect(std.mem.find(u8, repeated.text, "old (exact file bytes") == null);
    try testing.expectEqualStrings(ambiguous, try disk(&fixture, "f.txt"));

    const regular = try fixture.call(edit,
        \\{"path":"f.txt","old":"not in file","new":"x"}
    , false);
    try testing.expect(regular.failed);
    try testing.expectEqualStrings(
        "edit 1: old not found in f.txt (it must match exactly, whitespace included). " ++
            "Original disk context (earlier edits in this batch were not applied): " ++
            "No line of old is in the file: read the file again. " ++
            "Nothing from this call was written to the target file.",
        regular.text,
    );

    const arena = fixture.arena_state.allocator();
    const full = try resolve(arena, &fixture.context, "f.txt");
    var target = try write_target.open(arena, testing.io, full);
    defer target.deinit(testing.io);
    var stamp: ?Stamp = null;
    const snapshot = try load_stamped(arena, &fixture.context, full, FILE_BYTES_MAX, &stamp);
    try testing.expect(
        edit_snapshot_matches(arena, &fixture.context, &target, full, snapshot, stamp),
    );
    try fixture.put("f.txt", " " ++ ambiguous[1..]);
    try testing.expect(
        !edit_snapshot_matches(arena, &fixture.context, &target, full, snapshot, stamp),
    );
    try fixture.tmp.dir.deleteFile(testing.io, "f.txt");
    try testing.expect(
        !edit_snapshot_matches(arena, &fixture.context, &target, full, snapshot, stamp),
    );
}

test "harness files: default admission stays within the base file cost" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.txt", "first needle\n");
    const Probe = struct {
        threadlocal var opens: usize = 0;
        threadlocal var stats: usize = 0;
        threadlocal var paths: usize = 0;

        // Count successful opens at close: the no-follow opener can use a native OS call.
        fn files(p: ?*anyopaque, handles: []const Io.File) void {
            opens += handles.len;
            testing.io.vtable.fileClose(p, handles);
        }

        fn dirs(p: ?*anyopaque, handles: []const Io.Dir) void {
            opens += handles.len;
            testing.io.vtable.dirClose(p, handles);
        }

        fn stat(p: ?*anyopaque, f: Io.File) Io.File.StatError!Io.File.Stat {
            stats += 1;
            return testing.io.vtable.fileStat(p, f);
        }

        fn dir_stat(p: ?*anyopaque, d: Io.Dir) Io.Dir.StatError!Io.Dir.Stat {
            stats += 1;
            return testing.io.vtable.dirStat(p, d);
        }

        fn name_stat(
            p: ?*anyopaque,
            d: Io.Dir,
            name: []const u8,
            opts: Io.Dir.StatFileOptions,
        ) Io.Dir.StatFileError!Io.File.Stat {
            stats += 1;
            return testing.io.vtable.dirStatFile(p, d, name, opts);
        }

        fn path(p: ?*anyopaque, f: Io.File, buf: []u8) Io.File.RealPathError!usize {
            paths += 1;
            return testing.io.vtable.fileRealPath(p, f, buf);
        }

        fn name_path(
            p: ?*anyopaque,
            d: Io.Dir,
            name: []const u8,
            buf: []u8,
        ) Io.Dir.RealPathFileError!usize {
            paths += 1;
            return testing.io.vtable.dirRealPathFile(p, d, name, buf);
        }

        fn clear() void {
            opens = 0;
            stats = 0;
            paths = 0;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileClose = Probe.files;
    vtable.dirClose = Probe.dirs;
    vtable.fileStat = Probe.stat;
    vtable.dirStat = Probe.dir_stat;
    vtable.dirStatFile = Probe.name_stat;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const args = "{\"path\":\"src\",\"pattern\":\"needle\"}";
    Probe.clear();
    const one = try fixture.search(grep, args, false);
    try testing.expect(std.mem.find(u8, one.text, "first needle") != null);
    const opens = Probe.opens;
    const stats = Probe.stats;
    const paths = Probe.paths;
    try fixture.put("src/b.txt", "second needle\n");
    Probe.clear();
    const two = try fixture.search(grep, args, false);
    try testing.expect(std.mem.find(u8, two.text, "second needle") != null);
    // e0145fb7: walk_until and search_admits each resolve and lstat the added name.
    // load_stamped opens it once and checks its stat before and after the load.
    const BASE_GREP_OPENS = 1;
    const BASE_GREP_STATS = 2 + 2;
    const BASE_GREP_PATHS = 2;
    try testing.expect(Probe.opens - opens <= BASE_GREP_OPENS);
    try testing.expect(Probe.stats - stats <= BASE_GREP_STATS);
    try testing.expect(Probe.paths - paths <= BASE_GREP_PATHS);
    Probe.clear();
    const read_result = try fixture.call(read, "{\"path\":\"src/a.txt\"}", false);
    try testing.expect(std.mem.find(u8, read_result.text, "first needle") != null);
    // e0145fb7: image_refusal and readFileAlloc each open once; neither stamps or resolves.
    const BASE_READ_OPENS = 2;
    const BASE_READ_STATS = 0;
    const BASE_READ_PATHS = 0;
    try testing.expect(Probe.opens <= BASE_READ_OPENS);
    try testing.expectEqual(1, Probe.opens);
    try testing.expect(Probe.stats <= BASE_READ_STATS);
    try testing.expect(Probe.paths <= BASE_READ_PATHS);
}

test "harness files: searches omit a refused descendant and keep the admitted sibling" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    try fixture.put(".docs/visible.zig", "const visible = 123;\n");
    try fixture.put(".docs/private.zig", "const omitted = 123;\n");
    try fixture.put(".docs/.env.sample", "sample = 123\n");
    const Scope = struct {
        denied: []const u8,
        fn check(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ptr));
            return if (std.mem.eql(u8, path, self.denied)) "read refused" else "";
        }
    };
    var scope: Scope = .{
        .denied = try fixture.tmp.dir.realPathFileAlloc(io, ".docs/private.zig", arena),
    };
    fixture.context.search_scope = .{ .context = &scope, .check = Scope.check };
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = try testing.environ.getAlloc(arena, "PATH") });
    for ([_]Searcher.Order{ .builtin, .rg }) |order| {
        // skip: missing rg binary on PATH.
        if (order == .rg and searcher.rg == null) return error.SkipZigTest;
        searcher.set_order(order);
        fixture.context.searcher = &searcher;
        const search: Search = .{ .searcher = &searcher, .stop = .after_ms(io, null, 5000) };
        const result = try grep(arena, &fixture.context, Args.parse(arena,
            \\{"pattern":"123","path":".docs","glob":"*","expand":"none"}
        ), true, search);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(".docs/.env.sample:1:sample = 123\n" ++
            ".docs/visible.zig:1:const visible = 123;\n", result.text);
        try testing.expect(std.mem.find(u8, result.details_json, "omitted") == null);
        const paths = try find(arena, &fixture.context, Args.parse(arena,
            \\{"pattern":"*","path":".docs"}
        ), true, search);
        try testing.expect(std.mem.find(u8, paths.details_json, "private.zig") == null);
        try testing.expect(std.mem.find(u8, paths.details_json, "visible.zig") != null);
        const outline = try fixture.call(read, "{\"path\":\".docs\",\"outline\":true}", false);
        try testing.expect(std.mem.find(u8, outline.text, "omitted") == null);
        try testing.expect(std.mem.find(u8, outline.text, "visible") != null);
        // Two visible matches: check both a cut and a result exactly at the limit.
        for ([_]u32{ 1, 2 }) |limit| {
            const limited = Args.parse(arena, try json(arena, .{
                .pattern = "123",
                .path = ".docs",
                .glob = "*",
                .expand = "none",
                .limit = limit,
            }));
            const limited_find = Args.parse(arena, try json(arena, .{
                .pattern = "*",
                .path = ".docs",
                .limit = limit,
            }));
            const outline_args = "{\"path\":\".docs\",\"outline\":true}";
            for ([_]bool{ false, true }) |structured| {
                const before = try grep(arena, &fixture.context, limited, structured, search);
                const listed = try find(arena, &fixture.context, limited_find, structured, search);
                const defs = try fixture.call(read, outline_args, structured);
                try fixture.tmp.dir.deleteFile(io, ".docs/private.zig");
                const after = try grep(arena, &fixture.context, limited, structured, search);
                const clean = try find(arena, &fixture.context, limited_find, structured, search);
                const visible = try fixture.call(read, outline_args, structured);
                const original = [_]Result{ before, listed, defs };
                for (original, [_]Result{ after, clean, visible }) |left, right| {
                    try testing.expectEqualStrings(right.text, left.text);
                    try testing.expectEqualStrings(right.details_json, left.details_json);
                    try testing.expect(std.mem.find(u8, left.details_json, "dropped") == null);
                }
                try fixture.put(".docs/private.zig", "const omitted = 123;\n");
            }
        }
    }
}

test "harness files: combined invalid search arguments follow validation order" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    inline for (.{ grep, find }) |tool| {
        const nul = try fixture.search(tool,
            \\{"pattern":"","path":"\u0000","limit":0}
        , false);
        try testing.expectEqualStrings("path must not contain NUL bytes", nul.text);
        const limit = try fixture.search(tool,
            \\{"path":"missing","pattern":"","expand":"wrong","limit":0}
        , false);
        try testing.expectEqualStrings(LIMIT_INVALID, limit.text);
        const empty = try fixture.search(tool,
            \\{"path":"missing","pattern":"","expand":"wrong"}
        , false);
        try testing.expectEqualStrings("pattern is empty", empty.text);
    }
    const context = try fixture.search(grep,
        \\{"pattern":"","context":-1,"limit":0,"expand":"wrong"}
    , false);
    try testing.expectEqualStrings("context must be an integer from 0 to 4294967295", context.text);
}

test "harness files: find lists admitted files at the visit limit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    for (0..WALK_FILES_MAX + 1) |i| try fixture.put(try arena.print("file{d:0>5}", .{i}), "");
    const found = try fixture.search(find, "{\"pattern\":\"*\",\"limit\":1}", false);
    const header = "summary: 50000 files in 1 folder\n" ++
        "shown: 1 of 50000 files (limit=50000 shows all)\n\"./\"[1]: ";
    const note = "\nnote: the search stopped at 50000 files\n";
    // Directory order is unspecified. Only one file can be outside the visit limit.
    if (!std.mem.eql(u8, header ++ "file00000" ++ note, found.text))
        try testing.expectEqualStrings(header ++ "file00001" ++ note, found.text);
}

test "harness files: refused directory entries consume the visit budget" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var visits: u32 = 0;
    fixture.context.search_scope = .{ .context = &visits, .check = struct {
        fn refuse(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            if (!std.mem.startsWith(u8, std.fs.path.basename(path), "refused")) return "";
            const count: *u32 = @ptrCast(@alignCast(ptr));
            count.* += 1;
            return "denied";
        }
    }.refuse };
    for (0..WALK_FILES_MAX + 1) |i| try fixture.put(try arena.print("refused{d}", .{i}), "");
    const found = try fixture.search(find, "{\"pattern\":\"*\"}", false);
    const walk_visits = visits;
    visits = 0;
    const root = fixture.context.root;
    const skipped = try skipped_folders(arena, &fixture.context, root, root);
    try testing.expectEqual(WALK_FILES_MAX, walk_visits);
    try testing.expectEqual(FIND_SKIP_VISITS, visits);
    try testing.expectEqual(0, skipped.names.len);
    try testing.expectEqualStrings("note: the search stopped at 50000 files\n", found.text);
}

test "harness files: rg deadline after EOF and folder listing failures reach the caller" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data = "#!/bin/sh\ncase $2 in --files) echo 'rg: listing error' >&2; exit 2;; esac\n" ++
            "exec 1>&- 2>&-; exec sleep 3\n",
    });
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = fixture.context.root, .order = .rg });
    fixture.context.searcher = &searcher;
    const start = Io.Clock.Timestamp.now(io, .awake);
    const rows = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"hit"}
    ), false, .{ .searcher = &searcher, .stop = .after_ms(io, null, 200) });
    try testing.expect(rows.failed);
    try testing.expectEqualStrings(
        "grep stopped at its 120 s limit: narrow the path or the pattern",
        rows.text,
    );
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 2000);
    const args = "{\"path\":\".\",\"outline\":true}";
    const outline = try fixture.call(read, args, false);
    try testing.expect(outline.failed);
    try testing.expectEqualStrings("search failed (exit 2): listing error", outline.text);
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    searcher.set_order(.builtin);
    const canceled = try fixture.call(read, args, false);
    try testing.expect(canceled.failed);
    try testing.expectEqualStrings(catalog.INTERRUPTED, canceled.text);
}

test "harness files: fff covers a search only when it indexes the walked files and no other, and grep skips its binary ones" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put("a.txt", "word\n");
    try fixture.put("src/b.txt", "word\n");
    try fixture.put("head.bin", "a\x00b\n");
    var late_nul: [BINARY_PROBE + 2]u8 = @splat('a');
    late_nul[BINARY_PROBE] = 0;
    try fixture.put("late.bin", &late_nul);
    const files: []const []const u8 = &.{ "a.txt", "src/b.txt" };
    const all: []const fff.IndexedFile = &.{
        .{ .path = "a.txt", .binary = false },
        .{ .path = "src/b.txt", .binary = false },
        .{ .path = "x.txt", .binary = false },
    };
    try testing.expect(try fff_covered(arena, testing.io, root, files, all[0..2]));
    // A walked file the index lacks.
    try testing.expect(!try fff_covered(arena, testing.io, root, files, all[0..1]));
    // An indexed file the walk does not keep (an ignore rule fff does not follow).
    try testing.expect(!try fff_covered(arena, testing.io, root, files, all));
    // An indexed file in a folder the walk skips: the walk's folder rules drop it from fff's
    // answer too.
    const skipped: []const fff.IndexedFile = &.{
        all[0],
        all[1],
        .{ .path = "node_modules/m.txt", .binary = false },
        .{ .path = ".hidden/c.txt", .binary = false },
    };
    try testing.expect(try fff_covered(arena, testing.io, root, files, skipped));
    // A binary file grep skips too: a NUL in its first bytes.
    const head: []const fff.IndexedFile = &.{.{ .path = "head.bin", .binary = true }};
    try testing.expect(try fff_covered(arena, testing.io, root, &.{"head.bin"}, head));
    // A binary file grep reads: its NUL comes after the first BINARY_PROBE bytes.
    const late: []const fff.IndexedFile = &.{.{ .path = "late.bin", .binary = true }};
    try testing.expect(!try fff_covered(arena, testing.io, root, &.{"late.bin"}, late));
    // No file: nothing to cover.
    try testing.expect(try fff_covered(arena, testing.io, root, &.{}, &.{}));
}

test "harness files: a cancel and the deadline stop grep and find" {
    // reference: src/harness/search_cancel_test.odin:54 (pre-canceled grep).
    // Exact grep text: src/harness/search.odin:346. Find and the clock deadline are Zig checks.
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.zig", "fn main() void {}\n");
    var flag: std.atomic.Value(bool) = .init(true);
    const canceled: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const grep_canceled = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\"}"),
        false,
        canceled,
    );
    try testing.expect(grep_canceled.failed);
    try testing.expectEqualStrings("search cancelled", grep_canceled.text);
    const find_canceled = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\"}"),
        false,
        canceled,
    );
    try testing.expect(find_canceled.failed);
    const passed: Search = .{ .stop = .{ .io = testing.io, .deadline = .fromNow(
        testing.io,
        .{ .raw = .fromMilliseconds(-1), .clock = .awake },
    ) } };
    const grep_late = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\"}"),
        false,
        passed,
    );
    try testing.expect(grep_late.failed);
    try testing.expect(std.mem.startsWith(u8, grep_late.text, "grep stopped at its 120 s limit"));
}

test "harness files: a backend's files get the walk's order and folder rules" {
    var files: [6][]const u8 = .{
        "src/deep/d.zig",
        "b.txt",
        "src/a.zig",
        "a.txt",
        "src/b/c.zig",
        "src/c.zig",
    };
    std.mem.sort([]const u8, &files, {}, walk_order);
    try testing.expectEqualStrings("a.txt", files[0]);
    try testing.expectEqualStrings("b.txt", files[1]);
    try testing.expectEqualStrings("src/a.zig", files[2]);
    try testing.expectEqualStrings("src/c.zig", files[3]);
    try testing.expectEqualStrings("src/b/c.zig", files[4]);
    try testing.expectEqualStrings("src/deep/d.zig", files[5]);
    try testing.expect(walk_leaves_out(".git/config"));
    try testing.expect(walk_leaves_out("src/node_modules/x.js"));
    try testing.expect(walk_leaves_out(".env"));
    try testing.expect(walk_leaves_out("src/.env"));
    try testing.expect(!walk_leaves_out("src/a.zig"));
}

test "harness files: a wide grep prints a hit map and spills its list" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var body: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "a", "b" }) |name| {
        try body.print(arena, "def {s}():\n", .{name});
        for (0..10) |_| try body.appendSlice(arena, "    x = hit + 1\n");
    }
    for ([_][]const u8{ "w/a.py", "w/b.py", "w/c.py" }) |path| try fixture.put(path, body.items);
    try fixture.put("w/n.txt", "hit\nzap\n");
    const spill_dir = try std.fs.path.join(arena, &.{ fixture.context.root, "out" });
    var spill: Spill = .{ .io = testing.io, .dir = spill_dir };
    const spill_file = try std.fs.path.join(arena, &.{ spill_dir, "c1_3-1f.txt" });
    const wide = [_][]const u8{
        \\{"pattern":"hit|zap|qux","path":"w"}
        ,
        \\{"pattern":"hit|zap|qux","path":"w","expand":"none"}
        ,
    };
    for (wide) |args| {
        fixture.context.spill = &spill;
        fixture.context.spill_file = spill_file;
        const got = try fixture.search(grep, args, false);
        fixture.context.spill = null;
        fixture.context.spill_file = "";
        const list = try fixture.search(grep, args, false);
        try testing.expect(!got.failed);
        const hits_file = try std.fs.path.join(arena, &.{ spill_dir, "c1_3-1f-hits.txt" });
        try testing.expectEqualStrings(try arena.print(
            "[hit map: 62 hit lines in 4 files, more than 40: per file its hits, each enclosing " ++
                "definition with its lines and hit lines, the first 3 hits. Every hit line: {s} " ++
                "(read or grep it), or narrow the pattern or path]\n" ++
                "w/a.py: 20 hits\n  a 1-11: 2 3 4 5 6 7 8 9 10 11\n" ++
                "  b 12-22: 13 14 15 16 17 18 19 20 21 22\n" ++
                "  2: x = hit + 1\n  3: x = hit + 1\n  4: x = hit + 1\n" ++
                "w/b.py: 20 hits\n  a 1-11: 2 3 4 5 6 7 8 9 10 11\n" ++
                "  b 12-22: 13 14 15 16 17 18 19 20 21 22\n" ++
                "  2: x = hit + 1\n  3: x = hit + 1\n  4: x = hit + 1\n" ++
                "w/c.py: 20 hits\n  a 1-11: 2 3 4 5 6 7 8 9 10 11\n" ++
                "  b 12-22: 13 14 15 16 17 18 19 20 21 22\n" ++
                "  2: x = hit + 1\n  3: x = hit + 1\n  4: x = hit + 1\n" ++
                "w/n.txt: 2 hits\n  (no definition): 1 2\n  1: hit\n  2: zap\n",
            .{hits_file},
        ), got.text);
        const whole =
            try Io.Dir.cwd().readFileAlloc(testing.io, hits_file, arena, .limited(1 << 20));
        try testing.expectEqualStrings(list.text, whole);
        try testing.expectEqual(60, std.mem.count(u8, whole, "hit + 1"));
        try testing.expect(std.mem.find(u8, whole, "zap") != null);
        try Io.Dir.cwd().deleteFile(testing.io, hits_file);
    }
    // Narrow, one pattern, literal, list=true, structured: the list, as with no spill file, and
    // no new spill file.
    const keep = [_][]const u8{
        \\{"pattern":"hit|zap|qux","path":"w/n.txt"}
        ,
        \\{"pattern":"hit","path":"w","expand":"none"}
        ,
        \\{"pattern":"hit|zap|qux","path":"w","literal":true}
        ,
        \\{"pattern":"hit|zap|qux","path":"w","list":true,"expand":"none"}
        ,
    };
    for (keep) |args| {
        fixture.context.spill = &spill;
        fixture.context.spill_file = spill_file;
        const got = try fixture.search(grep, args, false);
        fixture.context.spill = null;
        fixture.context.spill_file = "";
        const list = try fixture.search(grep, args, false);
        try testing.expect(!got.failed);
        try testing.expect(std.mem.find(u8, got.text, "[hit map") == null);
        try testing.expectEqualStrings(list.text, got.text);
    }
    fixture.context.spill = &spill;
    fixture.context.spill_file = spill_file;
    const structured = try fixture.search(grep, wide[0], true);
    fixture.context.spill_file = "";
    try testing.expect(std.mem.find(u8, structured.text, "[hit map") == null);
    // Only the two wide calls wrote a hit list; each was removed above.
    var folder = try Io.Dir.cwd().openDir(testing.io, spill_dir, .{ .iterate = true });
    defer folder.close(testing.io);
    var entries = folder.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));
    // No spill file: the list with all 60 hits.
    fixture.context.spill = null;
    const no_spill = try fixture.search(grep, wide[0], false);
    try testing.expect(std.mem.find(u8, no_spill.text, "[hit map") == null);
    try testing.expectEqual(60, std.mem.count(u8, no_spill.text, "hit + 1"));
    const cases = [_]struct { pattern: []const u8, count: u32 }{
        .{ .pattern = "a|b|c", .count = 3 },
        .{ .pattern = "Usage\\{|usage = \\{", .count = 2 },
        .{ .pattern = "(a|b)|c", .count = 2 },
        .{ .pattern = "[|]x", .count = 1 },
        .{ .pattern = "a\\|b", .count = 1 },
        .{ .pattern = "word", .count = 1 },
    };
    for (cases) |case| try testing.expectEqual(case.count, grep_alternatives(case.pattern));
}

test "harness files: a grep with no match names the lines ignoreCase=true finds" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.odin", "Parse_Args :: struct {}\nparse_Args :: 1\nx := 12\n");
    try fixture.put("src/b.txt", "PARSE_ARGS\n");
    const cases = [_]struct { args: []const u8, text: []const u8 }{
        .{
            .args = "{\"pattern\":\"parse_args\",\"path\":\"src/a.odin\"}",
            .text = "No matches. With ignoreCase=true: 2 lines, the first " ++
                "1:Parse_Args :: struct {}",
        },
        .{
            .args = "{\"pattern\":\"parse_args\",\"path\":\"src\",\"glob\":\"*.txt\"}",
            .text = "No matches. With ignoreCase=true: 1 line, the first src/b.txt:1:PARSE_ARGS",
        },
        .{
            .args = "{\"pattern\":\"Parse_ArgsX\",\"path\":\"src\",\"ignoreCase\":true}",
            .text = "No matches",
        },
        .{ .args = "{\"pattern\":\"13\",\"path\":\"src\"}", .text = "No matches" },
        .{ .args = "{\"pattern\":\"nothing_here\",\"path\":\"src\"}", .text = "No matches" },
        .{
            .args = "{\"pattern\":\"a|b\",\"path\":\"src\",\"literal\":true}",
            .text = "No matches. " ++ LITERAL_HINT,
        },
        .{
            .args = "{\"pattern\":\"x\",\"path\":\"src\",\"glob\":\"*.py\"}",
            .text = "No matches. No file under src matches glob \"*.py\": widen the glob or " ++
                "drop it.",
        },
    };
    for (cases) |case| {
        const result = try fixture.search(grep, case.args, false);
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expect(!result.failed);
    }
}

test "harness files: a find pattern and a grep glob keep hidden and ignored matches" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put(".gitignore", "*.log\nbuild/\n");
    for ([_][]const u8{
        ".git/HEAD",     ".git/x.log",   "a.log",               "build/b.txt",
        ".hidden/c.txt", "src/main.zig", ".ymir/settings.json", ".ymir/local/project.json",
    }) |path| try fixture.put(path, "word\n");
    const Case = struct { find: bool, args: []const u8, text: []const u8 };
    const cases = [_]Case{
        // An ignored file the pattern matches; `.git` stays out.
        .{
            .find = true,
            .args = "{\"pattern\":\"*.log\"}",
            .text = "summary: 1 file in 1 folder\n\"./\"[1]: a.log\n",
        },
        // A pattern that matches every folder enters hidden and ignored ones, not .git or
        // .ymir/local.
        .{
            .find = true,
            .args = "{\"pattern\":\"**/*\"}",
            .text = "summary: 7 files in 6 folders\n\"./\"[2]: .gitignore,a.log\n" ++
                "\".hidden/\"[1]: c.txt\n\".ymir/local/\"[1]: project.json\n" ++
                "\".ymir/\"[1]: settings.json\n\"build/\"[1]: b.txt\n" ++
                "\"src/\"[1]: main.zig\n",
        },
        // A folder the pattern does not match keeps the walk's rules.
        .{ .find = true, .args = "{\"pattern\":\"*.txt\"}", .text = "No files. find skips " ++
            "hidden and ignored folders; here it skipped .hidden/, .ymir/, build/. List one " ++
            "with grep{path=\".hidden\"} or read a direct path." },
        // A negated pattern is no override: it leaves out what it matches from the walk's files.
        .{
            .find = true,
            .args = "{\"pattern\":\"!*.log\"}",
            .text = "summary: 1 file in 1 folder\n\"src/\"[1]: main.zig\n",
        },
        .{
            .find = true,
            .args = "{\"pattern\":\"!src\"}",
            .text = "No files. find skips hidden and ignored folders; here it skipped .hidden/, " ++
                ".ymir/, build/. List one with grep{path=\".hidden\"} or read a direct path.",
        },
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"glob\":\"*.log\",\"expand\":\"none\"}",
            .text = "a.log:1:word\n",
        },
        // grep keeps only .git out: ymir's state is searched as rg does.
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"glob\":\"*\",\"expand\":\"none\"}",
            .text = ".hidden/c.txt:1:word\n.ymir/local/project.json:1:word\n" ++
                ".ymir/settings.json:1:word\na.log:1:word\nbuild/b.txt:1:word\n" ++
                "src/main.zig:1:word\n",
        },
        // No glob: the walk's rules alone.
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"expand\":\"none\"}",
            .text = "src/main.zig:1:word\n",
        },
        // A hidden start folder or file is searched; a hidden name under it stays out.
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"path\":\".ymir\",\"expand\":\"none\"}",
            .text = ".ymir/local/project.json:1:word\n.ymir/settings.json:1:word\n",
        },
    };
    for (cases) |case| {
        const result = if (case.find)
            try fixture.search(find, case.args, false)
        else
            try fixture.search(grep, case.args, false);
        testing.expectEqualStrings(case.text, result.text) catch |err| {
            std.debug.print("args {s}\n", .{case.args});
            return err;
        };
    }
    const matched = try walk_matching(arena, &fixture.context, fixture.context.root, "**/*");
    var listed: std.ArrayList(u8) = .empty;
    for (matched.files.items) |file| try listed.print(arena, "{s};", .{file});
    try testing.expectEqualStrings(".gitignore;a.log;.hidden/c.txt;.ymir/settings.json;" ++
        ".ymir/local/project.json;build/b.txt;src/main.zig;", listed.items);
}

test "harness files: unix socket and device reads refuse without opening" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var sock_buf: [128]u8 = undefined;
    const sock_rel = try std.mem.print(&sock_buf, ".zig-cache/tmp/{s}/s.sock", .{tmp.sub_path});
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..sock_rel.len], sock_rel);
    const sock = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    try testing.expect(sock >= 0);
    defer _ = std.c.close(sock);
    const bound = std.c.bind(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un));
    try testing.expectEqual(@as(c_int, 0), bound);

    const Probe = struct {
        var opens: usize = 0;

        fn open(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (std.mem.endsWith(u8, path, "/s.sock") or std.mem.eql(u8, path, "/dev/null"))
                opens += 1;
            return testing.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    Probe.opens = 0;
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = Probe.open;
    io.vtable = &vtable;

    const context: Context = .{ .io = io, .root = root };
    const res = try read(arena, &context, Args.parse(arena, "{\"path\":\"s.sock\"}"), false);
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "not a regular file") != null);
    try testing.expectEqual(@as(usize, 0), Probe.opens);
    try testing.expectError(error.NotRegularFile, open_regular_file(io, "/dev/null"));
    try testing.expectEqual(@as(usize, 0), Probe.opens);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "harness files: denied FIFO gets io refusal without opening; 0444 and locked read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const fifo_full = try arena.print("{s}/denied.fifo", .{root});
    const fifo_z = try std.posix.toPosixPath(fifo_full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo_z, 0o600));

    const Deny = struct {
        var opens: usize = 0;
        var accesses: usize = 0;

        fn access(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.AccessOptions,
        ) Io.Dir.AccessError!void {
            if (std.mem.endsWith(u8, path, "/denied.fifo")) {
                accesses += 1;
                return error.AccessDenied;
            }
            return testing.io.vtable.dirAccess(ctx, dir, path, opts);
        }

        fn open(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (std.mem.endsWith(u8, path, "/denied.fifo")) {
                opens += 1;
                return error.AccessDenied;
            }
            return testing.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    Deny.opens = 0;
    Deny.accesses = 0;
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.dirAccess = Deny.access;
    vtable.dirOpenFile = Deny.open;
    io.vtable = &vtable;

    const denied_ctx: Context = .{ .io = io, .root = root };
    const denied_args = Args.parse(arena, "{\"path\":\"denied.fifo\"}");
    const denied = try read(arena, &denied_ctx, denied_args, false);
    try testing.expect(denied.failed);
    try testing.expect(std.mem.find(u8, denied.text, "Permission_Denied") != null);
    try testing.expect(std.mem.find(u8, denied.text, "not a regular file") == null);
    try testing.expectEqual(@as(usize, 0), Deny.opens);
    try testing.expectEqual(@as(usize, 1), Deny.accesses);

    // A read-only (0444) file and an exclusively locked file both read without holding a lock.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ro.txt", .data = "readonly\n" });
    const ro_full = try arena.print("{s}/ro.txt", .{root});
    const ro_z = try std.posix.toPosixPath(ro_full);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(&ro_z, 0o444));
    defer _ = std.c.chmod(&ro_z, 0o600);

    const normal_ctx: Context = .{ .io = testing.io, .root = root };
    const ro_res = try read(arena, &normal_ctx, Args.parse(arena, "{\"path\":\"ro.txt\"}"), false);
    try testing.expect(!ro_res.failed);
    try testing.expect(std.mem.find(u8, ro_res.text, "readonly") != null);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "locked.txt", .data = "locked\n" });
    const held = try tmp.dir.openFile(testing.io, "locked.txt", .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer held.close(testing.io);
    const lock_res = try read(
        arena,
        &normal_ctx,
        Args.parse(arena, "{\"path\":\"locked.txt\"}"),
        false,
    );
    try testing.expect(!lock_res.failed);
    try testing.expect(std.mem.find(u8, lock_res.text, "locked") != null);

    const opened = try open_regular_file(testing.io, ro_full);
    defer opened.close(testing.io);
    const exclusive = try tmp.dir.openFile(testing.io, "ro.txt", .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    exclusive.close(testing.io);
}

test "files G03: fast literal scanner matches line oracle across edge cases and seeded random" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const Cases = struct {
        fn check(
            mem: *std.heap.ArenaAllocator,
            bytes: []const u8,
            needle: []const u8,
        ) !void {
            _ = mem.reset(.retain_capacity);
            const scratch = mem.allocator();
            var oracle_matcher: Matcher = .{ .literal = needle, .ignore_case = false };
            var oracle_lines: std.ArrayList([]const u8) = .empty;
            var oracle_matches: std.ArrayList(Match) = .empty;
            try scan_lines_matcher(
                scratch,
                scratch,
                bytes,
                &oracle_matcher,
                &oracle_lines,
                &oracle_matches,
            );

            var fast_lines: std.ArrayList([]const u8) = .empty;
            var fast_matches: std.ArrayList(Match) = .empty;
            try scan_lines_literal(scratch, bytes, needle, &fast_lines, &fast_matches);

            try testing.expectEqual(oracle_matches.items.len, fast_matches.items.len);
            for (oracle_matches.items, fast_matches.items) |want, got| {
                try testing.expectEqual(want.index, got.index);
                try testing.expectEqual(want.column, got.column);
            }
            if (oracle_matches.items.len == 0) {
                // Non-matching files must be skipped before any line splitting.
                try testing.expectEqual(@as(usize, 0), fast_lines.items.len);
            } else {
                try testing.expectEqual(oracle_lines.items.len, fast_lines.items.len);
                for (oracle_lines.items, fast_lines.items) |want_line, got_line| {
                    try testing.expectEqualStrings(want_line, got_line);
                }
            }
        }
    };

    const fixed = [_]struct { bytes: []const u8, needle: []const u8 }{
        .{ .bytes = "", .needle = "abc" },
        .{ .bytes = "\n\n\n", .needle = "abc" },
        .{ .bytes = "no hit here\nsecond line\n", .needle = "needle" },
        .{ .bytes = "needle", .needle = "needle" },
        .{ .bytes = "xxneedle yyneedle\nneedle\nzzneedle", .needle = "needle" },
        .{ .bytes = "line1\r\nhit_crlf\r\nline3\r\n", .needle = "hit_crlf" },
        .{ .bytes = "prefix café_λ_hit suffix\nplain\ncafé_λ_hit", .needle = "café_λ_hit" },
        .{ .bytes = "CaseMismatch\nEXACT_MATCH\n", .needle = "EXACT_MATCH" },
    };
    for (fixed) |c| try Cases.check(&arena_state, c.bytes, c.needle);

    var prng = std.Random.DefaultPrng.init(0x5eed_603_c0de);
    const rand = prng.random();
    const alphabet = "ab\n\rc\xc3\xa9 ";
    var buf: [512]u8 = undefined;
    var needle_buf: [6]u8 = undefined;
    for (0..200) |_| {
        const doc_len = rand.uintLessThan(usize, buf.len);
        for (buf[0..doc_len]) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        const needle_len = 1 + rand.uintLessThan(usize, needle_buf.len);
        for (needle_buf[0..needle_len]) |*b| {
            var ch = alphabet[rand.uintLessThan(usize, alphabet.len)];
            if (ch == '\n') ch = 'a';
            b.* = ch;
        }
        try Cases.check(&arena_state, buf[0..doc_len], needle_buf[0..needle_len]);
    }
}

test "harness files: glob_keeps supports comma-separated globs with exclusions" {
    try testing.expect(glob_keeps("*.odin,!*_test.odin", "src/agent/adapter.odin"));
    try testing.expect(!glob_keeps("*.odin,!*_test.odin", "src/agent/adapter_test.odin"));
    try testing.expect(!glob_keeps("*.odin,!*_test.odin", "src/agent/readme.md"));
    try testing.expect(glob_keeps("*.zig,*.odin,!*_test.*", "src/main.zig"));
    try testing.expect(glob_keeps("*.zig,*.odin,!*_test.*", "src/main.odin"));
    try testing.expect(!glob_keeps("*.zig,*.odin,!*_test.*", "src/main_test.zig"));
    try testing.expect(glob_keeps("!*_test.odin", "src/agent/adapter.odin"));
    try testing.expect(!glob_keeps("!*_test.odin", "src/agent/adapter_test.odin"));
}
