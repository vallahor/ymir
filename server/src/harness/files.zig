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
const rules = @import("../policy/rules.zig");
const read_defs = @import("read_defs.zig");
const Finder = @import("../scout/finder.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const missing_path = @import("missing.zig");
const hit_role = @import("hit_role.zig");
const edit_match = @import("edit_match.zig");
const outcome_pieces = @import("outcome_pieces.zig");
const line_diff = @import("line_diff.zig");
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
/// The most lines and bytes of one raw page (`raw=true` with `offset`): lines(path) and
/// jsonl(path) read a file of any size page by page.
pub const RAW_PAGE_LINES_MAX: u32 = 1_000_000;
/// A page fits the 1 MiB of a script's whole read, with 64 bytes of room for its fields.
pub const RAW_PAGE_BYTES_MAX: usize = (1 << 20) - 64;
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
pub const GREP_FILE_BYTES_MAX: usize = 4 << 20;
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
    /// Policy gate for path-query read checks; outlives the search call. Null skips filtering.
    policy_gate: ?*PolicyGate = null,
    /// Pre-resolved and policy-checked path query from the caller; avoids a second parse.
    path_query: ?PathQuery = null,
};

const PolicyGate = @import("../policy/gate.zig");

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
    // The full read policy. A search must not ask for a grant for a descendant.
    search_scope: ?LibraryRoots.ReadScope = null,
    policy_gate: ?*PolicyGate = null,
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
    /// Policy-checked write target borrowed for the call; null when called unbound.
    write_target: ?WriteTarget = null,
    /// When `.required`, a policy gate ran and native writes refuse if `write_target` is null.
    bound_mode: write_target.BoundMode = .optional,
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
    return fail(arena, "{s} is {d} bytes, over the {d} of read_all, nothing read: stream it " ++
        "with for l, n in lines(path) do ... end (any size), or page it with tools.read{{path=" ++
        "..., offset=N, limit=M}}", .{ shown_path, size, RAW_BYTES_MAX });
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
            const end = pos + (std.mem.findScalar(u8, bytes[pos..], '\n') orelse count - pos);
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

/// The last canonical directory used by this grep. Never keep a candidate's scratch slice.
const SearchParent = struct {
    handle: ?Io.Dir = null,
    path: [confine.PATH_BYTES_MAX]u8 = undefined,
    len: usize = 0,

    fn close(parent: *SearchParent, io: Io) void {
        if (parent.handle) |dir| dir.close(io);
        parent.handle = null;
    }

    fn has(parent: *const SearchParent, dir: []const u8) bool {
        return parent.handle != null and std.mem.eql(u8, parent.path[0..parent.len], dir);
    }
};

const SearchOpenError = LoadError || error{WrongObject};

fn open_search(
    arena: std.mem.Allocator,
    context: *const Context,
    roots: ?*const PolicyGate.ReadRoots,
    full: []const u8,
    held: *SearchParent,
) SearchOpenError!Io.File {
    if (context.library_root != null) {
        _ = try search_path(arena, context, roots, full) orelse return error.WrongObject;
        return open_read(arena, context, full);
    }
    const dir = std.fs.path.dirname(full) orelse return error.WrongObject;
    // A no-follow child of this canonical parent can only be admitted under its own name.
    const real = if (held.has(dir)) blk: {
        if (!try canonical_search_admits(arena, context, roots, full))
            return error.WrongObject;
        break :blk full;
    } else try search_path(arena, context, roots, full) orelse return error.WrongObject;
    const canonical = std.fs.path.dirname(real) orelse return error.WrongObject;
    if (!held.has(canonical)) {
        held.close(context.io);
        held.handle = confine.open_absolute_dir(context.io, canonical) catch
            return error.WrongObject;
        assert(canonical.len <= held.path.len);
        @memcpy(held.path[0..canonical.len], canonical);
        held.len = canonical.len;
    }
    const parent = held.handle.?;
    const entry = confine.open_child(context.io, parent, std.fs.path.basename(real)) catch |err|
        switch (err) {
            error.Skipped => return error.WrongObject,
            else => return confine_error(err),
        };
    const file = switch (entry) {
        .file => |file| file,
        .folder => |folder| {
            folder.close(context.io);
            return error.WrongObject;
        },
    };
    errdefer file.close(context.io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = file.realPath(context.io, &buffer) catch return error.WrongObject;
    checked_path(arena, buffer[0..len], real) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.WrongObject,
    };
    return file;
}

pub const OutlineFile = struct { path: []const u8, data: []const u8 };

/// Use the search policy and the same admitted handle for the outline's reads.
pub fn outline_file(
    arena: std.mem.Allocator,
    context: *const Context,
    path: []const u8,
    bytes_max: u32,
) error{OutOfMemory}!?OutlineFile {
    if (context.stop) |stop| if (stop.load(.acquire)) return null;
    if (std.mem.findScalar(u8, path, 0) != null) return null;
    const roots = try search_roots(arena, context);
    const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(arena, &.{ context.root, path });
    var parent: SearchParent = .{};
    defer parent.close(context.io);
    const file = open_search(arena, context, if (roots) |*memo| memo else null, full, &parent) catch |err| switch (err) {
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

fn checked_path(
    arena: std.mem.Allocator,
    actual: []const u8,
    expected: []const u8,
) LoadError!void {
    const normalized = platform_paths.display_path(arena, .native, actual) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AccessDenied,
        };
    defer arena.free(normalized);
    if (!std.mem.eql(u8, expected, normalized)) return error.AccessDenied;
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
    const root = context.library_root orelse return open_regular_file(context.io, full);
    const rel = LibraryRoots.relative(root, full) orelse return error.AccessDenied;
    try admitted(arena, context, full);
    const base = context.library_handle orelse return error.AccessDenied;
    const opened = confine.open_entry(context.io, base, rel) catch |err| return confine_error(err);
    return switch (opened) {
        .file => |file| blk: {
            errdefer file.close(context.io);
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const size = file.realPath(context.io, &buffer) catch return error.AccessDenied;
            try checked_path(arena, buffer[0..size], full);
            break :blk file;
        },
        .folder => |folder| blk: {
            folder.close(context.io);
            break :blk error.IsDir;
        },
    };
}

pub fn open_folder(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) LoadError!Io.Dir {
    const io = context.io;
    const root = context.library_root orelse return Io.Dir.cwd().openDir(io, full, .{
        .iterate = true,
    });
    const rel = LibraryRoots.relative(root, full) orelse return error.AccessDenied;
    try admitted(arena, context, full);
    const base = context.library_handle orelse return error.AccessDenied;
    const dir = confine.open_dir(io, base, rel) catch |err| return confine_error(err);
    errdefer dir.close(io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const size = dir.realPath(io, &buffer) catch return error.AccessDenied;
    try checked_path(arena, buffer[0..size], full);
    return dir;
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
    return fail(arena, "{s} is a folder, not a file: list it with ls{{path=...}} or " ++
        "find{{pattern=\"dir/**/*.ext\"}}", .{path});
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
    const bytes = hit orelse load_opened_with_size(
        arena,
        context,
        full,
        file,
        max,
        if (with_nav) &stamp else null,
        probe_stat,
        if (raw or structured) .known else .zero_is_unknown,
    ) catch |err| switch (err) {
        error.StreamTooLong, error.FileTooBig => return if (raw)
            raw_too_big(arena, context, full, shown_path)
        else
            file_error(arena, shown_path, err),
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
    var text_bytes: usize = 0;
    var long_lines: u32 = 0;
    var cut = false;
    var index: u32 = first - 1;
    while (index < total and shown.items.len < limit and !cut) : (index += 1) {
        var line = all.items[index];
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
    long_lines: u32,
    cut: bool,
) Io.Writer.Error!void {
    if (clamped) try w.print(
        "[offset {d} clamped: the file has {d} lines; its last lines follow]\n",
        .{ offset, total },
    );
    try model_text.read_as(w, shown_path, quote_by, first, total, lines);
    if (long_lines > 0) try w.print(
        "[{d} long lines cut at {d} bytes; codemode read_all(path) gives the exact bytes]\n",
        .{ long_lines, LINE_BYTES_MAX },
    );
    const last = first + @as(u32, @intCast(lines.len)) -| 1;
    if (cut) try w.print(
        "[output cut at {d} bytes; read on with offset={d}]\n",
        .{ READ_TEXT_MAX, last + 1 },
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

pub fn write(
    arena: std.mem.Allocator,
    context: *const Context,
    args: Args,
    structured: bool,
) error{OutOfMemory}!Result {
    if (try write_edit_problem(arena, args, .write)) |problem|
        return fail(arena, "invalid write arguments: {s}", .{problem});
    const path = args.string("path").?;
    const content = args.string("content").?;
    if (content.len > FILE_BYTES_MAX)
        return fail(arena, "content is larger than {d} MiB", .{FILE_BYTES_MAX >> 20});
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    var active = ActiveTarget.acquire(arena, context, full) catch |err|
        return file_error(arena, shown_path, err);
    defer active.deinit(context.io);
    var parent = active.target.prepare_write(context.io) catch |err|
        return file_error(arena, shown_path, err);
    defer parent.deinit(context.io);
    var existed = false;
    var old: []const u8 = "";
    if (structured) {
        if (write_target.open_read_nofollow_in(
            context.io,
            parent.dir,
            active.target.leaf,
        )) |opened| {
            defer opened.file.close(context.io);
            existed = true;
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
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.SymLinkLeaf, error.IsDir, error.NotRegularFile => return file_error(
                arena,
                shown_path,
                err,
            ),
            else => {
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
    write_target.write_atomic_in(
        context.io,
        parent.dir,
        active.target.leaf,
        content,
    ) catch |err| return file_error(arena, shown_path, err);
    const lines = std.mem.count(
        u8,
        content,
        "\n",
    ) + @intFromBool(content.len > 0 and content[content.len - 1] != '\n');
    const text = try arena.print("{s} {s} ({d} lines)", .{ if (existed)
        "Wrote"
    else
        "Created", shown_path, lines });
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
    const keys = [_][]const u8{ "oldText", "newText" };
    switch (tool) {
        .write => {
            if (args.string("content") == null) return "content must be a string";
            return null;
        },
        .edit => {},
    }
    const edits = object.get("edits") orelse {
        for (keys) |key| {
            if (args.string(key) == null) return try arena.print("{s} must be a string", .{key});
        }
        return null;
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
        for (keys) |key| {
            if (one.string(key) == null)
                return try arena.print("edit {d}: {s} must be a string", .{ number, key });
        }
    }
    return null;
}

/// One replacement; `near`: the line of the wanted match when oldText repeats (0: none).
const Replacement = struct { old: []const u8, new: []const u8, near: u64 };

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
    var replacements: std.ArrayList(Replacement) = .empty;
    if (args.get("edits")) |edits| {
        const items = edits.array.items;
        if (items.len > EDITS_MAX)
            return fail(arena, "at most {d} edits in one call", .{EDITS_MAX});
        for (items) |item| {
            const one: Args = .{ .object = item.object };
            try replacements.append(arena, .{
                .old = one.string("oldText").?,
                .new = one.string("newText").?,
                .near = near_of(one),
            });
        }
    } else {
        try replacements.append(arena, .{
            .old = args.string("oldText").?,
            .new = args.string("newText").?,
            .near = near_of(args),
        });
    }
    if (!context.outcome.contains(.near)) for (replacements.items) |*replacement| {
        replacement.near = 0;
    };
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
    const single = replacements.items.len == 1;
    var content = original;
    var first_line: u32 = 0;
    // The original spans of the edits so far, and the edits that matched the original text.
    var spans: std.ArrayList(edit_match.Span) = .empty;
    var mapped: std.ArrayList(usize) = .empty;
    for (replacements.items, 1..) |replacement, number| {
        if (replacement.old.len == 0) return fail(arena, "edit {d}: oldText is empty", .{number});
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
    const count = replacements.items.len;
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "Edited {s} ({d} {s})", .{ shown_path, count, if (count == 1)
        "change"
    else
        "changes" });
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
    arena: std.mem.Allocator,
    context: *const Context,
    root: []const u8,
) error{OutOfMemory}!?[]const []const u8 {
    if (context.policy_gate) |gate| return gate.search_excludes(arena, root);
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
                const found = try search_roots(arena, context);
                const roots = if (found) |*memo| memo else null;
                var paths = std.mem.splitScalar(u8, bytes, 0);
                while (paths.next()) |path| {
                    const name = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
                    if (!safe_search_path(name)) continue;
                    stop.check() catch |err| return .{
                        .backend = .rg,
                        .failure = try listing_stopped(arena, .rg, err),
                    };
                    if (!try listed_admits(arena, context, roots, start, real_start, name))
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
    roots: ?*const PolicyGate.ReadRoots,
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
            roots,
            try std.fs.path.join(arena, &.{ full, entry.name }),
        ) != null,
        else => {},
    }
    const base = real_start orelse return false;
    const real = if (relative.len == 0)
        try std.fs.path.join(arena, &.{ base, entry.name })
    else
        try std.fs.path.join(arena, &.{ base, relative, entry.name });
    return canonical_search_admits(arena, context, roots, real);
}

/// `search_admits` for a file that rg listed under `start`, whose real path is `real_start`:
/// the file is still there and is not a link, and its path from the real folder is admitted.
fn listed_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    roots: ?*const PolicyGate.ReadRoots,
    start: []const u8,
    real_start: []const u8,
    name: []const u8,
) error{OutOfMemory}!bool {
    const full = try std.fs.path.join(arena, &.{ start, name });
    if (rules.env_file(full)) return false;
    const stat = Io.Dir.cwd().statFile(context.io, full, .{ .follow_symlinks = false }) catch
        return false;
    if (stat.kind == .sym_link) return false;
    return canonical_search_admits(arena, context, roots, try std.fs.path.join(arena, &.{
        real_start, name,
    }));
}

fn search_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    full: []const u8,
) error{OutOfMemory}!bool {
    return try search_path(arena, context, null, full) != null;
}

fn search_path(
    arena: std.mem.Allocator,
    context: *const Context,
    roots: ?*const PolicyGate.ReadRoots,
    full: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (rules.env_file(full)) return null;
    const real = Io.Dir.cwd().realPathFileAlloc(context.io, full, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (is_link(context.io, full)) return null;
    if (!try canonical_search_admits(arena, context, roots, real)) return null;
    return real;
}

/// The policy roots for the checks of one search call, resolved once: the search scope is the
/// gate's read check (the session wires both from one gate, session_catalog.zig:318-322).
/// Null: no gate, or a scope of its own, which checks each path itself. The roots live in the
/// call's arena; the next call resolves them again.
fn search_roots(
    arena: std.mem.Allocator,
    context: *const Context,
) error{OutOfMemory}!?PolicyGate.ReadRoots {
    const gate = context.policy_gate orelse return null;
    const scope = context.search_scope orelse return null;
    if (scope.context != @as(*anyopaque, gate)) return null;
    return try gate.read_roots(arena);
}

/// The scope check of the real path `real`; `roots` (from `search_roots`) saves the gate the
/// lookup of its roots for each path.
fn canonical_search_admits(
    arena: std.mem.Allocator,
    context: *const Context,
    roots: ?*const PolicyGate.ReadRoots,
    real: []const u8,
) error{OutOfMemory}!bool {
    if (rules.env_file(real)) return false;
    if (context.search_scope orelse context.library_scope) |scope| {
        if (roots) |memo| {
            return path_query_admits(arena, context.io, context.policy_gate.?, memo, real);
        }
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
    if (!try search_admits(arena, context, path)) return false;
    const gate = context.policy_gate orelse return true;
    const scope = gate.agent_gate();
    const request = try json(arena, .{ .path = path });
    return scope.allows_early(.{ .id = "", .name = @tagName(context.guess_kind), .args = request });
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
        try ignore.above_levels(arena, io, ignore_top, scope)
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
    const found = if (access) |context| try search_roots(arena, context) else null;
    const roots = if (found) |*memo| memo else null;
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
            if (rules.env_file(entry.name)) continue;
            if (access) |context| {
                if (!try entry_admits(arena, context, roots, full, real_start, relative, entry))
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
            if (rules.env_file(name)) continue;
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
    var walked: std.StringHashMapUnmanaged(void) = .empty;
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
    var walked: std.StringHashMapUnmanaged(void) = .empty;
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

fn path_query_admits(
    arena: std.mem.Allocator,
    io: Io,
    gate: *PolicyGate,
    roots: *const PolicyGate.ReadRoots,
    real: []const u8,
) error{OutOfMemory}!bool {
    if (rules.env_file(real)) return false;
    if (!try gate.allows_read_in(arena, roots, real)) return false;
    const alias = canonical_real_path(io, real);
    if (alias.ptr != real.ptr) {
        if (rules.env_file(alias)) return false;
        if (!try gate.allows_read_in(arena, roots, alias)) return false;
    }
    return true;
}

fn path_gate_refusal(
    ptr: *anyopaque,
    scratch: std.mem.Allocator,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(ptr));
    return if (try gate.allows_read(scratch, path)) "" else "denied";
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
    if (q.wide) {
        var dir = Io.Dir.cwd().openDir(io, q.base, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .{ .paths = &.{}, .backend = .builtin },
        };
        defer dir.close(io);
        const roots: ?PolicyGate.ReadRoots = if (search.policy_gate) |gate|
            try gate.read_roots(arena)
        else
            null;
        const roots_ptr: ?*const PolicyGate.ReadRoots = if (roots) |*memo| memo else null;
        var entries: std.ArrayList(LsEntry) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            try search.stop.check();
            if (entries.items.len >= PATH_LS_MAX) break;
            if (rules.env_file(entry.name)) continue;
            if (entry.kind == .sym_link) continue;
            const full = try std.fs.path.join(arena, &.{ q.base, entry.name });
            var is_dir = entry.kind == .directory;
            if (entry.kind == .unknown) {
                const st = Io.Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch
                    continue;
                if (st.kind == .sym_link) continue;
                is_dir = st.kind == .directory;
            }
            if (search.policy_gate) |gate| {
                if (!try path_query_admits(arena, io, gate, roots_ptr.?, full)) continue;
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
        const best = try rank.best(arena, q.rest, names.items, limit);
        try out.ensureTotalCapacity(arena, best.len);
        for (best) |matched_name| {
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
    var access_ctx: Context = undefined;
    const access: ?*const Context = if (search.policy_gate) |gate| blk: {
        access_ctx = .{
            .io = io,
            .root = q.base,
            .home = search.home,
            .policy_gate = gate,
            .search_scope = .{ .context = gate, .check = path_gate_refusal },
        };
        break :blk &access_ctx;
    } else null;
    const walked = try walk_until_with(
        arena,
        io,
        q.base,
        q.base,
        search.stop,
        access,
        null,
        .visible,
    );
    const best = try rank.best(arena, q.rest, walked.files.items, limit);
    var out = try arena.alloc([]const u8, best.len);
    for (best, 0..) |rel, i| {
        out[i] = try std.fmt.allocPrint(arena, "{s}{s}", .{ q.prefix, rel });
    }
    return .{ .paths = out, .backend = walked.backend };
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
            if (search.policy_gate) |gate| {
                if (!try gate.allows_read(arena, res.query.base)) {
                    return .{ .paths = &.{}, .backend = .builtin };
                }
                if (res.raw_real) |raw_real| {
                    if (!try gate.allows_read(arena, raw_real)) {
                        return .{ .paths = &.{}, .backend = .builtin };
                    }
                }
            }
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
        const kind = confine.kind_of(io, dir, path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (kind == .file) kept.appendAssumeCapacity(path);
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

/// A path the `@` file finder never lists: under `.git`, under `.ymir/local`, under a skipped
/// folder, or an `.env` file blocked by the hard-lock floor.
fn finder_leaves_out(relative: []const u8) bool {
    var parts = std.mem.splitScalar(u8, relative, '/');
    var prev: []const u8 = "";
    while (parts.next()) |part| {
        // The last part is the file.
        if (parts.index == null) return rules.env_file(part);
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
/// or true).
const GrepForm = enum { model, plain, definition, body };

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

/// `hint: codemode where{text="..."}: the definitions that hold it`.
fn where_hint(w: *Io.Writer, pattern: []const u8) Io.Writer.Error!void {
    try w.writeAll("hint: codemode where{text=");
    try model_text.key(w, pattern);
    try w.writeAll("}: the definitions that hold it\n");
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
const PathHits = std.StringHashMapUnmanaged(LineHits);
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
    const requested_limit = search_limit(args, 0, SHOWN_MAX) orelse
        return fail(arena, LIMIT_INVALID, .{});
    const pattern = args.string("pattern") orelse "";
    if (pattern.len == 0) return fail(arena, "pattern is empty", .{});
    const glob = args.string("glob");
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
    // json=true with the bodies: the text is the structured result's JSON.
    const json_text = !structured_asked and form == .body and args.boolean("json");
    const structured = structured_asked or json_text;
    const default_limit = if (structured) SHOWN_MAX else GREP_SHOWN_DEFAULT;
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
    var parent: SearchParent = .{};
    defer parent.close(context.io);
    const found = try search_roots(arena, context);
    const roots = if (found) |*memo| memo else null;
    var probed: ?Io.File = null;
    defer if (probed) |file| file.close(context.io);
    if (kind != .directory) {
        if (open_search(arena, context, roots, full, &parent)) |file| {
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
    const route = grep_route(arena, context, search, full, .{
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
    const capable = first != .fff or (kind == .directory and (glob == null or glob.?.len == 0) and
        context_lines == 0 and !matcher.ignore_case and Searcher.fff_word(pattern, literal));
    const wanted = if (capable) first.backends()[0] else used;
    const backend_details = try search_details(arena, used, wanted);
    if (route == .failure) return .{
        .text = route.failure.text,
        .failed = true,
        .details_json = backend_details,
    };
    const refusal = if (route == .rg) null else grep_syntax.check(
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
            var seen: std.StringHashMapUnmanaged(void) = .empty;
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
    for (files) |file| {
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
            const opened = probed orelse
                open_search(scratch, context, roots, file_full, &parent) catch |e| break :blk e;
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
                try matches.append(scratch, .{
                    .index = @intCast(index),
                    .column = @intCast(matcher.find(arena, row.value) orelse 0),
                });
            }
        }
        if (records == null or form == .body or
            (run.auto_bodies != null and !run.auto_targets.rejected))
        {
            var rest = bytes;
            while (rest.len > 0 and source.items.len < LINES_MAX) {
                const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                const line = rest[0..end];
                rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
                if (records == null) if (matcher.find(arena, line)) |column| {
                    try matches.append(scratch, .{
                        .index = @intCast(source.items.len),
                        .column = @intCast(column),
                    });
                };
                try source.append(scratch, line);
            }
            if (records == null) lines = source;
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
        }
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

/// A glob without `/` matches the file's name at any depth; one with `/` the whole relative
/// path.
fn glob_matches(glob: []const u8, relative: []const u8) bool {
    if (std.mem.findScalar(u8, glob, '/') != null) return rules.glob_match(glob, relative);
    const slash = std.mem.findScalarLast(u8, relative, '/');
    const name = if (slash) |at| relative[at + 1 ..] else relative;
    return rules.glob_match(glob, name);
}

/// A find pattern or a grep glob keeps the file at `relative`: a plain glob when it matches, a
/// negated one (`!glob`, as rg's `-g`) when neither the file nor a folder on its path matches.
fn glob_keeps(glob: []const u8, relative: []const u8) bool {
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
    writer.print(". List one with tools.ls{{path={f}}} or read a direct path.", .{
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
        .rules = try ignore.above_levels(arena, io, ignore_top, scope),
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

// reference: src/harness/search_regression_test.odin:18
test "reference search: scope and failure contract" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("Case Space/Keep.odin", "syntax.Kind\n.Comment\nsyntax_color\n");
    try fixture.put("Case Space/drop.txt", "syntax_color\n");
    try fixture.put("Other/Outside.odin", "syntax_color\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => return err,
    };
    try searcher.configure(.{ .path_env = path_env, .fff = .{ .override = library } });
    for ([_]Searcher.Order{ .rg, .builtin, .fff }) |backend| {
        searcher.set_order(backend);
        for ([_][]const u8{ "Case Space", "Case Space/Keep.odin" }, 0..) |path, index| {
            const args = try arena.print(
                "{{\"pattern\":\"syntax.Kind|\\\\.Comment|syntax_color\",\"path\":{f}," ++
                    "\"glob\":\"*.odin\",\"expand\":\"none\"}}",
                .{std.json.fmt(path, .{})},
            );
            const r = try reference_search(&fixture, &searcher, grep, args);
            const line = if (index == 1) "2:.Comment" else "Keep.odin:2:.Comment";
            errdefer std.debug.print("expected {q}, got {q}\n", .{ line, r.text });
            try testing.expect(!r.failed);
            try testing.expect(std.mem.find(u8, r.text, line) != null);
            try testing.expect(std.mem.find(u8, r.text, "drop.txt") == null);
            try testing.expect(std.mem.find(u8, r.text, "Outside.odin") == null);
        }
        const checks = [_]struct {
            tool: catalog.Kind,
            args: []const u8,
            want: []const u8,
        }{
            .{ .tool = .grep, .args =
            \\{"pattern":"nothing-here","path":"Case Space","glob":"*.odin"}
            , .want = "No matches" },
            .{ .tool = .grep, .args =
            \\{"pattern":"syntax_color","path":"Case Space","glob":"*.none"}
            , .want = "No matches" },
            .{ .tool = .find, .args =
            \\{"pattern":"*.none","path":"Case Space"}
            , .want = "No files" },
            .{ .tool = .find, .args =
            \\{"pattern":"*.odin","path":"Case Space"}
            , .want = "\"Case Space/\"[1]: Keep.odin" },
        };
        for (checks) |check_case| {
            const r = if (check_case.tool == .find)
                try reference_search(&fixture, &searcher, find, check_case.args)
            else
                try reference_search(&fixture, &searcher, grep, check_case.args);
            try testing.expect(!r.failed);
            try testing.expect(std.mem.find(u8, r.text, check_case.want) != null);
            if (check_case.tool == .find) {
                try testing.expect(std.mem.find(u8, r.text, "Outside.odin") == null);
            }
        }
        const missing = "{\"pattern\":\"*\",\"path\":\"missing-root\"}";
        for ([_]Result{
            try reference_search(&fixture, &searcher, grep, missing),
            try reference_search(&fixture, &searcher, find, missing),
        }) |r| {
            try testing.expect(r.failed);
            try testing.expect(std.mem.find(u8, r.text, "missing-root") != null);
            try testing.expect(std.mem.find(u8, r.text, "verify the path") != null);
            try testing.expect(std.mem.find(u8, r.text, "No matches") == null);
            try testing.expect(std.mem.find(u8, r.text, "No files") == null);
        }
        const file = try reference_search(&fixture, &searcher, find,
            \\{"pattern":"*.odin","path":"Case Space/Keep.odin"}
        );
        try testing.expect(file.failed);
        try testing.expect(std.mem.find(u8, file.text, "not a directory") != null);
    }
    searcher.set_order(.rg);
    const bad = try reference_search(&fixture, &searcher, grep,
        \\{"pattern":"[","path":"Case Space","glob":"*.odin"}
    );
    try testing.expect(bad.failed);
    try testing.expect(std.mem.find(u8, bad.text, "search failed (exit 2)") != null);
    try testing.expect(std.mem.find(u8, bad.text, "rg") == null);
    var launch_failure: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer launch_failure.deinit();
    launch_failure.rg = "/nonexistent/ymir-search-regression-rg";
    const fallback = try reference_search(&fixture, &launch_failure, grep,
        \\{"pattern":"syntax_color","path":"Case Space","glob":"*.odin"}
    );
    try testing.expect(!fallback.failed);
    try testing.expect(std.mem.find(u8, fallback.text, "Keep.odin") != null);
    var no_rg: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer no_rg.deinit();
    try no_rg.configure(.{ .path_env = fixture.context.root, .order = .rg });
    const r = try reference_search(&fixture, &no_rg, grep,
        \\{"pattern":"syntax_color","path":"Case Space","glob":"*.odin","expand":"none"}
    );
    try testing.expect(!r.failed);
    try testing.expectEqualStrings("Case Space/Keep.odin:3:syntax_color\n", r.text);
    try testing.expect(std.mem.find(u8, r.details_json, "\"search\":\"odin\"") != null);
}

// reference: src/harness/search_regression_test.odin:129
test "reference search: wildcard directory fallback" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("scope*wild/keep.txt", "needle\n");
    try fixture.put("scopeOtherwild/outside.txt", "needle\n");
    const scope = try std.fs.path.join(arena, &.{ fixture.context.root, "scope*wild" });
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => return err,
    };
    try searcher.configure(.{ .path_env = path_env, .fff = .{ .override = library } });
    const query: Searcher.Query = .{
        .grep = .{ .pattern = "needle", .literal = false, .ignore_case = false },
    };
    const stop: Stop = .after_ms(testing.io, null, 20_000);
    try testing.expectEqual(null, try searcher.by_fff(arena, scope, query, 200, stop));
    const grep_args = "{\"pattern\":\"needle\",\"path\":\"scope*wild\",\"expand\":\"none\"}";
    searcher.set_order(.rg);
    const baseline = try reference_search(&fixture, &searcher, grep, grep_args);
    try testing.expect(!baseline.failed);
    try testing.expect(std.mem.find(u8, baseline.text, "keep.txt:1:needle") != null);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", baseline.details_json);
    searcher.set_order(.fff);
    const selected = try reference_search(&fixture, &searcher, grep, grep_args);
    try testing.expect(!selected.failed);
    try testing.expect(std.mem.find(u8, selected.text, "keep.txt:1:needle") != null);
    try testing.expect(std.mem.find(u8, selected.text, "outside.txt") == null);
    try testing.expect(std.mem.find(u8, baseline.text, "outside.txt") == null);

    try testing.expectEqual(null, try searcher.by_fff(arena, scope, .list, 1000, stop));
    const dir: Context = .{ .io = testing.io, .root = scope };
    searcher.set_order(.rg);
    const find_args = Args.parse(arena, "{\"pattern\":\"*.txt\"}");
    const find_baseline = try find(arena, &dir, find_args, false, .{
        .searcher = &searcher,
        .stop = stop,
    });
    try testing.expect(!find_baseline.failed);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", find_baseline.details_json);
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"./\"[1]: keep.txt\n",
        find_baseline.text,
    );
    searcher.set_order(.fff);
    const listed = try reference_search(&fixture, &searcher, find,
        \\{"pattern":"*.txt","path":"scope*wild"}
    );
    try testing.expect(!listed.failed);
    try testing.expect(std.mem.find(u8, listed.text, "keep.txt") != null);
    try testing.expect(std.mem.find(u8, listed.text, "outside.txt") == null);
}

// reference: src/harness/search_regression_test.odin:176
test "reference search: reject NUL before dispatch" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const cases = [_]struct { is_find: bool = false, field: []const u8, args: []const u8 }{
        .{ .field = "pattern", .args = "{\"pattern\":\"lower\\u0000missing\"}" },
        .{ .field = "pattern", .args = "{\"pattern\":\"lower\\u0000missing\",\"literal\":true}" },
        .{ .field = "path", .args = "{\"pattern\":\"lower\",\"path\":\".\\u0000missing\"}" },
        .{ .field = "glob", .args = "{\"pattern\":\"lower\",\"glob\":\"*.odin\\u0000missing\"}" },
        .{ .is_find = true, .field = "pattern", .args = "{\"pattern\":\"*.odin\\u0000missing\"}" },
        .{
            .is_find = true,
            .field = "path",
            .args = "{\"pattern\":\"*.odin\",\"path\":\".\\u0000missing\"}",
        },
    };
    for ([_]Searcher.Order{ .fff, .rg, .builtin }) |order| {
        searcher.set_order(order);
        for (cases) |case| {
            const result = if (case.is_find)
                try reference_search(&fixture, &searcher, find, case.args)
            else
                try reference_search(&fixture, &searcher, grep, case.args);
            const wanted = try arena.print("{s} must not contain NUL bytes", .{case.field});
            errdefer std.debug.print("{t} {s}: expected {q}, got {q}\n", .{
                order, case.args, wanted, result.text,
            });
            try testing.expect(result.failed);
            try testing.expect(std.mem.find(u8, result.text, wanted) != null);
        }
    }
}

// reference: src/harness/search_regression_test.odin:240
test "reference search: case regex and options" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("case.txt", "lower\nLOWER\nSpace WORD\n\nliteral.dot\nliteralXdot\n_AZaz09\n");
    try fixture.put("second.txt", "other\n");
    var selected: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer selected.deinit();
    var rg: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer rg.deinit();
    const path = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    try selected.configure(.{ .path_env = path, .order = .fff, .fff = .{ .override = library } });
    try rg.configure(.{ .path_env = path, .order = .rg });
    try testing.expectEqual(Searcher.Backend.fff, selected.order.load(.acquire).backends()[0]);
    const stop: Stop = .after_ms(testing.io, null, 20_000);
    const unsupported: Searcher.Query = .{
        .grep = .{ .pattern = "\\S+", .literal = false, .ignore_case = true },
    };
    const unsupported_result =
        try selected.by_fff(arena, fixture.context.root, unsupported, 200, stop);
    try testing.expectEqual(null, unsupported_result);
    const cases = [_]struct { pattern: []const u8, literal: bool = false, plain: bool = false }{
        .{ .pattern = "lower", .plain = true },
        .{ .pattern = "LOWER", .plain = true },
        .{ .pattern = "_AZaz09", .plain = true },
        .{ .pattern = "\\D+" },
        .{ .pattern = "\\S+" },
        .{ .pattern = "\\W+" },
        .{ .pattern = "literal.dot", .literal = true },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |ignore_case| {
            const args = try arena.print(
                "{{\"pattern\":{f},\"ignoreCase\":{},\"literal\":{},\"expand\":\"none\"}}",
                .{ std.json.fmt(case.pattern, .{}), ignore_case, case.literal },
            );
            const baseline = try reference_search(&fixture, &rg, grep, args);
            try testing.expect(!baseline.failed);
            try testing.expectEqualStrings("{\"search\":\"rg\"}", baseline.details_json);
            const query: Searcher.Query = .{ .grep = .{
                .pattern = case.pattern,
                .ignore_case = ignore_case,
                .literal = case.literal,
            } };
            const direct = try selected.by_fff(arena, fixture.context.root, query, 200, stop);
            const supported = !ignore_case and (case.plain or case.literal);
            if (!supported) try testing.expectEqual(null, direct);
            if (supported and library != null) try testing.expect(direct != null);
            const result = try reference_search(&fixture, &selected, grep, args);
            errdefer std.debug.print("{s}: rg {q}, fff order {q}\n", .{
                args, baseline.text, result.text,
            });
            try testing.expect(!result.failed);
            if (direct != null) {
                try testing.expectEqualStrings("{\"search\":\"fff\"}", result.details_json);
            }
            const case_lines = 7;
            for (1..case_lines + 1) |line| {
                const marker = try arena.print("case.txt:{d}:", .{line});
                try testing.expectEqual(
                    std.mem.find(u8, baseline.text, marker) != null,
                    std.mem.find(u8, result.text, marker) != null,
                );
            }
        }
    }
    const limited = "{\"pattern\":\"literal\",\"limit\":1,\"expand\":\"none\"}";
    const walked = try fixture.search(grep, limited, false);
    try testing.expect(std.mem.startsWith(u8, walked.text, "[cut: 1 of 2 lines shown;"));
    try testing.expect(std.mem.find(u8, walked.text, "(2 matching lines in 1 files)") != null);
    if (library != null) {
        const result = try reference_search(&fixture, &selected, grep, limited);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings("{\"search\":\"fff\"}", result.details_json);
        try testing.expectEqualStrings(
            "[cut: 1 of 2 lines shown; the last line says more]\ncase.txt:5:literal.dot\n" ++
                "[1 more lines: 1 of 2 lines shown (2 matching lines in 1 files); " ++
                "narrow the pattern or the path, or raise limit]\n",
            result.text,
        );
    }
    for ([_]*Searcher{ &selected, &rg }) |searcher| {
        const checks = [_]struct { options: []const u8, want: []const u8, absent: []const u8 = "" }{
            .{
                .options = "{\"pattern\":\"LOWER\",\"ignoreCase\":true}",
                .want = "\n  1,ref,lower\n",
            },
            .{
                .options = "{\"pattern\":\"\\\\S+\",\"ignoreCase\":true,\"expand\":\"none\"}",
                .want = "case.txt:2:LOWER",
            },
            .{
                .options = "{\"pattern\":\"literal.dot\",\"literal\":true}",
                .want = "literal.dot",
                .absent = "literalXdot",
            },
            .{
                .options = "{\"pattern\":\"LOWER\",\"context\":1}",
                .want = "Space WORD",
                .absent = "literal.dot",
            },
            .{
                .options = "{\"pattern\":\".\",\"limit\":1}",
                .want = "\nshown: 1 of ",
                .absent = "\n  2,",
            },
        };
        for (checks) |case| {
            const result = try reference_search(&fixture, searcher, grep, case.options);
            errdefer std.debug.print("expected {q}, got {q}\n", .{ case.want, result.text });
            try testing.expect(!result.failed);
            try testing.expect(std.mem.find(u8, result.text, case.want) != null);
            if (case.absent.len != 0) {
                try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
            }
        }
        const find_args = "{\"pattern\":\"*.txt\",\"limit\":1}";
        const result = try reference_search(&fixture, searcher, find, find_args);
        try testing.expect(!result.failed);
        const summary = "\nshown: 1 of 2 files (limit=2 shows all)\n";
        try testing.expect(std.mem.find(u8, result.text, summary) != null);
    }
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

test "harness files: a tool path is trimmed and ~ is the home" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const context: Context = .{ .io = std.testing.io, .root = "/w/proj", .home = "/u/me" };
    const cases = [_][2][]const u8{
        .{ " .env", "/w/proj/.env" },
        .{ "\t/abs/p ", "/abs/p" },
        .{ "~", "/u/me" },
        .{ "~/k", "/u/me/k" },
        .{ "~//k", "/u/me/k" },
        .{ " ~/.ssh/x ", "/u/me/.ssh/x" },
        .{ "~x", "/w/proj/~x" },
        .{ "$HOME/a", "/w/proj/$HOME/a" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try resolve(a, &context, case[0]));
    }
    const no_home: Context = .{ .io = std.testing.io, .root = "/w/proj" };
    try std.testing.expectEqualStrings("/w/proj/~/k", try resolve(a, &no_home, "~/k"));
}

test "harness files: read numbers lines, pages with offset and refuses binary files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.txt", "one\r\ntwo\nthree\n");
    const all = try fixture.call(read, "{\"path\":\"a.txt\"}", true);
    try testing.expect(!all.failed);
    try testing.expectEqualStrings(
        "path: a.txt\nlines: 1-3 of 3\ntext[3\t]{line\ttext:raw}:\n  1\tone\n  2\ttwo\n  " ++
            "3\tthree\n",
        all.text,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"first\":1,\"last\":3,\"total\":3,\"lines\":[\"one\",\"two\"," ++
            "\"three\"]}",
        all.details_json,
    );
    const page = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}", false);
    try testing.expectEqualStrings(
        "path: a.txt\nlines: 2-2 of 3\ntext[1\t]{line\ttext:raw}:\n  2\ttwo\n",
        page.text,
    );
    const past = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":9,\"limit\":2}", false);
    try testing.expect(!past.failed);
    try testing.expectEqualStrings("[offset 9 clamped: the file has 3 lines; its last lines " ++
        "follow]\npath: a.txt\nlines: 2-3 of 3\ntext[2\t]{line\ttext:raw}:\n  2\ttwo\n  " ++
        "3\tthree\n", past.text);
    try fixture.put("empty.txt", "");
    try testing.expectEqualStrings(
        "(empty.txt is empty)",
        (try fixture.call(read, "{\"path\":\"empty.txt\"}", false)).text,
    );
    const long = try fixture.arena_state.allocator().alloc(u8, LINE_BYTES_MAX + 5);
    @memset(long, 'y');
    try fixture.put("long.txt", long);
    const cut_line = try fixture.call(read, "{\"path\":\"long.txt\"}", false);
    try testing.expect(std.mem.endsWith(u8, cut_line.text, "y… [line cut: 2000 of 2005 bytes " ++
        "shown]\n[1 long lines cut at 2000 bytes; codemode read_all(path) gives the exact " ++
        "bytes]\n"));
    const raw = try fixture.call(read, "{\"path\":\"a.txt\",\"raw\":true}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"one\\r\\ntwo\\nthree\\n\"}",
        raw.details_json,
    );
    try fixture.put("b.bin", "a\x00b");
    const binary = try fixture.call(read, "{\"path\":\"b.bin\",\"raw\":true}", true);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("b.bin is a binary file (3 bytes)", binary.text);
    const big = try fixture.arena_state.allocator().alloc(u8, RAW_BYTES_MAX + 1);
    @memset(big, 'x');
    try fixture.put("big.txt", big);
    const over = try fixture.call(read, "{\"path\":\"big.txt\",\"raw\":true}", true);
    try testing.expect(over.failed);
    try testing.expectEqualStrings("big.txt is 8388609 bytes, over the 8388608 of read_all, " ++
        "nothing read: stream it with for l, n in lines(path) do ... end (any size), or page " ++
        "it with tools.read{path=..., offset=N, limit=M}", over.text);
    const gone = try fixture.call(read, "{\"path\":\"qqqq.txt\"}", false);
    try testing.expect(gone.failed);
    try testing.expectEqualStrings("cannot read qqqq.txt: Not_Exist\nNearest folder that " ++
        "exists: .. It has: a.txt, b.bin, big.txt, empty.txt, long.txt.", gone.text);
    try fixture.put("src/parser.zig", "");
    const near = try fixture.call(read, "{\"path\":\"src/parsr.zig\"}", false);
    try testing.expectEqualStrings("cannot read src/parsr.zig: Not_Exist\nNearest folder that " ++
        "exists: src. Close names there: parser.zig.", near.text);
    const folder = try fixture.call(read, "{\"path\":\"src\"}", false);
    try testing.expectEqualStrings(
        "src is a folder, not a file: list it with ls{path=...} or find{pattern=\"dir/**/*.ext\"}",
        folder.text,
    );
}

// reference: src/harness/nav_hint_test.odin:90
// The read result exposes the navigation line, not the parser's absolute path.
test "reference read range definition" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.context.finder = trees.finder();
    try fixture.put("src/a.odin", "package a\n\nFoo :: struct {\n\tx: int,\n}\n\n" ++
        "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n");
    try fixture.put("py/b.py", "class Box:\n    def get(self):\n        return 1\n\n" ++
        "def top(a):\n    return a\n");
    var many: Io.Writer.Allocating = .init(fixture.arena_state.allocator());
    try many.writer.writeAll("package many\n\n");
    for (0..8) |index| try many.writer.print("p{d} :: proc() {{}}\n\n", .{index});
    try fixture.put("many/c.odin", many.written());
    try fixture.put("many/d.py", "def a():\n    pass\ndef b():\n    pass\ndef c():\n    pass\n" ++
        "def d():\n    pass\ndef e():\n    pass\ndef f():\n    pass\n");
    try fixture.put("txt/notes.txt", "type foo\nstruct bar\n");
    const cases = [_]struct { args: []const u8, line: []const u8 }{
        .{
            .args = "{\"path\":\"src/a.odin\",\"offset\":8,\"limit\":2}",
            .line = "[in helper 7-9]",
        },
        .{ .args = "{\"path\":\"py/b.py\",\"offset\":3,\"limit\":1}", .line = "[in Box.get 2-3]" },
        .{ .args = "{\"path\":\"src/a.odin\",\"offset\":1,\"limit\":2}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\"}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\",\"symbol\":\"helper\"}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\",\"offset\":8,\"raw\":true}", .line = "" },
        .{ .args = "{\"path\":\"txt/notes.txt\",\"offset\":1,\"limit\":2}", .line = "" },
    };
    for (cases) |case| {
        const result = try fixture.call(read, case.args, false);
        errdefer std.debug.print("{s}: {s}\n", .{ case.args, result.text });
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(case.line, result.nav);
    }
}

// reference: src/harness/bounded_read_test.odin:192 (positional read cases)
// FileReadPositional returns bytes or an error, not a terminal status with bytes.
test "reference bounded read stream errors" {
    const Input = struct {
        var source: []const u8 = "";
        var chunk_bytes: usize = 0;
        var snapshot_bytes: u64 = 0;
        var terminal: ?Io.File.ReadPositionalError = null;

        fn read_at(
            _: ?*anyopaque,
            _: Io.File,
            dest: []const []u8,
            at: u64,
        ) Io.File.ReadPositionalError!usize {
            if (at >= source.len) {
                if (terminal) |err| return err;
                return 0;
            }
            const start: usize = @intCast(at);
            const count = @min(source.len - start, chunk_bytes, dest[0].len);
            @memcpy(dest[0][0..count], source[start..][0..count]);
            return count;
        }

        fn stat(ctx: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            var result = try testing.io.vtable.fileStat(ctx, file);
            result.size = snapshot_bytes;
            return result;
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("fixture", "");
    var vtable = testing.io.vtable.*;
    vtable.fileReadPositional = Input.read_at;
    vtable.fileStat = Input.stat;
    fixture.context.io.vtable = &vtable;
    const arena = fixture.arena_state.allocator();
    const unicode_line = "é😀\r\n";
    const source = try arena.alloc(u8, unicode_line.len * 5000);
    for (0..5000) |index| {
        const start = index * unicode_line.len;
        @memcpy(source[start..][0..unicode_line.len], unicode_line);
    }
    Input.source = source;
    Input.terminal = null;
    Input.snapshot_bytes = 0;
    for ([_]usize{ 1, 3, 65536 }) |chunk_bytes| {
        Input.chunk_bytes = chunk_bytes;
        const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":1000}";
        const page = try fixture.call(read, args, false);
        try testing.expect(!page.failed);
        try testing.expect(std.mem.find(u8, page.text, "\nlines: 1-1000 of 5000\n") != null);
        try testing.expect(std.mem.find(u8, page.text, "read on") == null);
    }

    // The file interface supplies InputOutput for a late I/O error, not Invalid_Argument.
    const line = "long line\n";
    const long_source = try arena.alloc(u8, line.len * 10000);
    for (0..10000) |index| @memcpy(long_source[index * line.len ..][0..line.len], line);
    Input.chunk_bytes = 1024;
    Input.terminal = error.InputOutput;
    for ([_][]const u8{ long_source, "\x00binary" }) |data| {
        Input.source = data;
        const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":100000}";
        const page = try fixture.call(read, args, false);
        try testing.expect(page.failed);
        try testing.expect(std.mem.startsWith(u8, page.text, "cannot read fixture:"));
    }

    Input.chunk_bytes = 2;
    Input.terminal = null;
    const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":1}";
    const expected = "path: fixture\nlines: 1-1 of 1\ntext[1\t]{line\ttext:raw}:\n  1\tabc\n";
    Input.source = "abc";
    Input.snapshot_bytes = 100;
    const shrunk = try fixture.call(read, args, false);
    try testing.expectEqualStrings(expected, shrunk.text);
    Input.source = "abc\nlater";
    Input.snapshot_bytes = 3;
    const grown = try fixture.call(read, args, false);
    try testing.expectEqualStrings(expected, grown.text);
}

test "harness files: a ranged folder read keeps the folder refusal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/parser.zig", "");
    for ([_][]const u8{ "\"offset\":1", "\"limit\":1" }) |selector| {
        const arena = fixture.arena_state.allocator();
        const args = try arena.print("{{\"path\":\"src\",{s}}}", .{selector});
        const folder = try fixture.call(read, args, false);
        try testing.expect(folder.failed);
        try testing.expectEqualStrings("src is a folder, not a file: list it with ls{path=...} " ++
            "or find{pattern=\"dir/**/*.ext\"}", folder.text);
    }
    // No path reads the root, as an empty path does.
    const root = try fixture.call(read, "{}", false);
    try testing.expect(root.failed);
    try testing.expectEqualStrings(". is a folder, not a file: list it with ls{path=...} " ++
        "or find{pattern=\"dir/**/*.ext\"}", root.text);
}

// reference: src/harness/bounded_read_test.odin:160
test "harness reference: raw page text has exact line and byte boundaries" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("fixture", "a\r\n\nb\nlast");
    const cases = [_]struct { request: []const u8, expected: []const u8 }{
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":2,\"limit\":3}",
            .expected = "2 4 4 10\n\nb\nlast\n",
        },
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":3,\"limit\":1,\"byte\":4}",
            .expected = "3 3 -1 6\nb\n",
        },
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":4,\"limit\":10,\"byte\":6}",
            .expected = "4 4 4 10\nlast\n",
        },
    };
    for (cases) |case| {
        const page = try fixture.call(read, case.request, false);
        try testing.expectEqualStrings(case.expected, page.text);
    }
    const arena = fixture.arena_state.allocator();
    const line_count = 15_000;
    const line_bytes = 100;
    const whole_bytes_max = 1 << 20;
    const page_bytes_max = whole_bytes_max - 64;
    const per = @divFloor(page_bytes_max, line_bytes);
    const data = try arena.alloc(u8, line_count * line_bytes);
    @memset(data, 'x');
    for (0..line_count) |index| data[(index + 1) * line_bytes - 1] = '\n';
    try fixture.put("fixture", data);
    const large = try fixture.call(
        read,
        "{\"path\":\"fixture\",\"raw\":true,\"offset\":1,\"limit\":1073741824}",
        false,
    );
    const header = try arena.print("1 {d} 15000 {d}\n", .{ per, per * line_bytes });
    try testing.expect(std.mem.startsWith(u8, large.text, header));
    try testing.expect(large.text.len <= whole_bytes_max);
    const line = try arena.alloc(u8, whole_bytes_max);
    @memset(line, 'y');
    try fixture.put("fixture", line);
    const over = try fixture.call(
        read,
        "{\"path\":\"fixture\",\"raw\":true,\"offset\":1,\"limit\":10}",
        false,
    );
    try testing.expect(over.failed);
    try testing.expect(std.mem.find(u8, over.text, "line 1 is over") != null);
}

// reference: src/harness/read.odin:18
test "harness files: a raw read with offset gives a page of whole lines and the next page's line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.txt", "one\r\ntwo\nthree\n");
    const first = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":1,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings("1 2 3 9\none\r\ntwo\n", first.text);
    try testing.expectEqualStrings("{\"path\":\"a.txt\",\"content\":\"one\\r\\ntwo\\n\"," ++
        "\"first\":1,\"last\":2,\"next\":3,\"next_byte\":9}", first.details_json);
    // The last page has no next; byte starts the page there with no skipped lines.
    const last = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":3,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"three\\n\",\"first\":3,\"last\":3}",
        last.details_json,
    );
    const at_byte = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":3,\"byte\":9}",
        true,
    );
    try testing.expectEqualStrings(last.details_json, at_byte.details_json);
    // A skip without byte counts the bytes of the skipped lines.
    const middle = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":2,\"limit\":1}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"two\\n\",\"first\":2,\"last\":2,\"next\":3," ++
            "\"next_byte\":9}",
        middle.details_json,
    );
    // Past the end: an empty page.
    const past = try fixture.call(read, "{\"path\":\"a.txt\",\"raw\":true,\"offset\":9}", true);
    try testing.expect(!past.failed);
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"\",\"first\":9,\"last\":8}",
        past.details_json,
    );
    // A last line without a line end.
    try fixture.put("open.txt", "x\ny");
    const open = try fixture.call(read, "{\"path\":\"open.txt\",\"raw\":true,\"offset\":1}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"open.txt\",\"content\":\"x\\ny\",\"first\":1,\"last\":2}",
        open.details_json,
    );
    // A file over the raw limit pages by bytes: a line that does not fit goes to the next page.
    const arena = fixture.arena_state.allocator();
    const half = try arena.alloc(u8, RAW_PAGE_BYTES_MAX / 2 + 1);
    @memset(half, 'h');
    try fixture.put("big.txt", try std.mem.concat(arena, u8, &.{ half, "\n", half, "\n" }));
    const big_first = try fixture.call(
        read,
        "{\"path\":\"big.txt\",\"raw\":true,\"offset\":1}",
        false,
    );
    const first_header = try arena.print("1 1 2 {d}\n", .{half.len + 1});
    try testing.expect(std.mem.startsWith(u8, big_first.text, first_header));
    try testing.expectEqual(first_header.len + half.len + 1, big_first.text.len);
    const big_second = try fixture.call(
        read,
        "{\"path\":\"big.txt\",\"raw\":true,\"offset\":2}",
        true,
    );
    const second_header = try arena.print("2 2 2 {d}\n", .{2 * (half.len + 1)});
    try testing.expect(std.mem.startsWith(u8, big_second.text, second_header));
    try testing.expectEqual(second_header.len + half.len + 1, big_second.text.len);
    try testing.expect(std.mem.endsWith(u8, big_second.details_json, "\"first\":2,\"last\":2}"));
    // One line over the page bytes, a binary file and a missing file fail.
    const long = try arena.alloc(u8, RAW_PAGE_BYTES_MAX + 1);
    @memset(long, 'l');
    try fixture.put("long.txt", long);
    try fixture.put("long2.txt", try std.mem.concat(arena, u8, &.{ "a\n", long, "\n" }));
    for ([_]bool{ false, true }) |structured| {
        const over = try fixture.call(
            read,
            "{\"path\":\"long.txt\",\"raw\":true,\"offset\":1}",
            structured,
        );
        try testing.expect(over.failed);
        try testing.expectEqualStrings(
            "long.txt: line 1 is over the 1048512 bytes of a page",
            over.text,
        );
        const second = try fixture.call(
            read,
            "{\"path\":\"long2.txt\",\"raw\":true,\"offset\":2,\"limit\":1}",
            structured,
        );
        try testing.expect(second.failed);
        try testing.expectEqualStrings(
            "long2.txt: line 2 is over the 1048512 bytes of a page",
            second.text,
        );
        // The line before a long one ends the page; the long line is the next page's.
        const before = try fixture.call(
            read,
            "{\"path\":\"long2.txt\",\"raw\":true,\"offset\":1}",
            structured,
        );
        try testing.expectEqualStrings("1 1 2 2\na\n", before.text);
    }
    // A line that fills the page with its line end fits.
    const full = try arena.alloc(u8, RAW_PAGE_BYTES_MAX - 1);
    @memset(full, 'f');
    try fixture.put("full.txt", try std.mem.concat(arena, u8, &.{ full, "\n" }));
    const fits = try fixture.call(read, "{\"path\":\"full.txt\",\"raw\":true,\"offset\":1}", false);
    try testing.expect(!fits.failed);
    const full_header = try arena.print("1 1 1 {d}\n", .{RAW_PAGE_BYTES_MAX});
    try testing.expect(std.mem.startsWith(u8, fits.text, full_header));
    try testing.expectEqual(full_header.len + RAW_PAGE_BYTES_MAX, fits.text.len);
    try fixture.put("b.bin", "a\x00b");
    const binary = try fixture.call(read, "{\"path\":\"b.bin\",\"raw\":true,\"offset\":1}", true);
    try testing.expectEqualStrings("b.bin is a binary file", binary.text);
    const gone = try fixture.call(read, "{\"path\":\"gone.txt\",\"raw\":true,\"offset\":1}", true);
    try testing.expect(gone.failed);
    try testing.expect(std.mem.startsWith(u8, gone.text, "cannot read gone.txt: Not_Exist"));
}

test "harness files: write makes folders, edit needs one match" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const wrote = try fixture.call(
        write,
        "{\"path\":\"d/e/f.txt\",\"content\":\"a = 1\\nb = 1\\n\"}",
        false,
    );
    try testing.expectEqualStrings("Created d/e/f.txt (2 lines)", wrote.text);
    const twice = try fixture.call(
        edit,
        "{\"path\":\"d/e/f.txt\",\"oldText\":\" = 1\",\"newText\":\" = 2\"}",
        false,
    );
    try testing.expect(twice.failed);
    try testing.expectEqualStrings("edit 1: oldText is found more than once in d/e/f.txt. " ++
        "Expand oldText with exact surrounding context until it is unique.\nCandidate " ++
        "locations (1-based byte columns) and exact line context: original disk " ++
        "bytes.\nd/e/f.txt:1:2\n     1\ta = 1\n     2\tb = 1\nd/e/f.txt:2:2\n     1\ta = 1\n  " ++
        "   2\tb = 1\n Nothing from this call was written to the target file.", twice.text);
    const missing = try fixture.call(
        edit,
        "{\"path\":\"d/e/f.txt\",\"oldText\":\"c = 1\",\"newText\":\"\"}",
        false,
    );
    try testing.expect(missing.failed);
    const ok = try fixture.call(edit, "{\"path\":\"d/e/f.txt\",\"edits\":[{\"oldText\":\"a = " ++
        "1\",\"newText\":\"a = 2\"},{\"oldText\":\"b = 1\",\"newText\":\"b = 3\"}]}", false);
    try testing.expectEqualStrings("Edited d/e/f.txt (2 changes)", ok.text);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "a = 2\nb = 3\n",
        try fixture.tmp.dir.readFile(testing.io, "d/e/f.txt", &buffer),
    );
}

test "harness files: a bad write or edit argument changes no file; empty and NUL texts pass" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    const original = "one two three";
    const Case = struct { tool: *const Fixture.Tool, args: []const u8 };
    const cases = [_]Case{
        .{ .tool = write, .args = "null" },
        .{ .tool = write, .args = "[]" },
        .{ .tool = write, .args = "false" },
        .{ .tool = write, .args = "42" },
        .{ .tool = edit, .args = "[]" },
        .{ .tool = edit, .args = "false" },
        .{ .tool = edit, .args = "null" },
        .{ .tool = write, .args =
        \\{"path":"keep.txt\u0000other","content":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt\u0000other","oldText":"one","newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt\u0000other","edits":[{"oldText":"one","newText":"bad"}]}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt"}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":null}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":42}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":false}
        },
        .{ .tool = write, .args =
        \\{"path":null,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":42,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":false,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":[]}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":{}}
        },
        .{ .tool = write, .args =
        \\{"content":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one","newText":null}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one","newText":42}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one","newText":false}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":42,"newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":null,"newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":false,"newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":false,"oldText":"one","newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one","newText":[]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","oldText":"one","newText":{}}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":null,"oldText":"one","newText":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":{}}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"oldText":"one","newText":"ONE"},null]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"oldText":"one","newText":"ONE"},{"oldText":"two"}]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"oldText":"one","newText":"ONE"},
        \\{"oldText":"two","newText":false}]}
        },
    };
    var buffer: [64]u8 = undefined;
    for (cases) |case| {
        try fixture.put("keep.txt", original);
        const result = try case.tool(
            fixture.arena_state.allocator(),
            &fixture.context,
            Args.parse(fixture.arena_state.allocator(), case.args),
            false,
        );
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(u8, result.text, "invalid") != null or
            std.mem.find(u8, result.text, "no edits") != null);
        try testing.expectEqualStrings(original, try dir.readFile(io, "keep.txt", &buffer));
    }

    // A bad write makes no target and no parent folder.
    const absent = try fixture.call(write,
        \\{"path":"newdir/absent.txt","content":false}
    , false);
    try testing.expectEqualStrings(
        "invalid write arguments: content must be a string",
        absent.text,
    );
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "newdir", .{}));
    // A bad later item fails before the target is read.
    const later = try fixture.call(edit,
        \\{"path":"absent.txt","edits":[{"oldText":"one","newText":"ONE"},{"oldText":"two"}]}
    , false);
    try testing.expectEqualStrings("invalid edit arguments: edit 2: newText must be a string " ++
        "Nothing from this call was written to the target file.", later.text);

    // An empty text is a value; unknown keys pass and edits wins over the single fields.
    const emptied = try fixture.call(edit,
        \\{"path":"keep.txt","edits":[{"oldText":"one","newText":""}],"newText":null,"extra":true}
    , false);
    try testing.expect(!emptied.failed);
    try testing.expectEqualStrings(" two three", try dir.readFile(io, "keep.txt", &buffer));
    const cleared = try fixture.call(write,
        \\{"path":"keep.txt","content":"","extra":true}
    , false);
    try testing.expect(!cleared.failed);
    try testing.expectEqualStrings("", try fixture.tmp.dir.readFile(io, "keep.txt", &buffer));
    // A NUL is byte data outside the path.
    const nul = try fixture.call(write,
        \\{"path":"keep.txt","content":"one\u0000two"}
    , false);
    try testing.expect(!nul.failed);
    try testing.expectEqualStrings("one\x00two", try dir.readFile(io, "keep.txt", &buffer));
    const nul_edit = try fixture.call(edit,
        \\{"path":"keep.txt","oldText":"one\u0000two","newText":"three\u0000four"}
    , false);
    try testing.expect(!nul_edit.failed);
    try testing.expectEqualStrings(
        "three\x00four",
        try fixture.tmp.dir.readFile(io, "keep.txt", &buffer),
    );
}

test "harness files: a page read, a folder read, a patch with context, a redone edit and ls" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const created = try fixture.call(write,
        \\{"path":"sub/a.txt","content":"one\ntwo\nthree\nfour\n"}
    , true);
    try testing.expect(!created.failed);
    try testing.expect(std.mem.startsWith(u8, created.text, "Created"));
    try testing.expect(std.mem.find(u8, created.details_json, "+two") != null);
    const page = try fixture.call(read,
        \\{"path":"sub/a.txt","offset":2,"limit":2}
    , false);
    try testing.expectEqualStrings("path: sub/a.txt\nlines: 2-3 of 4\n" ++
        "text[2\t]{line\ttext:raw}:\n  2\ttwo\n  3\tthree\n", page.text);
    const folder = try fixture.call(read, "{\"path\":\"sub\"}", false);
    try testing.expect(folder.failed);
    try testing.expect(std.mem.find(
        u8,
        folder.text,
        "is a folder, not a file: list it with ls{path=...}",
    ) != null);
    const replaced = try fixture.call(edit,
        \\{"path":"sub/a.txt","edits":[{"oldText":"three","newText":"THREE\n3b"}]}
    , true);
    try testing.expect(!replaced.failed);
    try testing.expect(std.mem.find(
        u8,
        replaced.details_json,
        "@@ -1,4 +1,5 @@\\n one\\n two\\n-three\\n+THREE\\n+3b\\n four",
    ) != null);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "one\ntwo\nTHREE\n3b\nfour\n",
        try fixture.tmp.dir.readFile(testing.io, "sub/a.txt", &buffer),
    );
    // Lines an edit keeps around its change are context, not removed and added again.
    const kept = try fixture.call(edit, "{\"path\":\"sub/a.txt\"," ++
        "\"oldText\":\"two\\nTHREE\\n3b\\nfour\"," ++
        "\"newText\":\"two\\nTHREE\\nnew\\n3b\\nfour\"}", true);
    try testing.expect(std.mem.find(
        u8,
        kept.details_json,
        "@@ -1,5 +1,6 @@\\n one\\n two\\n THREE\\n+new\\n 3b\\n four",
    ) != null);
    // An overwrite: only its change.
    const over = try fixture.call(write,
        \\{"path":"sub/a.txt","content":"one\ntwo\nTHREE\n3b\nfour\n"}
    , true);
    try testing.expect(std.mem.find(u8, over.details_json, "-new\\n") != null);
    try testing.expect(std.mem.find(u8, over.details_json, "-one") == null);
    try testing.expect(std.mem.find(u8, over.details_json, "+one") == null);
    const absent = try fixture.call(edit,
        \\{"path":"sub/a.txt","oldText":"nope","newText":"x"}
    , false);
    try testing.expect(absent.failed);
    try testing.expect(std.mem.find(u8, absent.text, "not found") != null);
    try testing.expect(std.mem.find(u8, absent.text, "already") == null);
    // A redone edit: its oldText is gone and its newText is there.
    const redone = try fixture.call(edit,
        \\{"path":"sub/a.txt","oldText":"three","newText":"THREE\n3b"}
    , false);
    try testing.expect(redone.failed);
    try testing.expect(
        std.mem.find(u8, redone.text, "newText occurs in the original disk text") != null,
    );
    try testing.expect(std.mem.find(u8, redone.text, "does not prove") != null);
    _ = try fixture.call(write, "{\"path\":\"b.txt\",\"content\":\"x x\"}", false);
    const twice = try fixture.call(
        edit,
        "{\"path\":\"b.txt\",\"oldText\":\"x\",\"newText\":\"y\"}",
        false,
    );
    try testing.expect(twice.failed);
    try testing.expect(std.mem.find(u8, twice.text, "more than once") != null);
    const listed = try fixture.call(ls, "{}", false);
    try testing.expectEqualStrings("dirs[1]: sub\nfiles[1]: b.txt\n", listed.text);
}

/// The added and removed lines of a call's patch (its details' "patch" field).
fn patch_counts(arena: std.mem.Allocator, details_json: []const u8) ![2]u32 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, details_json, .{});
    const patch = (value.object.get("patch") orelse return .{ 0, 0 }).string;
    var counts: [2]u32 = .{ 0, 0 };
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "+")) counts[0] += 1;
        if (std.mem.startsWith(u8, line, "-")) counts[1] += 1;
    }
    return counts;
}

test "harness files: a patch counts only the changed lines of a long file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..3000) |i| try text.print(arena, "line {d}\n", .{i});
    const original = text.items;
    try fixture.put("long.txt", original);
    const Step = struct { args: []const u8, add: u32, del: u32 };
    const steps = [_]Step{
        .{ .args =
        \\{"path":"long.txt","oldText":"line 1500\n","newText":"changed 1500\n"}
        , .add = 1, .del = 1 },
        // One replacement with separated changes and unchanged middle lines.
        .{ .args =
        \\{"path":"long.txt","oldText":"line 10\nline 11\nline 12\nline 13",
        \\"newText":"changed 10\nline 11\nline 12\nchanged 13"}
        , .add = 2, .del = 2 },
        // One call counts its original-to-final change, not the steps between.
        .{ .args =
        \\{"path":"long.txt","edits":[{"oldText":"changed 10","newText":"again 10"},
        \\{"oldText":"again 10","newText":"final 10"}]}
        , .add = 1, .del = 1 },
        // Replacements that cancel have no net change.
        .{ .args =
        \\{"path":"long.txt","edits":[{"oldText":"final 10","newText":"temporary"},
        \\{"oldText":"temporary","newText":"final 10"}]}
        , .add = 0, .del = 0 },
    };
    for (steps) |step| {
        const result = try fixture.call(edit, step.args, true);
        try testing.expect(!result.failed);
        const counts = try patch_counts(arena, result.details_json);
        try testing.expectEqual(step.add, counts[0]);
        try testing.expectEqual(step.del, counts[1]);
    }
    const io = testing.io;
    const before = try fixture.tmp.dir.readFileAlloc(io, "long.txt", arena, .unlimited);
    const failed = try fixture.call(edit,
        \\{"path":"long.txt","edits":[{"oldText":"final 10","newText":"not saved"},
        \\{"oldText":"missing text","newText":"oops"}]}
    , true);
    try testing.expect(failed.failed);
    try testing.expectEqualStrings("", failed.details_json);
    const after = try fixture.tmp.dir.readFileAlloc(io, "long.txt", arena, .unlimited);
    try testing.expectEqualStrings(before, after);
    // A whole-file write keeps the unchanged middle lines out of its patch.
    try fixture.put("long.txt", original);
    const once = try std.mem.replaceOwned(u8, arena, original, "line 10\n", "changed 10\n");
    const changed = try std.mem.replaceOwned(u8, arena, once, "line 2000\n", "changed 2000\n");
    var args: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .path = "long.txt", .content = changed }, .{}, &args.writer);
    const wrote = try fixture.call(write, args.written(), true);
    try testing.expect(!wrote.failed);
    const counts = try patch_counts(arena, wrote.details_json);
    try testing.expectEqual(2, counts[0]);
    try testing.expectEqual(2, counts[1]);
}

test "harness files: an edit and a write keep the file mode and write through a link" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    try dir.writeFile(io, .{
        .sub_path = "run.sh",
        .data = "echo a\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    // The create mode passes through the umask: set the mode the test needs.
    try dir.setFilePermissions(io, "run.sh", .fromMode(0o755), .{});
    const edited = try fixture.call(edit, "{\"path\":\"run.sh\",\"oldText\":\"echo a\"," ++
        "\"newText\":\"echo b\"}", false);
    try testing.expect(!edited.failed);
    const after_edit = try dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(0o755, after_edit.permissions.toMode() & 0o777);
    _ = try fixture.call(write, "{\"path\":\"run.sh\",\"content\":\"echo c\\n\"}", false);
    const after_write = try dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(0o755, after_write.permissions.toMode() & 0o777);
    try fixture.put("real/conf.txt", "x = 1\n");
    try dir.symLink(io, "real/conf.txt", "conf.txt", .{});
    const linked = try fixture.call(edit, "{\"path\":\"conf.txt\",\"oldText\":\"x = 1\"," ++
        "\"newText\":\"x = 2\"}", false);
    try testing.expect(!linked.failed);
    try testing.expectEqualStrings("Edited conf.txt (1 change)", linked.text);
    const link = try dir.statFile(io, "conf.txt", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.sym_link, link.kind);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("x = 2\n", try dir.readFile(io, "real/conf.txt", &buffer));
}

test "harness files: the details of a write and an edit carry the unified patch" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A new file: every line is added.
    const created = try fixture.call(
        write,
        "{\"path\":\"p.txt\",\"content\":\"a\\nb\\nc\\n\"}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":6,\"created\":true,\"patch\":\"@@ -0,0 +1,3 " ++
            "@@\\n+a\\n+b\\n+c\\n\"}",
        created.details_json,
    );
    // A small edit: the changed line with its context.
    const edited = try fixture.call(
        edit,
        "{\"path\":\"p.txt\",\"oldText\":\"b\",\"newText\":\"B\"}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"edits\":1,\"line\":2,\"patch\":\"@@ -1,3 +1,3 @@\\n " ++
            "a\\n-b\\n+B\\n c\\n\"}",
        edited.details_json,
    );
    // A write over a file diffs against the old text.
    const wrote = try fixture.call(write, "{\"path\":\"p.txt\",\"content\":\"a\\nB\\n\"}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":4,\"created\":false,\"patch\":\"@@ -1,3 +1,2 @@\\n a\\n " ++
            "B\\n-c\\n\"}",
        wrote.details_json,
    );
    // A binary side gets no patch.
    const binary = try fixture.call(write, "{\"path\":\"p.txt\",\"content\":\"a\\u0000b\"}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":3,\"created\":false}",
        binary.details_json,
    );
    // Two texts that share no line are past the diff budget: the patch is marked coarse.
    const arena = fixture.arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(arena, "{\"path\":\"q.txt\",\"content\":\"");
    for (0..2000) |i| {
        try old.print(arena, "a{d}\n", .{i});
        try args.print(arena, "b{d}\\n", .{i});
    }
    try args.appendSlice(arena, "\"}");
    try fixture.put("q.txt", old.items);
    const coarse = try fixture.call(write, args.items, true);
    try testing.expect(std.mem.endsWith(u8, coarse.details_json, ",\"patch_coarse\":true}"));
    try testing.expect(std.mem.find(u8, coarse.details_json, "\"patch\":\"@@ -1,") != null);
}

/// n lines "l1".."lN", with "x = 1" at the lines in `at`.
fn near_lines(arena: std.mem.Allocator, n: usize, at: []const usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (1..n + 1) |i| {
        if (std.mem.findScalar(usize, at, i) != null)
            try out.appendSlice(arena, "x = 1\n")
        else
            try out.print(arena, "l{d}\n", .{i});
    }
    return out.items;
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

// reference: src/harness/edit_batch_test.odin:12
test "harness edit: ambiguity shows exact context for a retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.context.outcome = .empty;
    const arena = fixture.arena_state.allocator();
    const first_disk = "left\nsame\nright\nother\nsame\nend\n";
    const cases = [_][5][]const u8{
        .{ first_disk, "same", ":2:1", ":5:1", "     1\tleft\n     2\tsame\n     3\tright" },
        .{
            "one\nsame\npair\nend\nother\nsame\npair\nstop\n",
            "same\npair",
            ":2:1",
            ":6:1",
            "     2\tsame\n     3\tpair",
        },
        .{ "banana\n", "ana", ":1:2", ":1:4", "     1\tbanana" },
        .{ "é猫é猫\n", "猫", ":1:3", ":1:8", "     1\té猫é猫" },
        .{ "a\na\na\na\na\n", "a", ":1:1", ":3:1", "Partial output" },
        .{ "head\n\nend\n\n", "\n", ":1:5", ":2:1", "     2\t\n" },
    };
    for (cases) |case| {
        try fixture.put("file.txt", case[0]);
        const args = try json(arena, .{
            .path = "file.txt",
            .oldText = case[1],
            .newText = "replacement",
        });
        const result = try fixture.call(edit, args, false);
        try testing.expect(result.failed);
        try expect_edit_text(result.text, "more than once");
        try expect_edit_text(result.text, "Expand oldText with exact surrounding context " ++
            "until it is unique");
        try expect_edit_text(result.text, try arena.print("file.txt{s}", .{case[2]}));
        try expect_edit_text(result.text, try arena.print("file.txt{s}", .{case[3]}));
        try expect_edit_text(result.text, case[4]);
        try expect_edit_text(result.text, "original disk bytes");
        try expect_edit_text(result.text, "Nothing from this call was written");
        try testing.expectEqualStrings(case[0], try disk(&fixture, "file.txt"));
    }
    try fixture.put("file.txt", first_disk);
    const retry = try fixture.call(edit,
        \\{"path":"file.txt","oldText":"left\nsame\nright","newText":"left\nchanged\nright"}
    , false);
    try testing.expect(!retry.failed);
    try testing.expectEqualStrings(
        "left\nchanged\nright\nother\nsame\nend\n",
        try disk(&fixture, "file.txt"),
    );
    // The repeated-edit diagnostic includes a lead line before the bounded context.
    const lead = "edit 1: oldText is found more than once in file.txt. " ++
        "Expand oldText with exact surrounding context until it is unique.";
    const many_disk = try arena.alloc(u8, 10_000);
    @memset(many_disk, 'a');
    const many = try edit_match.repeated(arena, many_disk, "aa", 1, "file.txt", false);
    try testing.expectEqual(edit_match.AMBIGUITY_CANDIDATES, std.mem.count(u8, many, "file.txt:"));
    try testing.expect(std.mem.find(u8, many, "file.txt:1:4") == null);
    try expect_edit_text(many, "No exhaustive count");
    var huge: ["é猫".len * 10_000]u8 = undefined;
    for (0..10_000) |index| @memcpy(huge[index * "é猫".len ..][0.."é猫".len], "é猫");
    const huge_disk = try arena.print(
        "{s}Target{s}\n{s}Target{s}",
        .{ &huge, &huge, &huge, &huge },
    );
    const clipped = try edit_match.repeated(arena, huge_disk, "Target", 1, "file.txt", false);
    const hint = clipped[lead.len..];
    try testing.expect(std.unicode.utf8ValidateSlice(hint));
    try testing.expect(hint.len <= edit_match.AMBIGUITY_BYTES);
    try expect_edit_text(hint, "line clipped");
    try expect_edit_text(hint, "Target");
    try testing.expect(std.mem.count(u8, hint, "\t") <= edit_match.AMBIGUITY_LINES);
    try expect_edit_text(hint, "Partial output");
    var huge_path: ["猫".len * 2000]u8 = undefined;
    for (0..2000) |index| @memcpy(huge_path[index * "猫".len ..][0.."猫".len], "猫");
    const long_path = try edit_match.repeated(arena, "aa", "a", 1, &huge_path, false);
    const tail = long_path[lead.len - "file.txt".len + huge_path.len ..];
    try testing.expect(std.unicode.utf8ValidateSlice(tail));
    try testing.expect(tail.len <= edit_match.AMBIGUITY_BYTES);
    try expect_edit_text(tail, "Partial output");
    try fixture.put("file.txt", "disk original\n");
    const staged = try fixture.call(edit,
        \\{"path":"file.txt","edits":[{"oldText":"disk original","newText":"staged\nstaged"},
    ++
        \\{"oldText":"staged","newText":"changed"}]}
    , false);
    try testing.expect(staged.failed);
    try expect_edit_text(staged.text, "file.txt:1:1");
    try expect_edit_text(staged.text, "file.txt:2:1");
    try expect_edit_text(staged.text, "     1\tstaged");
    try expect_edit_text(staged.text, "NOT current disk bytes");
    try expect_edit_text(staged.text, "rebuild the full batch");
    try testing.expect(std.mem.find(u8, staged.text, "original disk bytes") == null);
    try expect_edit_text(staged.text, "Nothing from this call was written");
    try testing.expectEqualStrings("disk original\n", try disk(&fixture, "file.txt"));
}

// reference: src/harness/edit_batch_test.odin:66
test "harness edit: batch diagnostics use original disk bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.context.outcome = .empty;
    const cases = [_]struct {
        original: []const u8,
        args: []const u8,
        want: []const u8,
        absent: []const u8,
    }{
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"B"},
        ++
            \\{"oldText":"X","newText":"B"}]}
        , .want = "after earlier staged edits", .absent = "newText occurs" },
        .{ .original = "value := 1\n", .args =
        \\{"path":"file.txt","edits":[{"oldText":"1","newText":"2"},
        ++
            \\{"oldText":"value:=2","newText":"value := 3"}]}
        , .want = "value := 1", .absent = "value := 2" },
        .{ .original = "A\nB\n", .args =
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"C"},
        ++
            \\{"oldText":"X","newText":"B"}]}
        , .want = "does not prove this edit was applied", .absent = "probably applied" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"B B"},
        ++
            \\{"oldText":"B","newText":"C"}]}
        , .want = "NOT current disk bytes", .absent = "the file there now" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"B"},
        ++
            \\{"oldText":"","newText":"C"}]}
        , .want = "oldText is empty", .absent = "already" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"B"},{"oldText":"X"}]}
        , .want = "invalid edit arguments", .absent = "already" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[]}
        , .want = "no edits", .absent = "already" },
    };
    for (cases) |case| {
        try fixture.put("file.txt", case.original);
        const result = try fixture.call(edit, case.args, false);
        try testing.expect(result.failed);
        try expect_edit_text(result.text, case.want);
        try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
        try expect_edit_text(
            result.text,
            "Nothing from this call was written to the target file.",
        );
        try testing.expectEqualStrings(case.original, try disk(&fixture, "file.txt"));
    }
    const chained = try fixture.call(edit,
        \\{"path":"file.txt","edits":[{"oldText":"A","newText":"B"},
    ++
        \\{"oldText":"B","newText":"C"}]}
    , false);
    try testing.expect(!chained.failed);
    try testing.expectEqualStrings("C", try disk(&fixture, "file.txt"));
}

// no reference test: git grep 'oldText (exact file bytes' at a0301b53d.
test "harness edit: exact indentation hint uses only a unique original disk span" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const original = "\t\tanchor(\"file\")\n";
    try fixture.put("f.txt", original);
    const miss = try fixture.call(edit,
        \\{"path":"f.txt","oldText":"\t\t\tanchor(\"file\")\n","newText":"x"}
    , false);
    try testing.expect(miss.failed);
    try expect_edit_text(
        miss.text,
        "\noldText (exact file bytes, Lua string): \"\\t\\tanchor(\\\"file\\\")\\n\"\n",
    );
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));

    const batch = try fixture.call(edit,
        \\{"path":"f.txt","edits":[{"oldText":"\t\t","newText":" "},
    ++
        \\{"oldText":"\t\t\tanchor(\"file\")","newText":"x"}]}
    , false);
    try testing.expect(batch.failed);
    try expect_edit_text(
        batch.text,
        "\noldText (exact file bytes, Lua string): \"\\t\\tanchor(\\\"file\\\")\"\n",
    );
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));

    const ambiguous = original ++ "    anchor(\"file\")\n";
    try fixture.put("f.txt", ambiguous);
    const repeated = try fixture.call(edit,
        \\{"path":"f.txt","oldText":"\t\t\tanchor(\"file\")","newText":"x"}
    , false);
    try testing.expect(repeated.failed);
    try testing.expect(std.mem.find(u8, repeated.text, "oldText (exact file bytes") == null);
    try testing.expectEqualStrings(ambiguous, try disk(&fixture, "f.txt"));

    const regular = try fixture.call(edit,
        \\{"path":"f.txt","oldText":"not in file","newText":"x"}
    , false);
    try testing.expect(regular.failed);
    try testing.expectEqualStrings(
        "edit 1: oldText not found in f.txt (it must match exactly, whitespace included). " ++
            "Original disk context (earlier edits in this batch were not applied): " ++
            "No line of oldText is in the file: read the file again. " ++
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

// reference: src/harness/edit_retry_test.odin:11
test "harness edit: a missing oldText gets the hint, the near lines and a retry that applies as sent" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file = "a\nfoo(1)\nbar(2)\nc\n";
    try fixture.put("f.txt", file);
    const miss = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"oldText\":\"foo(1)\\nbar(3)\\n\",\"newText\":\"foo(1)\\nbar(4)\\n" ++
            "\"}",
        false,
    );
    try testing.expect(miss.failed);
    try testing.expectEqualStrings("edit 1: oldText not found in f.txt (it must match exactly, " ++
        "whitespace included). Original disk context (earlier edits in this batch were not " ++
        "applied): " ++
        "Its lines 1-1 match file lines 2-2 (indentation ignored); its line 2 \"bar(3)\" " ++
        "differs from file line 3 \"bar(2)\"." ++
        "\nnearest to oldText line 2: f.txt:3; the file there now (copy oldText from it):\n     " ++
        "1\ta\n     2\tfoo(1)\n     3\tbar(2)\n     4\tc\n     5\t" ++
        "\nIf the file lines at f.txt:2 are the ones oldText meant: this edit replaces them " ++
        "with your newText; a failed edit writes nothing.\ntools.edit{path=\"f.txt\", " ++
        "oldText=[=[foo(1)\nbar(2)\n]=], newText=[=[foo(1)\nbar(4)\n]=], near=2}" ++
        " Nothing from this call was written to the target file.", miss.text);
    try testing.expectEqualStrings(file, try disk(&fixture, "f.txt"));
    // The retry as sent applies.
    const again = try fixture.call(edit, "{\"path\":\"f.txt\",\"oldText\":\"foo(1)\\nbar(2)\\n\"" ++
        ",\"newText\":\"foo(1)\\nbar(4)\\n\",\"near\":2}", false);
    try testing.expectEqualStrings("Edited f.txt (1 change)", again.text);
    try testing.expectEqualStrings("a\nfoo(1)\nbar(4)\nc\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", file);
    fixture.context.outcome = .empty;
    const disabled = try fixture.call(edit,
        \\{"path":"f.txt","oldText":"foo(1)\nbar(3)\n","newText":"foo(1)\nbar(4)\n"}
    , false);
    try testing.expect(std.mem.find(u8, disabled.text, "If the file lines") == null);
    fixture.context.outcome = .initOne(.near);
    // No close line: no retry.
    const far = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"oldText\":\"zzz qqq\\n\",\"newText\":\"y\"}",
        false,
    );
    try testing.expect(std.mem.find(u8, far.text, "If the file lines") == null);
    // A batch: no retry; the edit says it came after the others.
    const batch = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"a\\n\"," ++
        "\"newText\":\"b\\n\"},{\"oldText\":\"foo(1)\\nbar(3)\\n\",\"newText\":\"x\"}]}", false);
    try testing.expect(std.mem.startsWith(
        u8,
        batch.text,
        "edit 2: oldText not found in f.txt after earlier staged edits (it must",
    ));
    try testing.expect(std.mem.find(u8, batch.text, "If the file lines") == null);
    // The long brackets of the retry are ones its text does not close.
    const brackets = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"oldText\":\"bar(3)\",\"newText\":\"x ]=]\"}",
        false,
    );
    try testing.expect(std.mem.find(
        u8,
        brackets.text,
        "oldText=[=[bar(2)]=], newText=[==[x ]=]]==], near=3}",
    ) != null);
    // A newText that is in the file: a clue, not a proof.
    try fixture.put("g.txt", "A\nB\n");
    const clue = try fixture.call(edit, "{\"path\":\"g.txt\",\"edits\":[{\"oldText\":\"A\"," ++
        "\"newText\":\"C\"},{\"oldText\":\"X\",\"newText\":\"B\"}]}", false);
    try testing.expect(std.mem.find(u8, clue.text, ". newText occurs in the original disk text; " ++
        "this may indicate an earlier edit, but does not prove this edit was applied. " ++
        "Original disk context") != null);
    try testing.expectEqualStrings("A\nB\n", try disk(&fixture, "g.txt"));
    // A missing file names the nearest folder. A checkout of its own: the hint looks for the
    // same name in it, not in the live checkout around .zig-cache.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    const gone = try fixture.call(
        edit,
        "{\"path\":\"gone.txt\",\"oldText\":\"a\",\"newText\":\"b\"}",
        false,
    );
    try testing.expect(std.mem.startsWith(
        u8,
        gone.text,
        "cannot read gone.txt: Not_Exist\nNearest folder that exists: .",
    ));
    try testing.expect(
        std.mem.endsWith(u8, gone.text, " Nothing from this call was written to the target file."),
    );
}

test "harness edit: a single miss gives the retry only with near" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("x", "abcdY");
    const prefix = "edit 1: oldText not found in x (it must match exactly, " ++
        "whitespace included). Original disk context (earlier edits in this batch were not " ++
        "applied): No line of oldText is in the file: read the file again.\n" ++
        "nearest to oldText line 1: x:1; the file there now (copy oldText from it):\n     1\tabcdY";
    const retry = "\nIf the file lines at x:1 are the ones oldText meant: this edit replaces " ++
        "them with your newText; a failed edit writes nothing.\ntools.edit{path=\"x\", " ++
        "oldText=[=[abcdY]=], newText=[=[Z]=], near=1}";
    const suffix = " Nothing from this call was written to the target file.";
    for ([_]bool{ true, false }) |near| {
        fixture.context.outcome.setPresent(.near, near);
        for ([_][]const u8{
            \\{"path":"x","oldText":"abcdX","newText":"Z"}
            ,
            \\{"path":"x","edits":[{"oldText":"abcdX","newText":"Z"}]}
            ,
        }) |args| {
            const miss = try fixture.call(edit, args, false);
            try testing.expect(miss.failed);
            const expected = if (near) prefix ++ retry ++ suffix else prefix ++ suffix;
            try testing.expectEqualStrings(expected, miss.text);
            try testing.expectEqualStrings("abcdY", try disk(&fixture, "x"));
        }
    }
}

// reference: src/harness/edit_near_test.odin:22
test "harness edit: near=LINE picks the match of a repeated oldText closest to the line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    fixture.context.outcome = .initOne(.near);
    const two = try near_lines(arena, 30, &.{ 2, 20 });
    const args = "{{\"path\":\"f.txt\",\"oldText\":\"x = 1\",\"newText\":\"x = 2\",\"near\":{d}}}";
    // Each of two matches.
    try fixture.put("f.txt", two);
    try testing.expectEqualStrings(
        "Edited f.txt (1 change)",
        (try fixture.call(edit, try arena.print(args, .{3}), false)).text,
    );
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 2\nl3\n"));
    const tail = two["l1\nx = 1\n".len..];
    try testing.expectEqualStrings(
        try arena.print("l1\nx = 2\n{s}", .{tail}),
        try disk(&fixture, "f.txt"),
    );
    try fixture.put("f.txt", two);
    const second = try fixture.call(edit, try arena.print(args, .{18}), false);
    try testing.expect(!second.failed);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l1\nx = 1\n") != null);
    try testing.expectStringStartsWith(try disk(&fixture, "f.txt"), "l1\nx = 1\n");
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l19\nx = 2\nl21\n") != null);
    // A tie fails.
    try fixture.put("f.txt", two);
    const tie = try fixture.call(edit, try arena.print(args, .{11}), false);
    try testing.expect(
        std.mem.startsWith(u8, tie.text, "edit 1: oldText is found more than once in f.txt."),
    );
    try testing.expect(tie.failed);
    try expect_edit_text(tie.text, "Expand oldText");
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    // The closest match more than 40 lines away fails; 40 lines away is picked.
    const far = try near_lines(arena, 120, &.{ 2, 100 });
    try fixture.put("f.txt", far);
    const beyond = try fixture.call(edit, try arena.print(args, .{50}), false);
    try testing.expect(beyond.failed);
    try expect_edit_text(beyond.text, "oldText is found more than once");
    try testing.expectEqualStrings(far, try disk(&fixture, "f.txt"));
    try testing.expect(!(try fixture.call(edit, try arena.print(args, .{42}), false)).failed);
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 2\n"));
    // One match: near is not read, however far.
    try fixture.put("f.txt", try near_lines(arena, 10, &.{5}));
    try testing.expect(!(try fixture.call(edit, try arena.print(args, .{1000}), false)).failed);
    try expect_edit_text(try disk(&fixture, "f.txt"), "l4\nx = 2\nl6\n");
    // In a batch, near counts the lines after the earlier edits: the matches move to 11 and 19.
    try fixture.put("f.txt", try near_lines(arena, 20, &.{ 2, 10 }));
    const batch = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"l1\\n\"," ++
        "\"newText\":\"a\\na\\na\\na\\na\\na\\na\\na\\na\\na\\n\"},{\"oldText\":\"x = 1\"," ++
        "\"newText\":\"x = 2\",\"near\":12}]}", false);
    try testing.expectEqualStrings("Edited f.txt (2 changes)", batch.text);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "a\nx = 2\nl3\n") != null);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l9\nx = 1\n") != null);
    try fixture.put("f.txt", two);
    fixture.context.outcome = .empty;
    const disabled = try fixture.call(edit, try arena.print(args, .{3}), false);
    const plain = try fixture.call(edit,
        \\{"path":"f.txt","oldText":"x = 1","newText":"x = 2"}
    , false);
    try testing.expect(disabled.failed);
    try expect_edit_text(disabled.text, "oldText is found more than once");
    try testing.expectEqualStrings(plain.text, disabled.text);
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    // A repeat in the text after earlier edits: its candidates are no disk places.
    try fixture.put("f.txt", "disk original\n");
    const staged = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"disk " ++
        "original\",\"newText\":\"staged\\nstaged\"},{\"oldText\":\"staged\"," ++
        "\"newText\":\"changed\"}]}", false);
    try testing.expect(std.mem.find(u8, staged.text, "f.txt:1:1\n     1\tstaged\n") != null);
    try testing.expect(std.mem.find(u8, staged.text, "NOT current disk bytes") != null);
    try testing.expectEqualStrings("disk original\n", try disk(&fixture, "f.txt"));
}

// reference: src/harness/edit_staged_test.odin:12
test "harness edit: staged fallback leaves ordinary replies unchanged" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const original = "a\nx = 1\nb\nc\n";
    const two =
        \\{"path":"f.txt","edits":[{"oldText":"b\n","newText":"b\nx = 1\n"},
    ++
        \\{"oldText":"x = 1\n","newText":"x = 2\n"}]}
    ;
    const matched = "Edited f.txt (2 changes); edit 2 matched the original text; " ++
        "applied after edit 1";
    fixture.context.outcome = .initOne(.staged);
    try fixture.put("f.txt", original);
    const applied = try fixture.call(edit, two, false);
    try testing.expect(!applied.failed);
    try testing.expectEqualStrings(matched, applied.text);
    try testing.expectEqualStrings("a\nx = 2\nb\nx = 1\nc\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", original);
    const three = try fixture.call(edit,
        \\{"path":"f.txt","edits":[{"oldText":"c\n","newText":"c\nx = 1\n"},
    ++
        \\{"oldText":"b\n","newText":"B\n"},{"oldText":"x = 1\n","newText":"x = 2\n"}]}
    , false);
    try testing.expectEqualStrings(
        "Edited f.txt (3 changes); edit 3 matched the original text; applied after edits 1-2",
        three.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nB\nc\nx = 1\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", original);
    fixture.context.outcome = .empty;
    const off = try fixture.call(edit, two, false);
    try testing.expect(off.failed);
    try expect_edit_text(off.text, "edit 2: oldText is found more than once");
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));
    const plain =
        \\{"path":"f.txt","edits":[{"oldText":"a\n","newText":"A\n"},
    ++
        \\{"oldText":"c\n","newText":"C\n"}]}
    ;
    const plain_off = try fixture.call(edit, plain, false);
    try fixture.put("f.txt", original);
    fixture.context.outcome = .initOne(.staged);
    const plain_on = try fixture.call(edit, plain, false);
    try testing.expectEqualStrings(plain_off.text, plain_on.text);
    try testing.expectEqualStrings("A\nx = 1\nb\nC\n", try disk(&fixture, "f.txt"));
    const overlap = [_][]const u8{
        \\{"path":"f.txt","edits":[{"oldText":"x = 1\n","newText":"y\nx = 1\n"},
        ++
            \\{"oldText":"a\nx = 1\n","newText":"z\n"}]}
        ,
        \\{"path":"f.txt","edits":[{"oldText":"x = 1\nb\n","newText":"x = 1\nb\nx = 1\n"},
        ++
            \\{"oldText":"x = 1\n","newText":"x = 2\n"}]}
        ,
    };
    for (overlap) |args| {
        try fixture.put("f.txt", original);
        fixture.context.outcome = .empty;
        const want = try fixture.call(edit, args, false);
        fixture.context.outcome = .initOne(.staged);
        const got = try fixture.call(edit, args, false);
        try testing.expect(got.failed);
        try expect_edit_text(got.text, "edit 2: oldText");
        try testing.expectEqualStrings(want.text, got.text);
        try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));
    }
    const many_disk = "x = 1\nb\nx = 1\n";
    try fixture.put("f.txt", many_disk);
    fixture.context.outcome = .empty;
    const want = try fixture.call(edit, two, false);
    fixture.context.outcome = .initOne(.staged);
    const many = try fixture.call(edit, two, false);
    try testing.expect(many.failed);
    try expect_edit_text(many.text, "edit 2: oldText is found more than once");
    try testing.expectEqualStrings(want.text, many.text);
    try testing.expectEqualStrings(many_disk, try disk(&fixture, "f.txt"));
    const lines = try near_lines(fixture.arena_state.allocator(), 30, &.{ 2, 20 });
    const both =
        \\{"path":"f.txt","edits":[{"oldText":"l18\n","newText":"x = 1\n"},
    ++
        \\{"oldText":"x = 1","newText":"x = 2","near":19}]}
    ;
    try fixture.put("f.txt", lines);
    fixture.context.outcome = .initOne(.near);
    const near_only = try fixture.call(edit, both, false);
    try testing.expect(near_only.failed);
    try expect_edit_text(near_only.text, "oldText is found more than once");
    fixture.context.outcome = .initMany(&.{ .near, .staged });
    const combined = try fixture.call(edit, both, false);
    try testing.expectEqualStrings(matched, combined.text);
    const combined_disk = try disk(&fixture, "f.txt");
    try testing.expectStringStartsWith(combined_disk, "l1\nx = 1\n");
    try expect_edit_text(combined_disk, "l17\nx = 1\nl19\nx = 2\nl21\n");
    try fixture.put("f.txt", lines);
    fixture.context.outcome = .initOne(.staged);
    const staged_only = try fixture.call(edit, both, false);
    try testing.expect(staged_only.failed);
    try expect_edit_text(staged_only.text, "oldText is found more than once");
    try testing.expectEqualStrings(lines, try disk(&fixture, "f.txt"));
}

test "harness edit: an edits item written against the original file applies there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file = "a\nx = 1\nb\nc\n";
    // Edit 1 adds a copy of edit 2's oldText; edit 2 means the original one.
    try fixture.put("f.txt", file);
    const two = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"b\\n\"," ++
            "\"newText\":\"b\\nx = 1\\n\"},{\"oldText\":\"x = 1\\n\"," ++
            "\"newText\":\"x = 2\\n\"}]}",
        false,
    );
    try testing.expectEqualStrings(
        "Edited f.txt (2 changes); edit 2 matched the original text; applied after edit 1",
        two.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nb\nx = 1\nc\n", try disk(&fixture, "f.txt"));
    // The third edit names the edits before it.
    try fixture.put("f.txt", file);
    const three = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"c\\n\"," ++
        "\"newText\":\"c\\nx = 1\\n\"},{\"oldText\":\"b\\n\",\"newText\":\"B\\n\"}," ++
        "{\"oldText\":\"x = 1\\n\",\"newText\":\"x = 2\\n\"}]}", false);
    try testing.expectEqualStrings(
        "Edited f.txt (3 changes); edit 3 matched the original text; applied after edits 1-2",
        three.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nB\nc\nx = 1\n", try disk(&fixture, "f.txt"));
    // An earlier edit before the match moves it.
    try fixture.put("f.txt", "a\nx = 1\nb\n");
    const moved = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"a\\n\"," ++
        "\"newText\":\"a\\nx = 1\\nq\\n\"},{\"oldText\":\"x = 1\\n\",\"newText\":\"x = " ++
        "2\\n\"}]}", false);
    try testing.expect(!moved.failed);
    try testing.expectEqualStrings("a\nx = 1\nq\nx = 2\nb\n", try disk(&fixture, "f.txt"));
    // A batch that needs no mapping says nothing more.
    try fixture.put("f.txt", file);
    const plain = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"a\\n\"," ++
        "\"newText\":\"A\\n\"},{\"oldText\":\"c\\n\",\"newText\":\"C\\n\"}]}", false);
    try testing.expectEqualStrings("Edited f.txt (2 changes)", plain.text);
    // An original match that overlaps an earlier edit fails: not found, then found more than once.
    try fixture.put("f.txt", file);
    const covered = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"x = " ++
        "1\\n\",\"newText\":\"y\\nx = 1\\n\"},{\"oldText\":\"a\\nx = 1\\n\"," ++
        "\"newText\":\"z\\n\"}]}", false);
    try testing.expect(std.mem.startsWith(
        u8,
        covered.text,
        "edit 2: oldText not found in f.txt after earlier staged edits",
    ));
    const quoted = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"x = " ++
        "1\\nb\\n\",\"newText\":\"x = 1\\nb\\nx = 1\\n\"},{\"oldText\":\"x = 1\\n\"," ++
        "\"newText\":\"x = 2\\n\"}]}", false);
    try testing.expect(
        std.mem.startsWith(u8, quoted.text, "edit 2: oldText is found more than once in f.txt."),
    );
    try testing.expectEqualStrings(file, try disk(&fixture, "f.txt"));
    // Several original matches without near fail.
    try fixture.put("f.txt", "x = 1\nb\nx = 1\n");
    const many = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"b\\n\"," ++
            "\"newText\":\"b\\nx = 1\\n\"},{\"oldText\":\"x = 1\\n\"," ++
            "\"newText\":\"x = 2\\n\"}]}",
        false,
    );
    try testing.expect(
        std.mem.startsWith(u8, many.text, "edit 2: oldText is found more than once in f.txt."),
    );
    try testing.expectEqualStrings("x = 1\nb\nx = 1\n", try disk(&fixture, "f.txt"));
    // near=19 ties in the staged text (lines 18 and 20) and picks line 20 of the original.
    const arena = fixture.arena_state.allocator();
    try fixture.put("f.txt", try near_lines(arena, 30, &.{ 2, 20 }));
    const near = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"oldText\":\"l18\\n\"," ++
            "\"newText\":\"x = 1\\n\"},{\"oldText\":\"x = 1\"," ++
            "\"newText\":\"x = 2\",\"near\":19}]}",
        false,
    );
    try testing.expectEqualStrings(
        "Edited f.txt (2 changes); edit 2 matched the original text; applied after edit 1",
        near.text,
    );
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 1\n"));
    try testing.expect(
        std.mem.find(u8, try disk(&fixture, "f.txt"), "l17\nx = 1\nl19\nx = 2\nl21\n") != null,
    );
}

test "harness edit: without the near and staged pieces near is not read and no item maps to the original" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const off: outcome_pieces.Pieces = .initMany(&.{ .near, .staged });
    fixture.context.outcome = outcome_pieces.DEFAULT.differenceWith(off);
    const arena = fixture.arena_state.allocator();
    const two = try near_lines(arena, 30, &.{ 2, 20 });
    try fixture.put("f.txt", two);
    const near_args = "{\"path\":\"f.txt\",\"oldText\":\"x = 1\",\"newText\":\"x = 2\",\"near\":3}";
    const near = try fixture.call(edit, near_args, false);
    const repeated = ": oldText is found more than once in f.txt.";
    try testing.expectStringStartsWith(near.text, "edit 1" ++ repeated);
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", "a\nx = 1\nb\nc\n");
    const staged_args = "{\"path\":\"f.txt\",\"edits\":[" ++
        "{\"oldText\":\"b\\n\",\"newText\":\"b\\nx = 1\\n\"}," ++
        "{\"oldText\":\"x = 1\\n\",\"newText\":\"x = 2\\n\"}]}";
    const staged = try fixture.call(edit, staged_args, false);
    try testing.expectStringStartsWith(staged.text, "edit 2" ++ repeated);
    try testing.expectEqualStrings("a\nx = 1\nb\nc\n", try disk(&fixture, "f.txt"));
}

test "harness edit: the edit tool takes near at the top and in each edits item" {
    const tool = catalog.TOOLS[@backingInt(catalog.Kind.edit)];
    try testing.expectEqual(
        2,
        std.mem.count(u8, tool.schema_json, "\"near\":{\"type\":\"integer\""),
    );
    try testing.expect(std.mem.endsWith(u8, tool.description, " near=LINE picks the match " ++
        "closest to that line. An edits item written against the original file applies there " ++
        "when it overlaps no earlier item."));
}

// reference: src/harness/notice_test.odin:13
test "harness files: selected search backend appears only in details" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .rg = "/nonexistent/rg-missing" });
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const listing = try find(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"*.txt"}
    ), false, search);
    const matches = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"needle"}
    ), false, search);
    for ([_]Result{ listing, matches }) |result| {
        try testing.expect(!result.failed);
        try testing.expect(std.mem.find(u8, result.text, "search") == null);
        try testing.expect(std.mem.find(u8, result.text, "available") == null);
    }
    try expect_edit_text(matches.text, "\n\"src/a.txt\"[1]{");
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"src/\"[1]: a.txt\n",
        listing.text,
    );
    for ([_]Result{ listing, matches }) |result| {
        try expect_edit_text(result.details_json, "\"search\":");
        try expect_edit_text(result.details_json, "\"wanted\":\"rg\"");
    }
}

test "harness files: grep falls back to the walk when the selected rg cannot start" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("Case Space/Keep.txt", "one\ntwo\nhit\n");
    try fixture.put("Case Space/skip.py", "hit\n");
    try fixture.put("Outside.txt", "hit\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .rg = "absent-rg", .path_env = fixture.context.root });
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"hit","path":"Case Space","glob":"*.txt","expand":"none"}
    ), false, search);
    try testing.expect(!result.failed);
    try testing.expectEqualStrings("Case Space/Keep.txt:3:hit\n", result.text);
    try testing.expectEqualStrings("{\"search\":\"odin\",\"wanted\":\"rg\"}", result.details_json);
}

fn search_gate_refusal(
    ptr: *anyopaque,
    scratch: std.mem.Allocator,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(ptr));
    return if (try gate.allows_read(scratch, path)) "" else "denied";
}

test "harness files: a floor-only directory grep tries fff then launches rg once" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const Gate = @import("../policy/gate.zig");
    const Policy = @import("../policy/check.zig").Policy;
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: Gate = .init(testing.allocator, io, try Policy.load(testing.allocator, &.{}, .{
        .project = root,
        .workspace = root,
    }), .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf 'launch\n' >> ../launches
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/hit.txt", "needle\n");
    for (0..40) |number| try fixture.put(try arena.print("src/file{d}", .{number}), "nothing\n");
    var searcher: Searcher = .init(testing.allocator, io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .path_env = root,
        .fff = .{ .override = @import("test_options").fake_fff },
    });
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none"}
    ), false, .{ .searcher = &searcher, .stop = .after_ms(io, null, 5000) });
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", result.text);
    try testing.expectEqualStrings("launch\n", try disk(&fixture, "launches"));
    try testing.expect(searcher.fff_state == .absent);
}

test "harness files: grep admits ignore inputs before applying them" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/src/.ignore"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.put("src/.ignore", "hit.txt\n");
    try fixture.put("src/hit.txt", "123\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"123","expand":"none"}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    const with = try grep(arena, &fixture.context, args, false, search);
    try testing.expectEqualStrings("src/hit.txt:1:123\n", with.text);
    try fixture.tmp.dir.deleteFile(testing.io, "src/.ignore");
    const without = try grep(arena, &fixture.context, args, false, search);
    try testing.expectEqualStrings(without.text, with.text);
}

test "harness files: a nested recursive exclusion starts one directory search" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/**/private.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" >> ../arguments
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/private.txt", "needle\n");
    try fixture.put("src/hit.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = root });
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none","limit":1}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const with = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", with.text);
    const argv = try disk(&fixture, "arguments");
    try testing.expectEqualStrings("--no-config\n--line-number\n" ++
        "--with-filename\n--no-heading\n--color\nnever\n--null\n-g\n!.env\n-g\n!.env.\n-g\n" ++
        "!.env.{*[^et],e,*[^lt]e,le,*[^p]le,ple,*[^m]ple,mple,*[^a]mple,ample," ++
        "*[^sx]ample,*[^.]sample,xample,*[^e]xample,*[^.]example,te,*[^a]te,ate," ++
        "*[^l]ate,late,*[^p]late,plate,*[^m]plate,mplate,*[^e]mplate,emplate," ++
        "*[^t]emplate,*[^.]template,t,*[^s]t,st,*[^i]st,ist,*[^d]ist,*[^.]dist}" ++
        "\n-g\n!/**/private.txt\n-e\nneedle\n.\n", argv);
}

test "harness files: a refused rg hit changes no count" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/src/private.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" > ../arguments
        \\if test -f private.txt; then printf './private.txt\0001:needle\n'; fi
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/private.txt", "needle\n");
    try fixture.put("src/hit.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = root });
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none","limit":1}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const with = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", with.text);
    const argv = try disk(&fixture, "arguments");
    try testing.expect(std.mem.find(u8, argv, "-g\n!/private.txt\n") != null);
    try testing.expect(std.mem.endsWith(u8, argv, "-e\nneedle\n.\n"));
    try fixture.tmp.dir.deleteFile(testing.io, "src/private.txt");
    const without = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings(without.text, with.text);
    try testing.expectEqualStrings(without.details_json, with.details_json);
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

test "harness files: grep rejects a handle that does not match the admitted path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "const marker = 123;\n");
    const args = "{\"path\":\"src/a.zig\",\"pattern\":\"marker\",\"expand\":\"definition\"}";
    const cold = try fixture.search(grep, args, true);
    try testing.expect(std.mem.find(u8, cold.text, "marker") != null);
    const Probe = struct {
        fn path(_: ?*anyopaque, _: Io.File, buffer: []u8) Io.File.RealPathError!usize {
            const actual = "/other/file.zig";
            @memcpy(buffer[0..actual.len], actual);
            return actual.len;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    fixture.context.io.vtable = &vtable;
    const held = try fixture.search(grep, args, true);
    try testing.expect(std.mem.find(u8, held.text, "const marker") == null);
    try testing.expect(std.mem.find(u8, held.details_json, "const marker") == null);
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
    try fixture.put(".docs/.env", "config = 123\n");
    const policy_check = @import("../policy/check.zig");
    try fixture.put("repo/own", "project\n");
    try fixture.put(".docs/token.zig", "const credential = 123;\n");
    try fixture.put("external.zig", "const external = 123;\n");
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try fixture.tmp.dir.setFilePermissions(io, ".docs", .fromMode(0o755), .{});
    try fixture.tmp.dir.setFilePermissions(io, ".docs/token.zig", .fromMode(0o600), .{});
    for ([_][]const u8{ "visible.zig", ".env.sample" }) |name| {
        const path = try arena.print(".docs/{s}", .{name});
        try fixture.tmp.dir.setFilePermissions(io, path, .fromMode(0o644), .{});
    }
    try fixture.tmp.dir.symLink(io, "../external.zig", ".docs/link.zig", .{});
    const repo = try fixture.tmp.dir.realPathFileAlloc(io, "repo", arena);
    var policy = try policy_check.Policy.load(testing.allocator, &.{
        null,
        \\{"rules":[{"deny":"file.read ~/.docs/private.zig"},{"allow":"file.read **"}]}
    }, .{ .project = repo, .workspace = repo, .home = fixture.context.root });
    defer policy.deinit();
    const admission = struct {
        fn check(
            ptr: *anyopaque,
            scratch: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            const current: *policy_check.Policy = @ptrCast(@alignCast(ptr));
            const ok = try policy_check.allows_canonical_read(
                scratch,
                current,
                path,
                .{ .io = testing.io },
                .{},
            );
            return if (ok) "" else "read refused";
        }
    };
    for ([_][]const u8{ ".env", "private.zig", "token.zig" }) |name| {
        const path = try arena.print("{s}/.docs/{s}", .{ fixture.context.root, name });
        const args = try json(arena, .{ .path = path });
        const result = try policy_check.check(
            arena,
            &policy,
            .{ .tool = "read", .args = args },
            .main,
            .{ .io = io },
            .{},
        );
        try testing.expect(result.verdict.decision == .deny);
    }
    fixture.context.search_scope = .{ .context = &policy, .check = admission.check };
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

test "harness files: structured plain hits have an enclosing end without expansion" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "sample.zig", "sample.unknown" }) |path| {
        try fixture.put(path, "fn example() void {\n    hit();\n}\n");
        const args = try json(fixture.arena_state.allocator(), .{
            .pattern = "hit",
            .path = path,
            .expand = "none",
        });
        const result = try fixture.search(grep, args, true);
        try testing.expect(!result.failed);
        try testing.expect(std.mem.find(u8, result.details_json, "\"symbol\":\"example\"") != null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"last\":3") != null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"def\":") == null);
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

test "harness files: public find selects rg and reports its glob error" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("hit.txt", "hit\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
        .order = .rg,
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    for ([_][]const u8{ "*.txt", "*.miss", "[" }, 0..) |pattern, index| {
        const args = Args.parse(arena, try json(arena, .{ .pattern = pattern }));
        const result = try find(arena, &fixture.context, args, false, search);
        try testing.expectEqualStrings("{\"search\":\"rg\"}", result.details_json);
        try testing.expectEqual(index == 2, result.failed);
        switch (index) {
            0 => try testing.expect(std.mem.find(u8, result.text, "hit.txt") != null),
            1 => try testing.expectEqualStrings("No files", result.text),
            else => try testing.expect(std.mem.startsWith(
                u8,
                result.text,
                "search failed (exit 2)",
            )),
        }
    }
    inline for (.{ grep, find }) |tool| {
        const result = try fixture.search(tool, "{\"pattern\":\"\"}", false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings("pattern is empty", result.text);
    }
}

test "harness files: piece refusals use the folder text and the exact binary probe" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var data: [8001]u8 = @splat('a');
    data[8000] = 0;
    try fixture.put("folder/probe", &data);
    const folder = try fixture.call(read,
        \\{"path":"folder","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("folder is a folder, not a file: list it with " ++
        "ls{path=...} or find{pattern=\"dir/**/*.ext\"}", folder.text);
    const request = "{\"path\":\"folder/probe\",\"whole\":true,\"byte\":0}";
    const allowed = try fixture.call(read, request, false);
    try testing.expect(!allowed.failed);
    try testing.expectEqualSlices(u8, &data, allowed.text[5..]);
    data[7999] = 0;
    try fixture.put("folder/probe", &data);
    const refused = try fixture.call(read, request, false);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("folder/probe is a binary file (8001 bytes)", refused.text);
}

test "harness files: internal byte reads return bounded pieces and the file size" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const three_parts = 2 * RAW_PAGE_BYTES_MAX + 1;
    const data = try arena.alloc(u8, three_parts);
    for (data, 0..) |*byte, i| byte.* = @truncate(i);
    for ([_]usize{ 3, RAW_PAGE_BYTES_MAX, RAW_PAGE_BYTES_MAX + 1, three_parts }) |size| {
        try fixture.put("piece.bin", data[0..size]);
        for ([_]usize{ 0, RAW_PAGE_BYTES_MAX, 2 * RAW_PAGE_BYTES_MAX, size, size + 1 }) |byte| {
            const args = try json(arena, .{
                .path = "piece.bin",
                .whole = true,
                .byte = byte,
                .bytes = true,
            });
            const result = try fixture.call(read, args, false);
            try testing.expect(!result.failed);
            const head, const part = std.mem.cutScalar(u8, result.text, '\n') orelse
                return error.TestUnexpectedResult;
            try testing.expectEqual(size, try std.fmt.parseUnsigned(usize, head, 10));
            const start = @min(byte, size);
            try testing.expectEqualSlices(
                u8,
                data[start..@min(start + RAW_PAGE_BYTES_MAX, size)],
                part,
            );
        }
    }
    const raw = try fixture.call(read, "{\"path\":\"piece.bin\",\"whole\":true,\"byte\":0}", false);
    try testing.expect(raw.failed);
    try testing.expect(std.mem.find(u8, raw.text, "binary file") != null);
    const large = try fixture.tmp.dir.createFile(testing.io, "large.bin", .{});
    defer large.close(testing.io);
    try large.setLength(testing.io, RAW_BYTES_MAX + 1);
    const refused = try fixture.call(read,
        \\{"path":"large.bin","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("large.bin is 8388609 bytes, over the 8388608 of read_all, " ++
        "nothing read: stream it with for l, n in lines(path) do ... end (any size), " ++
        "or page it with tools.read{path=..., offset=N, limit=M}", refused.text);
    try fixture.put(".env", "refused bytes");
    fixture.context.library_root = fixture.context.root;
    fixture.context.library_name = "lib";
    fixture.context.library_scope = .{ .context = &fixture, .check = struct {
        fn refuse(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) error{OutOfMemory}![]const u8 {
            return "denied";
        }
    }.refuse };
    const hidden = try fixture.call(read,
        \\{"path":".env","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(hidden.failed);
    const ordinary = try fixture.call(read, "{\"path\":\".env\"}", false);
    try testing.expect(ordinary.failed);
    try testing.expectEqualStrings(ordinary.text, hidden.text);
}

test "harness files: a read under a library root quotes its path line as the absolute path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("core/types.txt", "one\ntwo\n");
    try fixture.put("core/a b.txt", "one\n");
    fixture.context.library_root = fixture.context.root;
    fixture.context.library_name = "lib";
    fixture.context.library_handle = fixture.tmp.dir;
    fixture.context.library_scope = .{ .context = &fixture, .check = struct {
        fn allow(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}![]const u8 {
            return "";
        }
    }.allow };
    const plain = try fixture.call(read, "{\"path\":\"core/types.txt\"}", false);
    try testing.expectEqualStrings("path: lib:core/types.txt\nlines: 1-2 of 2\n" ++
        "text[2\t]{line\ttext:raw}:\n  1\tone\n  2\ttwo\n", plain.text);
    const blank = try fixture.call(read, "{\"path\":\"core/a b.txt\"}", false);
    try testing.expectEqualStrings("path: lib:core/a b.txt\nlines: 1-1 of 1\n" ++
        "text[1\t]{line\ttext:raw}:\n  1\tone\n", blank.text);
}

test "harness files: the folded miss hint uses the answering line search once" {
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
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$*" >> ../calls
        \\case " $* " in
        \\  *' --files '*) printf './hit.txt\000';;
        \\  *' -i '*' -e word '*) printf './hit.txt\0001:WORD\n./hit.txt\0002:WORD\n';;
        \\  *) exit 1;;
        \\esac
        \\
        ,
    });
    try fixture.put("src/hit.txt", "WORD\nWORD\n");
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = fixture.context.root });
    for ([_][]const u8{ "word", "absent" }, [_][]const u8{
        "No matches. With ignoreCase=true: 2 lines, the first src/hit.txt:1:WORD",
        "No matches",
    }) |pattern, expected| {
        const args = try json(arena, .{
            .path = "src",
            .pattern = pattern,
            .glob = "*.txt",
            .expand = "none",
        });
        const result = try grep(arena, &fixture.context, Args.parse(arena, args), false, .{
            .searcher = &searcher,
            .stop = .{ .io = io },
        });
        try testing.expectEqualStrings(expected, result.text);
        var calls = std.mem.tokenizeScalar(u8, try disk(&fixture, "calls"), '\n');
        const first = calls.next() orelse return error.MissingSearch;
        try testing.expect(std.mem.startsWith(u8, first, "--no-config --line-number "));
        try testing.expect(std.mem.endsWith(u8, first, try arena.print(" -e {s} .", .{pattern})));
        const paths = calls.next() orelse return error.MissingGlobCheck;
        try testing.expect(std.mem.find(u8, paths, "--files") != null);
        const folded = calls.next() orelse return error.MissingHint;
        try testing.expectEqualStrings(try std.mem.replaceOwned(
            u8,
            arena,
            first,
            "--null ",
            "--null -i ",
        ), folded);
        try testing.expect(calls.next() == null);
        try fixture.tmp.dir.deleteFile(io, "calls");
    }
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

test "harness files: scoped find reports failures from its admission walk" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    var canceled: std.atomic.Value(bool) = .init(false);
    fixture.context.search_scope = .{ .context = &canceled, .check = struct {
        fn admit(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, std.fs.path.basename(path), "trigger")) flag.store(true, .release);
            return "";
        }
    }.admit };
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(io, &canceled, 5000) };
    try fixture.put("locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{}) catch unreachable;
    const locked = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"locked","pattern":"*"}
    ), false, search);
    // A readable root with a folder inside that does not open: the walk fails after the root check.
    try fixture.put("nest/locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0o700), .{}) catch
        unreachable;
    const nested = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"nest","pattern":"*"}
    ), false, search);
    try fixture.put("open/trigger", "x");
    const stopped_find = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"open","pattern":"*"}
    ), false, search);
    try testing.expect(locked.failed);
    try testing.expect(stopped_find.failed);
    try testing.expectEqualStrings("search path \"locked\": Permission_Denied; verify the path " ++
        "before searching", locked.text);
    // The root check fails before a backend runs: no backend answered.
    try testing.expectEqualStrings("", locked.details_json);
    try testing.expect(nested.failed);
    try testing.expectEqualStrings(try arena.print("cannot list {s}/nest/locked: {s}", .{
        fixture.context.root, missing_path.word(error.AccessDenied),
    }), nested.text);
    try testing.expectEqualStrings("search cancelled", stopped_find.text);
    const details = "{\"search\":\"odin\",\"wanted\":\"rg\"}";
    try testing.expectEqualStrings(details, nested.details_json);
    try testing.expectEqualStrings(details, stopped_find.details_json);
}

test "harness files: find failures report the backend that answered" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const args = Args.parse(arena, "{\"pattern\":\"*\"}");
    var canceled: std.atomic.Value(bool) = .init(true);
    const stopped_find = try find(arena, &fixture.context, args, false, .{
        .searcher = &searcher,
        .stop = .after_ms(io, &canceled, 5000),
    });
    try testing.expect(stopped_find.failed);
    try testing.expectEqualStrings("search cancelled", stopped_find.text);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", stopped_find.details_json);
    try fixture.put("locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{}) catch unreachable;
    searcher.set_order(.builtin);
    const folder = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"locked\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("search path \"locked\": Permission_Denied; verify the path " ++
        "before searching", folder.text);
    // The root check fails before a backend runs: no backend answered.
    try testing.expectEqualStrings("", folder.details_json);
    // A readable root with a folder inside that does not open: the walk answers and fails.
    try fixture.put("nest/locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0o700), .{}) catch
        unreachable;
    const nested = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"nest\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(nested.failed);
    try testing.expectEqualStrings(try arena.print("cannot list {s}/nest/locked: {s}", .{
        fixture.context.root, missing_path.word(error.AccessDenied),
    }), nested.text);
    try testing.expectEqualStrings("{\"search\":\"odin\"}", nested.details_json);
    // The rg arm on the same folder.
    searcher.set_order(.rg);
    const nested_rg = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"nest\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(nested_rg.failed);
    try testing.expectEqualStrings(
        "search failed (exit 2): ./locked: Permission denied (os error 13)",
        nested_rg.text,
    );
    try testing.expectEqualStrings("{\"search\":\"rg\"}", nested_rg.details_json);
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

/// The results of the three routes that check each listed path: walk grep, walk find, rg find.
const RouteResults = struct { walk_grep: Result, walk_find: Result, rg_find: Result };

fn route_results(
    fixture: *Fixture,
    searcher: *Searcher,
    grep_json: []const u8,
    find_json: []const u8,
) !RouteResults {
    const arena = fixture.arena_state.allocator();
    const io = fixture.context.io;
    const walk_only: Search = .{ .stop = .{ .io = io } };
    const rg: Search = .{ .searcher = searcher, .stop = .after_ms(io, null, 5000) };
    const find_args = Args.parse(arena, find_json);
    const grep_args = Args.parse(arena, grep_json);
    return .{
        .walk_grep = try grep(arena, &fixture.context, grep_args, false, walk_only),
        .walk_find = try find(arena, &fixture.context, find_args, false, walk_only),
        .rg_find = try find(arena, &fixture.context, find_args, false, rg),
    };
}

/// No route shows a byte of a file it must leave out.
fn expect_no_hidden_bytes(results: RouteResults) !void {
    const words = [_][]const u8{ "OUTSIDE", "DENIED", "ENVBYTE", "out_link", "deny", "loop" };
    for ([_]Result{ results.walk_grep, results.walk_find, results.rg_find }) |result| {
        for (words) |word| try testing.expect(std.mem.find(u8, result.text, word) == null);
        try testing.expect(std.mem.find(u8, result.text, ".env") == null);
    }
    try testing.expectEqualStrings("{\"search\":\"odin\"}", results.walk_find.details_json);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", results.rg_find.details_json);
}

test "harness files: search routes leave out links, denied files and link loops" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const root = fixture.context.root;
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "needle OUTSIDE\n" });
    var outside_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const outside_root = outside_buffer[0..try outside.dir.realPath(io, &outside_buffer)];
    const outside_file = try std.fs.path.join(arena, &.{ outside_root, "outside.txt" });
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/**/deny*.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.put("src/ok.txt", "needle ok\n");
    try fixture.put("src/deny.txt", "needle DENIED\n");
    try fixture.put("src/.env", "needle ENVBYTE\n");
    try fixture.put("src/swap.txt", "needle swap\n");
    // A link to a file outside the root, a link to a denied file, a folder link loop.
    try fixture.tmp.dir.symLink(io, outside_file, "src/out_link.txt", .{});
    try fixture.tmp.dir.symLink(io, "deny.txt", "src/deny_link.txt", .{});
    try fixture.tmp.dir.symLink(io, ".", "src/loop", .{});
    var searcher: Searcher = .init(testing.allocator, io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const grep_json =
        \\{"path":"src","pattern":"needle","glob":"*","expand":"none"}
    ;
    const find_json =
        \\{"path":"src","pattern":"*"}
    ;
    const first = try route_results(&fixture, &searcher, grep_json, find_json);
    try expect_no_hidden_bytes(first);
    try testing.expectEqualStrings(
        "src/ok.txt:1:needle ok\nsrc/swap.txt:1:needle swap\n",
        first.walk_grep.text,
    );
    const both = "summary: 2 files in 1 folder\n\"src/\"[2]: ok.txt,swap.txt\n";
    try testing.expectEqualStrings(both, first.walk_find.text);
    try testing.expectEqualStrings(both, first.rg_find.text);
    // A file replaced by a link between two calls: the second call admits it again or not.
    try fixture.tmp.dir.deleteFile(io, "src/swap.txt");
    try fixture.tmp.dir.symLink(io, outside_file, "src/swap.txt", .{});
    const second = try route_results(&fixture, &searcher, grep_json, find_json);
    try expect_no_hidden_bytes(second);
    try testing.expect(std.mem.find(u8, second.walk_grep.text, "swap") == null);
    try testing.expectEqualStrings("src/ok.txt:1:needle ok\n", second.walk_grep.text);
    const one = "summary: 1 file in 1 folder\n\"src/\"[1]: ok.txt\n";
    try testing.expectEqualStrings(one, second.walk_find.text);
    try testing.expectEqualStrings(one, second.rg_find.text);
    // Only left-out files match: the skip text of each route.
    const none = try route_results(
        &fixture,
        &searcher,
        "{\"path\":\"src\",\"pattern\":\"DENIED\",\"glob\":\"*\",\"expand\":\"none\"}",
        "{\"path\":\"src\",\"pattern\":\"deny*\"}",
    );
    try testing.expectEqualStrings("No matches", none.walk_grep.text);
    try testing.expectEqualStrings("No files", none.walk_find.text);
    try testing.expectEqualStrings("No files", none.rg_find.text);
}

test "harness files: a search resolves the policy roots once per call" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const Probe = struct {
        threadlocal var paths: u32 = 0;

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
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const io = fixture.context.io;
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{}, .{
        .project = root,
        .workspace = root,
    });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len][3]u32 = undefined;
    for (counts, &resolved) |count, *calls| {
        for (0..count) |n| try fixture.put(try arena.print("c{d}/f{d}.txt", .{ count, n }), "x\n");
        const grep_json = try arena.print(
            \\{{"path":"c{d}","pattern":"x","expand":"none"}}
        , .{count});
        const find_json = try arena.print(
            \\{{"path":"c{d}","pattern":"*.txt"}}
        , .{count});
        const walk_only: Search = .{ .stop = .{ .io = io } };
        const rg: Search = .{ .searcher = &searcher, .stop = .after_ms(io, null, 5000) };
        const Route = struct {
            tool: *const Fixture.SearchTool,
            args: []const u8,
            search: Search,
        };
        const routes = [_]Route{
            .{ .tool = grep, .args = grep_json, .search = walk_only },
            .{ .tool = find, .args = find_json, .search = walk_only },
            .{ .tool = find, .args = find_json, .search = rg },
        };
        for (routes, calls) |route, *paths| {
            Probe.paths = 0;
            const args = Args.parse(arena, route.args);
            const result = try route.tool(arena, &fixture.context, args, false, route.search);
            try testing.expect(!result.failed);
            paths.* = Probe.paths;
        }
    }
    // The walk grep keeps one real path per opened file: its fd against the checked path.
    try testing.expectEqual(resolved[0][0] + 4, resolved[1][0]);
    try testing.expectEqual(resolved[0][1], resolved[1][1]);
    try testing.expectEqual(resolved[0][2], resolved[1][2]);
}

test "harness files: find resolves no real path per file that rg lists" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const Probe = struct {
        threadlocal var paths: u32 = 0;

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
    };
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len]u32 = undefined;
    for (counts, &resolved) |count, *paths| {
        var listing: std.ArrayList(u8) = .empty;
        var expected: std.ArrayList(u8) = .empty;
        try expected.print(arena, "summary: {d} files in 1 folder\n\"./\"[{d}]: ", .{
            count, count,
        });
        for (0..count) |n| {
            const name = try arena.print("f{d}.txt", .{n});
            try fixture.put(name, "x\n");
            try listing.print(arena, "./{s}\\0", .{name});
            try expected.print(arena, "{s}{s}", .{ if (n == 0) "" else ",", name });
        }
        try expected.append(arena, '\n');
        try fixture.tmp.dir.writeFile(io, .{
            .sub_path = "rg",
            .flags = .{ .permissions = .fromMode(0o700) },
            .data = try arena.print("#!/bin/sh\nprintf '{s}'\n", .{listing.items}),
        });
        if (searcher.rg == null)
            try searcher.configure(.{ .path_env = fixture.context.root, .order = .rg });
        Probe.paths = 0;
        const listed = try find(
            arena,
            &fixture.context,
            Args.parse(arena, "{\"pattern\":\"*.txt\"}"),
            false,
            .{ .searcher = &searcher, .stop = .after_ms(io, null, 5_000) },
        );
        try testing.expectEqualStrings(expected.items, listed.text);
        paths.* = Probe.paths;
    }
    // The real path of the search folder only: none per listed file.
    try testing.expectEqual(resolved[0], resolved[1]);
}

test "harness files: the walk resolves no real path per file it lists" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const Probe = struct {
        threadlocal var paths: u32 = 0;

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
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len]u32 = undefined;
    for (counts, &resolved) |count, *paths| {
        var expected: std.ArrayList(u8) = .empty;
        try expected.print(arena, "summary: {d} files in 1 folder\n\"sub/\"[{d}]: ", .{
            count, count,
        });
        for (0..count) |n| {
            const name = try arena.print("f{d}.txt", .{n});
            try fixture.put(try arena.print("sub/{s}", .{name}), "x\n");
            try expected.print(arena, "{s}{s}", .{ if (n == 0) "" else ",", name });
        }
        try expected.append(arena, '\n');
        Probe.paths = 0;
        const listed = try fixture.search(find, "{\"pattern\":\"*.txt\"}", false);
        try testing.expectEqualStrings(expected.items, listed.text);
        paths.* = Probe.paths;
    }
    // The real path of the search folder only: none per listed file.
    try testing.expectEqual(resolved[0], resolved[1]);
}

test "harness files: rg records survive the enrichment limit with their context" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const contents = try arena.alloc(u8, GREP_FILE_BYTES_MAX + 1);
    @memset(contents, 'x');
    try fixture.put("big.txt", contents);
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data = "#!/bin/sh\nprintf './big.txt\\0004000000-before\\n" ++
            "./big.txt\\0004000001:hit\\n./big.txt\\0004000002-after\\n'\n",
    });
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = fixture.context.root, .order = .rg });
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"hit","context":1001,"expand":"none"}
    ), false, .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) });
    try testing.expectEqualStrings("big.txt-4000000-before\nbig.txt:4000001:hit\n" ++
        "big.txt-4000002-after\n", result.text);
}

test "harness files: walk grep skips a file gone before its open under a held folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.txt", "needle\n");
    try fixture.put("src/b.txt", "needle\n");
    // The walk lists b.txt; the open of a.txt removes it, so its open under the held folder
    // misses.
    const Probe = struct {
        threadlocal var gone: ?[]const u8 = null;

        fn path(p: ?*anyopaque, f: Io.File, buffer: []u8) Io.File.RealPathError!usize {
            if (gone) |name| {
                gone = null;
                Io.Dir.cwd().deleteFile(testing.io, name) catch return error.Unexpected;
            }
            return testing.io.vtable.fileRealPath(p, f, buffer);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    fixture.context.io.vtable = &vtable;
    Probe.gone = try std.fs.path.join(arena, &.{ fixture.context.root, "src/b.txt" });
    const args = "{\"path\":\"src\",\"pattern\":\"needle\",\"expand\":\"none\"}";
    const walked = try fixture.search(grep, args, false);
    try testing.expect(Probe.gone == null);
    try testing.expectEqualStrings("src/a.txt:1:needle\n", walked.text);
}

test "harness files: real rg keeps sample names and excludes protected names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const keep = [_][]const u8{
        ".env.sample",
        ".env.dist",
        ".env.example",
        ".env.template",
        ".env.local.sample",
        ".environment",
    };
    const omit = [_][]const u8{ ".env", ".env.", ".env.secret", ".env.samplex", ".env.xtemplate" };
    for (keep ++ omit) |name| try fixture.put(name, "a\n");
    const stop: Stop = .{ .io = testing.io };
    const output = (try searcher.rg_paths(arena, fixture.context.root, "*", &.{}, stop)).?;
    try testing.expect(output == .bytes);
    for (keep ++ omit, 0..) |name, index| {
        var paths = std.mem.splitScalar(u8, output.bytes, 0);
        const listed = while (paths.next()) |path| {
            if (std.mem.eql(u8, name, std.fs.path.basename(path))) break true;
        } else false;
        try testing.expectEqual(index < keep.len, listed);
    }
}

test "harness files: rg supplies the matched lines and its errors" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" > arguments
        \\for arg do case "$arg" in
        \\    '[') printf 'regex parse error:\n    (?:[)\n       ^\n' >&2
        \\         echo 'error: unclosed character class' >&2; exit 2;;
        \\    '000') exit 1;;
        \\esac; done
        \\printf './a.txt\0002:backend row\n'
        \\
        ,
    });
    try fixture.put("a.txt", "not matched\nsource row\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = fixture.context.root, .environment_order = "rg" });
    searcher.set_order(.builtin);
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const hit = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"a.b","literal":true,"ignoreCase":true,"glob":"*.txt","expand":"none"}
    ), false, search);
    try testing.expectEqualStrings("a.txt:2:backend row\n", hit.text);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", hit.details_json);
    const arguments = try disk(&fixture, "arguments");
    try testing.expectEqualStrings("--no-config\n--line-number\n" ++
        "--with-filename\n--no-heading\n--color\nnever\n--null\n-i\n-F\n-g\n*.txt\n" ++
        "-g\n!.git\n-g\n!.env\n-g\n!.env.\n-g\n" ++
        "!.env.{*[^et],e,*[^lt]e,le,*[^p]le,ple,*[^m]ple,mple,*[^a]mple,ample," ++
        "*[^sx]ample,*[^.]sample,xample,*[^e]xample,*[^.]example,te,*[^a]te,ate," ++
        "*[^l]ate,late,*[^p]late,plate,*[^m]plate,mplate,*[^e]mplate,emplate," ++
        "*[^t]emplate,*[^.]template,t,*[^s]t,st,*[^i]st,ist,*[^d]ist,*[^.]dist}" ++
        "\n-e\na.b\n.\n", arguments);
    const missed = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"000"}
    ), false, search);
    try testing.expectEqualStrings("No matches", missed.text);
    const invalid = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"["}
    ), false, search);
    try testing.expect(invalid.failed);
    try testing.expectEqualStrings("search failed (exit 2): regex parse error:\n" ++
        "    (?:[)\n       ^\nerror: unclosed character class", invalid.text);
}

test "harness files: grep and find give the walk's answer from fff and from rg" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "fn main() void {}\nconst x = main;\n");
    try fixture.put("src/b.txt", "main here\nMain too\n");
    try fixture.put("src/deep/d.zig", "pub fn main() void {}\n");
    try fixture.put("src/.dot", "main\n");
    try fixture.put(".hidden/c.zig", "fn main() void {}\n");
    // Both routes skip this folder when it is explicitly ignored.
    try fixture.put(".ignore", "node_modules/\n");
    try fixture.put("node_modules/m.zig", "fn main() void {}\n");
    try fixture.put("README.md", "no main here\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"main\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"main\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{
            .find = false,
            .args = "{\"pattern\":\"main\",\"path\":\"src/deep\",\"expand\":\"none\"}",
        },
        .{
            .find = false,
            .args = "{\"pattern\":\"MAIN\",\"ignoreCase\":true,\"expand\":\"none\"}",
        },
        .{ .find = false, .args = "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}" },
        .{ .find = false, .args = "{\"pattern\":\"qqq\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*.zig\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    // src/.dot is hidden: no walk lists it.
    try testing.expectEqualStrings("README.md:1:no main here\nsrc/a.zig:1:fn " ++
        "main() void {}\nsrc/a.zig:2:const x = main;\nsrc/b.txt:1:main here\nsrc/deep/d.zig:1:" ++
        "pub fn main() void {}\n", walk_texts[0]);
    // Neither rg nor fff here: the walk's answer above is all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

const ParityCall = struct { find: bool, args: []const u8 };

/// Runs each call with rg, then with fff (when YMIR_FFF_LIB names it), each alone before the
/// walk, and expects the walk's text. Returns how many of the two answered.
fn expect_backends_agree(
    fixture: *Fixture,
    calls: []const ParityCall,
    walk_texts: []const []const u8,
) !u32 {
    const arena = fixture.arena_state.allocator();
    const path_env = testing.environ.getAlloc(arena, "PATH") catch "";
    const library: ?[]const u8 = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch null;
    var answered: u32 = 0;
    for ([_]Searcher.Order{ .rg, .fff }) |order| {
        var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
        defer searcher.deinit();
        // Each order with its own backend alone before the walk.
        try searcher.configure(.{
            .order = order,
            .rg = if (order == .rg) "rg" else "",
            .path_env = path_env,
            .fff = .{ .override = if (order == .fff) library orelse "" else "" },
        });
        const probe = try searcher.files(
            arena,
            fixture.context.root,
            .list,
            100,
            Stop.after_ms(testing.io, null, 20_000),
        ) orelse {
            // A library the test names must answer.
            try testing.expect(order != .fff or library == null);
            continue;
        };
        try testing.expectEqual(order.backends()[0], probe.backend);
        answered += 1;
        const search: Search = .{ .searcher = &searcher, .stop = Stop.after_ms(
            testing.io,
            null,
            20_000,
        ) };
        for (calls, walk_texts) |call, walk_text| {
            const parsed = Args.parse(arena, call.args);
            const result = if (call.find) try find(
                arena,
                &fixture.context,
                parsed,
                false,
                search,
            ) else try grep(arena, &fixture.context, parsed, false, search);
            testing.expectEqualStrings(walk_text, result.text) catch |err| {
                std.debug.print("order {t}, args {s}\n", .{ order, call.args });
                return err;
            };
        }
    }
    return answered;
}

test "harness files: grep and find skip the .gitignore'd files on every backend; read and edit still take them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // No line here holds the word the calls grep for.
    try fixture.put(".gitignore", "*.log\n/build/\nsecret?.txt\ndocs/**/gen.md\n");
    try fixture.put(".git/info/exclude", "local.txt\n");
    try fixture.put("src/.gitignore", "!keep.log\ntmp/\n");
    const files = [_]struct { path: []const u8, kept: bool }{
        .{ .path = "a.log", .kept = false },
        .{ .path = "keep.log", .kept = false },
        .{ .path = "src/keep.log", .kept = true },
        .{ .path = "src/x.log", .kept = false },
        .{ .path = "build/out.txt", .kept = false },
        .{ .path = "src/build/out.txt", .kept = true },
        .{ .path = "secret1.txt", .kept = false },
        .{ .path = "secret10.txt", .kept = true },
        .{ .path = "docs/gen.md", .kept = false },
        .{ .path = "docs/a/b/gen.md", .kept = false },
        .{ .path = "docs/a/gen.txt", .kept = true },
        .{ .path = "local.txt", .kept = false },
        .{ .path = "src/local.txt", .kept = false },
        .{ .path = "src/tmp/t.txt", .kept = false },
        .{ .path = "src/main.zig", .kept = true },
    };
    for (files) |file| try fixture.put(file.path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"path\":\"src/build\",\"expand\":\"none\"}",
        },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"docs\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    try testing.expectEqualStrings("docs/a/gen.txt:1:word\nsecret10.txt:1:word\nsrc/build/out" ++
        ".txt:1:word\nsrc/keep.log:1:word\nsrc/main.zig:1:word\n", walk_texts[0]);
    try testing.expectEqualStrings(
        "src/build/out.txt:1:word\nsrc/keep.log:1:word\nsrc/main.zig:1:word\n",
        walk_texts[1],
    );
    const grep_lines = try std.mem.concat(
        fixture.arena_state.allocator(),
        u8,
        &.{ "\n", walk_texts[0] },
    );
    for (files) |file| {
        const line = try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", file.path, ":1:word\n" },
        );
        const listed = std.mem.find(u8, grep_lines, line) != null;
        testing.expectEqual(file.kept, listed) catch |err| {
            std.debug.print("{s}\n", .{file.path});
            return err;
        };
    }
    // Only search skips them: a path still reads and edits.
    const read_ignored = try fixture.call(read, "{\"path\":\"a.log\"}", false);
    try testing.expect(!read_ignored.failed);
    try testing.expect(std.mem.endsWith(u8, read_ignored.text, "  1\tword\n"));
    const edit_ignored = try fixture.call(
        edit,
        "{\"path\":\"src/tmp/t.txt\",\"oldText\":\"word\",\"newText\":\"done\"}",
        false,
    );
    try testing.expect(!edit_ignored.failed);
    try testing.expectEqualStrings("done\n", try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "src/tmp/t.txt",
        fixture.arena_state.allocator(),
        .limited(64),
    ));
    // Neither rg nor fff here: the walk's answers above are all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: a .rgignore or .ignore rule decides before .gitignore on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // No line here holds the word the calls grep for.
    // A repository: rg and the walk read a .gitignore only inside one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put(".gitignore", "*.log\n");
    try fixture.put(".ignore", "!keep.log\nhidden/\ndrop.txt\n");
    try fixture.put("src/.ignore", "keep.log\n");
    try fixture.put("src/.rgignore", "!drop.txt\n");
    const files = [_]struct { path: []const u8, kept: bool }{
        .{ .path = "a.log", .kept = false },
        .{ .path = "keep.log", .kept = true },
        .{ .path = "drop.txt", .kept = false },
        .{ .path = "hidden/x.txt", .kept = false },
        .{ .path = "src/keep.log", .kept = false },
        .{ .path = "src/drop.txt", .kept = true },
        .{ .path = "src/main.zig", .kept = true },
    };
    for (files) |file| try fixture.put(file.path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    try testing.expectEqualStrings(
        "keep.log:1:word\nsrc/drop.txt:1:word\nsrc/main.zig:1:word\n",
        walk_texts[0],
    );
    try testing.expectEqualStrings("src/drop.txt:1:word\nsrc/main.zig:1:word\n", walk_texts[1]);
    for (files) |file| {
        const line = try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", file.path, ":1:word\n" },
        );
        const listed = std.mem.find(u8, try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", walk_texts[0] },
        ), line) != null;
        testing.expectEqual(file.kept, listed) catch |err| {
            std.debug.print("{s}\n", .{file.path});
            return err;
        };
    }
    // Neither rg nor fff here: the walk's answers above are all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: outside a git repository a .gitignore hides nothing on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The test folder must be outside every repository: a checkout holds it in one.
    const arena = fixture.arena_state.allocator();
    if (try Ignore.in_repository(arena, testing.io, fixture.context.root)) {
        std.debug.print("skip: the test folder is inside a git repository\n", .{});
        return error.SkipZigTest;
    }
    try fixture.put(".gitignore", "*.log\n");
    try fixture.put(".ignore", "!keep.log\nhidden/\ndrop.txt\n");
    try fixture.put("src/.ignore", "keep.log\n");
    try fixture.put("src/.rgignore", "!drop.txt\n");
    for ([_][]const u8{
        "a.log",        "keep.log",     "drop.txt",     "hidden/x.txt",
        "src/keep.log", "src/drop.txt", "src/main.zig",
    }) |path| try fixture.put(path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*.log\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    // The .gitignore's `*.log` does not apply: a.log is listed; the .ignore rules still do.
    try testing.expectEqualStrings(
        "a.log:1:word\nkeep.log:1:word\nsrc/drop.txt:1:word\nsrc/main.zig:1:word\n",
        walk_texts[0],
    );
    // skip: neither rg nor fff backend is available.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: the file finder skips the files an ignore rule excludes, from the walk and from fff" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put(".git/info/exclude", "local.txt\n");
    try fixture.put(".gitignore", "*.log.txt\n");
    try fixture.put("main.txt", "word\n");
    try fixture.put("local.txt", "word\n");
    try fixture.put("run.log.txt", "word\n");
    const walked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "txt",
        10,
    );
    try testing.expectEqual(Searcher.Backend.builtin, walked.backend);
    try testing.expectEqual(1, walked.paths.len);
    try testing.expectEqualStrings("main.txt", walked.paths[0]);
    // fff's ranked list gets the same rules; the fff part runs only with YMIR_FFF_LIB.
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .fff, .rg = "", .fff = .{ .override = library } });
    const search: Search = .{ .searcher = &searcher, .stop = Stop.after_ms(
        testing.io,
        null,
        20_000,
    ) };
    // The library answers.
    try testing.expect((try searcher.ranked(arena, "txt", 10, search.stop)) != null);
    const ranked = try ranked_files(arena, testing.io, search, root, "txt", 10);
    try testing.expectEqual(1, ranked.paths.len);
    try testing.expectEqualStrings("main.txt", ranked.paths[0]);
}

test "harness files: the file finder leaves out a link outside and a file under a linked folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put("main.txt", "word\n");
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "word\n" });
    const outside = try other.dir.realPathFileAlloc(testing.io, ".", arena);
    try fixture.tmp.dir.symLink(
        testing.io,
        try std.fs.path.join(arena, &.{ outside, "secret.txt" }),
        "link.txt",
        .{},
    );
    try fixture.tmp.dir.symLink(testing.io, outside, "linked", .{ .is_directory = true });
    const ranked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "txt",
        10,
    );
    try testing.expectEqual(1, ranked.paths.len);
    try testing.expectEqualStrings("main.txt", ranked.paths[0]);
}

// no reference test: git grep -n 'config\|zshrc\|hidden' a0301b53d -- src/fff/ finds no dotfile
// finder test (in a0301b53d, fff and git ls-files include dotfiles and dot-folders by default).
test "harness files: the file finder lists dotfiles and dot-folder files while excluding .git, .ymir/local, .env and ignored files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put(".git/config", "[core]\n");
    try fixture.put(".gitignore", "nushell/*.txt\n");
    try fixture.put("README.md", "# configs\n");
    try fixture.put("ghostty/.config/ghostty/config", "font-size = 14\n");
    try fixture.put("hypr/.config/hypr/hyprland.conf", "monitor = ,\n");
    try fixture.put("zsh/.zshrc", "export PATH=$PATH\n");
    try fixture.put("nushell/ignored.txt", "skip\n");
    try fixture.put(".ymir/local/project.db", "db\n");
    try fixture.put(".ymir/settings.json", "{}\n");
    try fixture.put(".env", "SECRET=1\n");
    try fixture.put(".env.example", "SECRET=\n");
    try fixture.put("node_modules/pkg/index.js", "module.exports = 1;\n");

    const expect_paths = struct {
        fn check(paths: []const []const u8) !void {
            var has_readme = false;
            var has_ghostty = false;
            var has_hypr = false;
            var has_zshrc = false;
            var has_gitignore = false;
            var has_ymir_settings = false;
            var has_env_example = false;
            for (paths) |p| {
                if (std.mem.eql(u8, p, "README.md")) has_readme = true;
                if (std.mem.eql(u8, p, "ghostty/.config/ghostty/config")) has_ghostty = true;
                if (std.mem.eql(u8, p, "hypr/.config/hypr/hyprland.conf")) has_hypr = true;
                if (std.mem.eql(u8, p, "zsh/.zshrc")) has_zshrc = true;
                if (std.mem.eql(u8, p, ".gitignore")) has_gitignore = true;
                if (std.mem.eql(u8, p, ".ymir/settings.json")) has_ymir_settings = true;
                if (std.mem.eql(u8, p, ".env.example")) has_env_example = true;
                try testing.expect(!std.mem.startsWith(u8, p, ".git/"));
                try testing.expect(!std.mem.startsWith(u8, p, ".ymir/local/"));
                try testing.expect(!std.mem.eql(u8, p, ".env"));
                try testing.expect(!std.mem.eql(u8, p, "nushell/ignored.txt"));
                try testing.expect(!std.mem.startsWith(u8, p, "node_modules/"));
            }
            try testing.expect(has_readme);
            try testing.expect(has_ghostty);
            try testing.expect(has_hypr);
            try testing.expect(has_zshrc);
            try testing.expect(has_gitignore);
            try testing.expect(has_ymir_settings);
            try testing.expect(has_env_example);
        }
    }.check;

    // Builtin walk arm
    const walked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "",
        32,
    );
    try testing.expectEqual(Searcher.Backend.builtin, walked.backend);
    try expect_paths(walked.paths);

    // rg arm (when rg is on PATH)
    if (testing.environ.getAlloc(arena, "PATH")) |path_env| {
        var rg_searcher: Searcher = .init(testing.allocator, testing.io, root);
        defer rg_searcher.deinit();
        try rg_searcher.configure(.{ .order = .rg, .path_env = path_env });
        const rg_ranked = try ranked_files(
            arena,
            testing.io,
            .{ .searcher = &rg_searcher, .stop = Stop.after_ms(testing.io, null, 20_000) },
            root,
            "",
            32,
        );
        try expect_paths(rg_ranked.paths);
    } else |_| {}

    // fff arm (when YMIR_FFF_LIB is set)
    if (testing.environ.getAlloc(arena, "YMIR_FFF_LIB")) |library| {
        var fff_searcher: Searcher = .init(testing.allocator, testing.io, root);
        defer fff_searcher.deinit();
        try fff_searcher.configure(.{
            .order = .fff,
            .path_env = testing.environ.getAlloc(arena, "PATH") catch "",
            .fff = .{ .override = library },
        });
        const fff_ranked = try ranked_files(
            arena,
            testing.io,
            .{ .searcher = &fff_searcher, .stop = Stop.after_ms(testing.io, null, 20_000) },
            root,
            "",
            32,
        );
        try expect_paths(fff_ranked.paths);
    } else |_| {}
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

test "harness files: grep treats hashes in regex alternatives as text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("workers.md", "## Integration\nIntegration\n## Branch\n## Other\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const result = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"## Integration|## Branch\",\"path\":\"workers.md\"}"),
        true,
        search,
    );
    try testing.expect(!result.failed);
    const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.details_json, .{});
    const items = data.object.get("items").?.array.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("## Integration", items[0].object.get("text").?.string);
    try testing.expectEqualStrings("## Branch", items[1].object.get("text").?.string);
}

test "harness files: grep and find refuse a NUL in a text field and a limit out of 1 to 2^32-1" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/lower.zig", "lower\n");
    const Case = struct { find: bool, field: []const u8, args: []const u8 };
    const nul_cases = [_]Case{
        .{ .find = false, .field = "pattern", .args =
        \\{"pattern":"lower\u0000missing"}
        },
        .{ .find = false, .field = "pattern", .args =
        \\{"pattern":"lower\u0000missing","literal":true}
        },
        .{ .find = false, .field = "path", .args =
        \\{"pattern":"lower","path":".\u0000missing"}
        },
        .{ .find = false, .field = "glob", .args =
        \\{"pattern":"lower","glob":"*.zig\u0000missing"}
        },
        .{ .find = true, .field = "pattern", .args =
        \\{"pattern":"*.zig\u0000missing"}
        },
        .{ .find = true, .field = "path", .args =
        \\{"pattern":"*.zig","path":".\u0000missing"}
        },
    };
    for (nul_cases) |case| {
        const result = if (case.find)
            try fixture.search(find, case.args, false)
        else
            try fixture.search(grep, case.args, false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings(
            try arena.print("{s} must not contain NUL bytes", .{case.field}),
            result.text,
        );
    }
    const bad = [_][]const u8{ "0", "-1", "4294967296", "9223372036854775807", "1.5", "1e100" } ++
        [_][]const u8{ "null", "\"2\"" };
    for ([_]bool{ false, true }) |is_find| {
        for (bad) |value| {
            const args = try arena.print("{{\"pattern\":\"lower\",\"limit\":{s}}}", .{value});
            const result = if (is_find)
                try fixture.search(find, args, false)
            else
                try fixture.search(grep, args, false);
            try testing.expect(result.failed);
            try testing.expectEqualStrings(
                "limit must be an integer from 1 to 4294967295",
                result.text,
            );
        }
        const top = "{\"pattern\":\"lower\",\"limit\":4294967295}";
        const result = if (is_find)
            try fixture.search(find, top, false)
        else
            try fixture.search(grep, top, false);
        try testing.expect(!result.failed);
    }
}

test "harness files: grep with no match gives an empty items list; a context out of 0 to 2^32-1 fails" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.zig", "fn main() void {}\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const none = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"absent_name\"}"),
        true,
        search,
    );
    try testing.expect(!none.failed);
    try testing.expectEqualStrings("{\"items\":[],\"truncated\":false}", none.details_json);
    const text_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":\"2\"}"),
        true,
        search,
    );
    try testing.expect(text_context.failed);
    try testing.expectEqualStrings(
        "context must be an integer from 0 to 4294967295",
        text_context.text,
    );
    const negative_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":-1}"),
        false,
        search,
    );
    try testing.expect(negative_context.failed);
    const number_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":2}"),
        false,
        search,
    );
    try testing.expect(!number_context.failed);
}

test "harness files: grep and find name a missing root and its nearest folder; find refuses a file root" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // A checkout of its own: the miss hint looks for the same name in it, not in the live one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("src/a.zig", "fn main() void {}\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const missing = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"path\":\"src/b.zig\"}"),
        false,
        search,
    );
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("search path \"src/b.zig\": Not_Exist; verify the path " ++
        "before searching\nNearest folder that exists: src. Close names there: a.zig.", missing.text);
    const no_folder = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*.zig\",\"path\":\"lib\"}"),
        false,
        search,
    );
    try testing.expect(no_folder.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        no_folder.text,
        "search path \"lib\": Not_Exist; verify the path before searching\n",
    ));
    const file_root = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*.zig\",\"path\":\"src/a.zig\"}"),
        false,
        search,
    );
    try testing.expect(file_root.failed);
    try testing.expectEqualStrings("find path \"src/a.zig\" is not a directory; use its parent " ++
        "directory and a filename pattern", file_root.text);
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

test "harness files: grep rows carry a role and an enclosing definition, find and ls group their names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "fn main() void {}\nconst x = main;\n");
    try fixture.put("src/b.txt", "main here\n");
    try fixture.put(".hidden/c.zig", "fn main() void {}\n");
    try fixture.put("README.md", "no match\n");
    const hits = try fixture.search(grep, "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}", true);
    try testing.expect(!hits.failed);
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of ma[i]n\b in 1 file
        \\shown: all
        \\"src/a.zig"[2]{line,role,enclosing,text:raw}:
        \\  1,def,main,fn main() void {}
        \\  2,ref,x,const x = main;
        \\
    , hits.text);
    try testing.expectEqualStrings("{\"items\":[{\"path\":\"src/a.zig\",\"line\":1,\"col\":4," ++
        "\"text\":\"fn main() void {}\",\"symbol\":\"main\",\"kind\":\"definition\",\"last\":1}," ++
        "{\"path\":\"src/a.zig\",\"line\":2,\"col\":11,\"text\":\"const x = main;\"," ++
        "\"symbol\":\"x\",\"kind\":\"use\",\"last\":2}],\"truncated\":false}", hits.details_json);
    // The bench's control arm (YMIR_GREP_COL=1): the rows show the column again.
    fixture.context.grep_column = true;
    const columns = try fixture.search(
        grep,
        "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}",
        true,
    );
    fixture.context.grep_column = false;
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of ma[i]n\b in 1 file
        \\shown: all
        \\"src/a.zig"[2]{line,col,role,enclosing,text:raw}:
        \\  1,4,def,main,fn main() void {}
        \\  2,11,ref,x,const x = main;
        \\
    , columns.text);
    const bad = try fixture.search(grep, "{\"pattern\":\"(a\"}", false);
    try testing.expect(bad.failed);
    const none = try fixture.search(grep, "{\"pattern\":\"qqq\"}", false);
    try testing.expectEqualStrings("No matches", none.text);
    const glob_empty = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"glob\":\"*.go\"}",
        true,
    );
    try testing.expectEqualStrings(
        "No matches. No file under . matches glob \"*.go\": widen the glob or drop it.",
        glob_empty.text,
    );
    try testing.expectEqualStrings("{\"items\":[],\"truncated\":false}", glob_empty.details_json);
    const needle_missing = try fixture.search(
        grep,
        "{\"pattern\":\"qqq\",\"glob\":\"*.zig\"}",
        false,
    );
    try testing.expectEqualStrings("No matches", needle_missing.text);
    const single_missing = try fixture.search(
        grep,
        "{\"pattern\":\"qqq\",\"path\":\"src/a.zig\",\"glob\":\"*.go\"}",
        false,
    );
    try testing.expectEqualStrings("No matches", single_missing.text);
    const literal = try fixture.search(grep, "{\"pattern\":\"a|b\",\"literal\":true}", false);
    try testing.expectEqualStrings("No matches. literal=true searched these characters as text " ++
        "(| ( * \\ are not regex here): drop literal for a regex.", literal.text);
    const plain = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"path\":\"src\",\"expand\":\"none\"}",
        false,
    );
    try testing.expectEqualStrings(
        "src/a.zig:1:fn main() void {}\nsrc/a.zig:2:const x = main;\nsrc/b.txt:1:main here\n",
        plain.text,
    );
    const one = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"path\":\"src/b.txt\",\"expand\":false}",
        false,
    );
    try testing.expectEqualStrings("1:main here\n", one.text);
    try fixture.put("src/c.txt", "a1\nb\nc\nd\na2\n");
    const around = try fixture.search(
        grep,
        "{\"pattern\":\"a\\\\d\",\"path\":\"src\",\"context\":1}",
        false,
    );
    try testing.expectEqualStrings(
        "src/c.txt:1:a1\nsrc/c.txt-2-b\n--\nsrc/c.txt-4-d\nsrc/c.txt:5:a2\n",
        around.text,
    );
    const cut = try fixture.search(
        grep,
        "{\"pattern\":\"a\\\\d\",\"path\":\"src\",\"context\":1,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings("[cut: 2 of 4 lines shown; the last line says " ++
        "more]\nsrc/c.txt:1:a1\nsrc/c.txt-2-b\n[2 more lines: 2 of 4 lines shown (2 matching " ++
        "lines in 1 files); narrow the pattern or the path, or raise limit]\n", cut.text);
    try testing.expect(std.mem.endsWith(u8, cut.details_json, "\"truncated\":true}"));
    const found = try fixture.search(find, "{\"pattern\":\"*.zig\",\"limit\":5}", true);
    try testing.expectEqualStrings("summary: 1 file in 1 folder\n\"src/\"[1]: a.zig\n", found.text);
    const listed = try fixture.call(ls, "{}", false);
    try testing.expectEqualStrings("dirs[2]: .hidden,src\nfiles[1]: README.md\n", listed.text);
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

test "harness files: an empty find names the hidden and ignored folders it skipped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put(".gitignore", "local/\n");
    try fixture.put(".git/HEAD", "ref: refs/heads/main\n");
    try fixture.put(".state/x.db", "x");
    try fixture.put("local/s/session.db", "x");
    try fixture.put("src/a.zig", "const a = 1;\n");
    try fixture.put("src/.cache/y.db", "y");
    try fixture.put("lib/b.zig", "const b = 1;\n");
    const cases = [_]struct { args: []const u8, text: []const u8 }{
        .{
            .args = "{\"pattern\":\"*.db\"}",
            .text = "No files. find skips hidden and ignored folders; here it skipped .state/, " ++
                "local/, src/.cache/. List one with tools.ls{path=\".state\"} or read a direct " ++
                "path.",
        },
        .{
            .args = "{\"pattern\":\"*.db\",\"path\":\"src\"}",
            .text = "No files. find skips hidden and ignored folders; here it skipped " ++
                "src/.cache/. List one with tools.ls{path=\"src/.cache\"} or read a direct path.",
        },
        .{ .args = "{\"pattern\":\"*.none\",\"path\":\"lib\"}", .text = "No files" },
    };
    for (cases) |case| {
        const result = try fixture.search(find, case.args, false);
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
        ".git/HEAD",                ".git/x.log", "a.log",        "build/b.txt",
        ".hidden/c.txt",            "src/.env",   "src/main.zig", ".ymir/settings.json",
        ".ymir/local/project.json",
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
            "with tools.ls{path=\".hidden\"} or read a direct path." },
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
                ".ymir/, build/. List one with tools.ls{path=\".hidden\"} or read a direct path.",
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
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"path\":\"src/.env\",\"expand\":\"none\"}",
            .text = NO_MATCHES,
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

test "harness files: grep rows and find paths sort by part, before the limit cuts them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "z.txt", "a-b.txt", "a/c/d.txt", "a/b.txt" }) |path|
        try fixture.put(path, "word\n");
    const cases = [_]struct { find: bool, args: []const u8, text: []const u8 }{
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"expand\":\"none\"}",
            .text = "a/b.txt:1:word\na/c/d.txt:1:word\na-b.txt:1:word\nz.txt:1:word\n",
        },
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"expand\":\"none\",\"limit\":2}",
            .text = "[cut: 2 of 4 lines shown; the last line says more]\na/b.txt:1:word\n" ++
                "a/c/d.txt:1:word\n[2 more lines: 2 of 4 lines shown (4 matching lines in 4 " ++
                "files); narrow the pattern or the path, or raise limit]\n",
        },
        .{
            .find = true,
            .args = "{\"pattern\":\"*.txt\"}",
            .text = "summary: 4 files in 3 folders\n\"a/\"[1]: b.txt\n\"a/c/\"[1]: d.txt\n" ++
                "\"./\"[2]: a-b.txt,z.txt\n",
        },
        .{
            .find = true,
            .args = "{\"pattern\":\"*.txt\",\"limit\":3}",
            .text = "summary: 4 files in 3 folders\nshown: 3 of 4 files (limit=4 shows all)\n" ++
                "\"a/\"[1]: b.txt\n\"a/c/\"[1]: d.txt\n\"./\"[1]: a-b.txt\n",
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
}

/// Puts `count` files in `folder` and expects the exact find text for them: all of them, or the
/// first `limit` with the shown line. The walk answers first, then rg and fff when they are here.
fn expect_find_lists(fixture: *Fixture, folder: []const u8, count: u32, limit: ?u32) !void {
    const arena = fixture.arena_state.allocator();
    for (0..count) |i| try fixture.put(try arena.print("{s}/f{d:0>4}.txt", .{ folder, i }), "");
    const shown = if (limit) |cut| @min(cut, count) else count;
    var expected: Io.Writer.Allocating = .init(arena);
    const w = &expected.writer;
    try w.print("summary: {d} files in 1 folder\n", .{count});
    if (shown < count)
        try w.print("shown: {d} of {d} files (limit={d} shows all)\n", .{ shown, count, count });
    try w.print("\"{s}/\"[{d}]: ", .{ folder, shown });
    for (0..shown) |i| try w.print("{s}f{d:0>4}.txt", .{ if (i == 0) "" else ",", i });
    try w.writeByte('\n');
    const args = if (limit) |cut| try arena.print(
        "{{\"pattern\":\"*.txt\",\"path\":\"{s}\",\"limit\":{d}}}",
        .{ folder, cut },
    ) else try arena.print("{{\"pattern\":\"*.txt\",\"path\":\"{s}\"}}", .{folder});
    const walked = try fixture.search(find, args, false);
    try testing.expectEqualStrings(expected.written(), walked.text);
    const calls = [_]ParityCall{.{ .find = true, .args = args }};
    _ = try expect_backends_agree(fixture, &calls, &.{walked.text});
}

test "harness files: find lists 150 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n150", 150, null);
}

test "harness files: find lists 201 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n201", 201, null);
}

test "harness files: find lists 500 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n500", 500, null);
}

test "harness files: find cuts 500 files at an explicit limit of 300 on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n500", 500, 300);
}
test "harness files: find lists 5001 files at an explicit limit of 5001 on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n5001", 5001, 5001);
}

test "harness files: a grep on a path that moved names the same name elsewhere in the checkout" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put(".git/HEAD", "ref: refs/heads/main\n");
    try fixture.put("src/gui/projects/app_projects.zig", "const a = 1;\n");
    try fixture.put("src/git/vcs/a.zig", "const b = 1;\n");
    try fixture.put("build/vcs/x", "\n");
    const root = fixture.context.root;
    const moved = try fixture.search(
        grep,
        "{\"pattern\":\"a\",\"path\":\"src/gui/app_projects.zig\"}",
        false,
    );
    try testing.expect(moved.failed);
    try testing.expectStringEndsWith(moved.text, try arena.print(
        "\nNearest folder that exists: src/gui. Close names there: projects/. Same name " ++
            "elsewhere: {s}/src/gui/projects/app_projects.zig.",
        .{root},
    ));
    const folder = try fixture.search(grep, "{\"pattern\":\"a\",\"path\":\"src/vcs\"}", false);
    try testing.expect(folder.failed);
    try testing.expectStringEndsWith(folder.text, try arena.print(
        "\nNearest folder that exists: src. It has: git/, gui/. Same name elsewhere: " ++
            "{s}/src/git/vcs/.",
        .{root},
    ));
}

test "read: the binary check reads the first 8000 bytes of a file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var late: [8005]u8 = @splat('x');
    late[8000] = 0;
    @memcpy(late[8001..], "tail");
    try fixture.put("r/n8000", &late);
    var early: [8004]u8 = @splat('x');
    early[7999] = 0;
    @memcpy(early[8000..], "tail");
    try fixture.put("r/n7999", &early);
    const page = try fixture.call(read, "{\"path\":\"r/n8000\",\"offset\":1,\"limit\":1}", false);
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.text, "\n[1 long lines cut at 2000 bytes; " ++
        "codemode read_all(path) gives the exact bytes]") != null);
    const binary = try fixture.call(read, "{\"path\":\"r/n7999\",\"offset\":1,\"limit\":1}", false);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("r/n7999 is a binary file (8004 bytes)", binary.text);
}

test "read: a limit below 1 shows no line, a limit over the default shows more" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The fixtures of the reference's bounded read table with one line or more, and their line counts.
    const Case = struct { data: []const u8, total: u32 };
    const cases = [_]Case{
        .{ .data = "\n", .total = 1 },
        .{ .data = "\r", .total = 1 },
        .{ .data = "\r\n", .total = 1 },
        .{ .data = "a\r\nb\n\nend\r", .total = 4 },
        .{ .data = "a\n", .total = 1 },
        .{ .data = "a", .total = 1 },
    };
    const pages = [_][]const u8{
        "\"offset\":-1,\"limit\":-1", "\"offset\":-1,\"limit\":0",  "\"offset\":1,\"limit\":-1",
        "\"offset\":1,\"limit\":0",   "\"offset\":1,\"limit\":0.5", "\"offset\":1,\"limit\":-0.5",
    };
    const arena = fixture.arena_state.allocator();
    for (cases) |case| {
        try fixture.put("a", case.data);
        for (pages) |page| {
            const args = try arena.print("{{\"path\":\"a\",{s}}}", .{page});
            const got = try fixture.call(read, args, false);
            try testing.expect(!got.failed);
            const want = try arena.print("path: a\nlines: none of {d}\n", .{case.total});
            try testing.expectEqualStrings(want, got.text);
        }
    }
    try fixture.put("a", "a\r\nb\n\nend\r");
    const second = try fixture.call(read, "{\"path\":\"a\",\"offset\":2.5,\"limit\":-3}", false);
    try testing.expectEqualStrings("path: a\nlines: none of 4\n", second.text);
    // Past the end a limit below 1 still gives the last line.
    const past = try fixture.call(read, "{\"path\":\"a\",\"offset\":50000,\"limit\":0}", false);
    try testing.expectEqualStrings("[offset 50000 clamped: the file has 4 lines; its last lines " ++
        "follow]\npath: a\nlines: 4-4 of 4\ntext[1\t]{line\ttext:raw}:\n  4\tend\n", past.text);
    var many: [80000]u8 = undefined;
    for (0..40000) |i| @memcpy(many[i * 2 ..][0..2], "x\n");
    try fixture.put("a", &many);
    const long = try fixture.call(read, "{\"path\":\"a\",\"offset\":1,\"limit\":5000}", false);
    try testing.expect(std.mem.startsWith(u8, long.text, "path: a\nlines: 1-5000 of 40000\n"));
}
test "harness files: a search root or a folder read that does not open fails as the stat" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("d000/x.odin", "package p\nTarget :: 1\n");
    try fixture.put("f000.odin", "package p\nTarget :: 1\n");
    const closed = [_][]const u8{ "d000", "f000.odin" };
    for (closed) |path| try fixture.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0), .{});
    defer for (closed) |path| {
        fixture.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{}) catch {};
    };
    // A user who reads every file (root) opens them.
    if (fixture.tmp.dir.openFile(testing.io, "f000.odin", .{})) |file| {
        file.close(testing.io);
        // skip: privileged process ignores chmod 0o000 permissions.
        return error.SkipZigTest;
    } else |_| {}
    const Case = struct { tool: enum { grep, find }, args: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .tool = .grep, .args = "{\"path\":\"d000\",\"pattern\":\"Target\"}", .want = "d000" },
        .{ .tool = .find, .args = "{\"path\":\"d000\",\"pattern\":\"*.odin\"}", .want = "d000" },
        .{
            .tool = .grep,
            .args = "{\"path\":\"f000.odin\",\"pattern\":\"Target\"}",
            .want = "f000.odin",
        },
        .{
            .tool = .find,
            .args = "{\"path\":\"f000.odin\",\"pattern\":\"*.odin\"}",
            .want = "f000.odin",
        },
    };
    for (cases) |case| {
        const got = switch (case.tool) {
            .grep => try fixture.search(grep, case.args, false),
            .find => try fixture.search(find, case.args, false),
        };
        try testing.expect(got.failed);
        const want = try fixture.arena_state.allocator().print(
            "search path \"{s}\": Permission_Denied; verify the path before searching",
            .{case.want},
        );
        try testing.expectEqualStrings(want, got.text);
    }
    const symbol = try fixture.call(read, "{\"path\":\"d000\",\"symbol\":\"Target\"}", false);
    try testing.expect(symbol.failed);
    try testing.expectEqualStrings("cannot read d000: Permission_Denied", symbol.text);
}

// reference: src/harness/harness_test.odin:415
test "harness reference: search tools" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.odin", "foo :: 1\nbar :: foo\n");
    try fixture.put(".git/x.odin", "foo\n");
    const walked = try fixture.search(
        grep,
        "{\"pattern\":\"fo+\",\"limit\":200,\"expand\":\"none\"}",
        false,
    );
    try testing.expect(!walked.failed);
    try testing.expect(std.mem.find(u8, walked.text, "src/a.odin:1:foo :: 1") != null);
    try testing.expect(std.mem.find(u8, walked.text, "src/a.odin:2:bar :: foo") != null);
    try testing.expect(std.mem.find(u8, walked.text, ".git") == null);
    const missing = try fixture.search(grep, "{\"pattern\":\"nothing-here\",\"limit\":200}", false);
    try testing.expect(!missing.failed);
    try testing.expectEqualStrings("No matches", missing.text);
    const paths_result = try fixture.search(find, "{\"pattern\":\"*.odin\",\"limit\":1000}", false);
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"src/\"[1]: a.odin\n",
        paths_result.text,
    );

    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => |rest| return rest,
    };
    try searcher.configure(.{
        .order = .builtin,
        .rg = "rg",
        .path_env = path_env,
        .fff = .{ .override = library },
    });
    try testing.expectEqual(Searcher.Backend.builtin, searcher.order.load(.acquire).backends()[0]);
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    const bar_args = Args.parse(arena, "{\"pattern\":\"bar\"}");
    const bar = try grep(arena, &fixture.context, bar_args, false, search);
    errdefer std.debug.print("bar: {s}\n", .{bar.text});
    try testing.expectEqualStrings(
        "bar · src/a.odin:2-2 · 1 line\n     2\tbar :: foo\n",
        bar.text,
    );
    const bar_table = try grep(arena, &fixture.context, bar_args, true, search);
    errdefer std.debug.print("bar_table: {s}\n", .{bar_table.text});
    try testing.expect(std.mem.find(u8, bar_table.text, "\"src/a.odin\"[1]{") != null);
    try testing.expect(std.mem.find(u8, bar_table.text, "\n  2,") != null);
    try testing.expect(std.mem.find(u8, bar_table.text, "\n  2,1,") == null);
    try testing.expect(std.mem.find(u8, bar_table.text, ",bar :: foo\n") != null);
    const absolute = try arena.print(
        "{{\"pattern\":\"foo\",\"path\":\"{s}/src/a.odin\",\"expand\":\"none\"}}",
        .{fixture.context.root},
    );
    for ([_]Searcher.Order{ .rg, .builtin, .fff }) |order| {
        searcher.order.store(order, .release);
        for ([_][]const u8{
            "{\"pattern\":\"foo\",\"path\":\"src/a.odin\",\"expand\":\"none\"}", absolute,
        }) |args| {
            const parsed = Args.parse(arena, args);
            const result = try grep(arena, &fixture.context, parsed, false, search);
            errdefer std.debug.print("{t} {s}: {s}\n", .{ order, args, result.text });
            try testing.expect(std.mem.endsWith(u8, result.text, "1:foo :: 1\n2:bar :: foo\n"));
            try testing.expect(std.mem.find(u8, result.text, "a.odin:") == null);
        }
    }
}

// reference: src/harness/harness_test.odin:459
test "harness reference: indexed search" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const git = try std.process.run(arena, testing.io, .{
        .argv = &.{ "git", "init", "-q" },
        .cwd = .{ .path = root },
    });
    try testing.expectEqual(0, git.term.exited);
    try fixture.put("src/a.odin", "foo :: 1\nbar :: foo\n");
    try fixture.put("top.txt", "foo here\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => |rest| return rest,
    };
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    try searcher.configure(.{
        .order = .fff,
        .rg = "rg",
        .path_env = path_env,
        .fff = .{ .override = library },
    });
    const scope = try std.fs.path.join(arena, &.{ root, "src" });
    const stop = Stop.after_ms(testing.io, null, 20_000);
    const search: Search = .{ .searcher = &searcher, .stop = stop };
    const literal_args = try arena.print(
        "{{\"pattern\":\"foo\",\"path\":\"{s}\",\"limit\":200,\"expand\":\"none\"}}",
        .{scope},
    );
    const parsed = Args.parse(arena, literal_args);
    const fff_grep = try grep(arena, &fixture.context, parsed, false, search);
    errdefer std.debug.print("indexed grep: {s}\n{s}\n", .{ fff_grep.text, fff_grep.details_json });
    try testing.expect(std.mem.find(u8, fff_grep.details_json, "\"search\":\"fff\"") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "src/a.odin:1:foo :: 1") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "src/a.odin:2:bar :: foo") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "top.txt") == null);

    const regex: Searcher.Query = .{ .grep = .{
        .pattern = "ba.",
        .literal = false,
        .ignore_case = false,
    } };
    try testing.expect(try searcher.by_fff(arena, root, regex, 200, stop) == null);
    searcher.order.store(.rg, .release);
    for ([_][]const u8{ root, scope }) |folder| {
        const args = try arena.print(
            "{{\"pattern\":\"ba.\",\"path\":\"{s}\",\"limit\":200,\"expand\":\"none\"}}",
            .{folder},
        );
        const result = try grep(arena, &fixture.context, Args.parse(arena, args), false, search);
        try testing.expect(!result.failed);
        try testing.expect(std.mem.startsWith(u8, result.text, "src/a.odin:2:"));
    }
    searcher.order.store(.fff, .release);
    const find_args = Args.parse(arena, "{\"pattern\":\"*.odin\",\"limit\":1000}");
    const listing = try find(arena, &fixture.context, find_args, false, search);
    try testing.expect(std.mem.find(u8, listing.details_json, "\"search\":\"fff\"") == null);
}

test "harness files: ranked_files handles ../ path queries folders-first without hidden entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "launch");
    try tmp.dir.createDirPath(io, "files/notes");
    try tmp.dir.createDirPath(io, "files/deep/nested");
    try tmp.dir.createDirPath(io, "files/.hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "files/report-2026.pdf", .data = "r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "files/deep/nested/target.txt", .data = "t\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const launch = try tmp.dir.realPathFileAlloc(io, "launch", arena);
    const search: Search = .{ .stop = .{ .io = io } };
    const listed = try ranked_files(arena, io, search, launch, "../files/", 20);
    try testing.expectEqual(@as(usize, 3), listed.paths.len);
    try testing.expectEqualStrings("../files/deep/", listed.paths[0]);
    try testing.expectEqualStrings("../files/notes/", listed.paths[1]);
    try testing.expectEqualStrings("../files/report-2026.pdf", listed.paths[2]);
    const deep = try ranked_files(arena, io, search, launch, "../files/tgt", 20);
    try testing.expectEqual(@as(usize, 1), deep.paths.len);
    try testing.expectEqualStrings("../files/deep/nested/target.txt", deep.paths[0]);
}

test "bound write: leaf symlink to denied file is refused and target stays unchanged" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Policy = @import("../policy/layers.zig").Policy;
    const Clock = @import("../clock.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "keep\n" });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const secret = try std.fs.path.join(arena, &.{ base, "denied/secret.txt" });
    try tmp.dir.symLink(io, secret, "work/link.txt", .{});

    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .worker;
    var fake_clock: Clock.FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .worker, fake_clock.clock());
    defer gate.deinit();

    // 1. Existing leaf symlink to denied file is refused by policy gate (no handle returned).
    var denied_w = gate.agent_gate().check_bound(arena, .{
        .id = "l1",
        .name = "write",
        .args = "{\"path\":\"link.txt\",\"content\":\"pwned\\n\"}",
    });
    defer denied_w.deinit(io);
    try testing.expect(denied_w.result == .deny);
    try testing.expect(denied_w.write_target == null);

    var denied_e = gate.agent_gate().check_bound(arena, .{
        .id = "l2",
        .name = "edit",
        .args = "{\"path\":\"link.txt\",\"oldText\":\"keep\",\"newText\":\"pwned\"}",
    });
    defer denied_e.deinit(io);
    try testing.expect(denied_e.result == .deny);
    try testing.expect(denied_e.write_target == null);

    // 2. Leaf swapped for a symlink to denied file AFTER check is refused by bound write/edit.
    var allowed = gate.agent_gate().check_bound(arena, .{
        .id = "l3",
        .name = "write",
        .args = "{\"path\":\"swapped.txt\",\"content\":\"pwned\\n\"}",
    });
    defer allowed.deinit(io);
    try testing.expect(allowed.result == .allow);
    try testing.expect(allowed.write_target != null);
    try tmp.dir.symLink(io, secret, "work/swapped.txt", .{});
    const ctx: Context = .{
        .io = io,
        .root = work_root,
        .home = base,
        .write_target = allowed.write_target,
        .bound_mode = .required,
    };
    const write_res = try write(
        arena,
        &ctx,
        Args.parse(arena, "{\"path\":\"swapped.txt\",\"content\":\"pwned\\n\"}"),
        false,
    );
    try testing.expect(write_res.failed);
    const edit_res = try edit(
        arena,
        &ctx,
        Args.parse(arena, "{\"path\":\"swapped.txt\",\"oldText\":\"keep\",\"newText\":\"pwned\"}"),
        false,
    );
    try testing.expect(edit_res.failed);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("keep\n", try tmp.dir.readFile(io, "denied/secret.txt", &buf));
}

test "bound write: parent folder swapped for link to denied folder after check" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.createDirPath(io, "denied");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    const Policy = @import("../policy/layers.zig").Policy;
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .worker;
    const Clock = @import("../clock.zig");
    var fake_clock: Clock.FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .worker, fake_clock.clock());
    defer gate.deinit();
    const args_json = "{\"path\":\"sub/out.txt\",\"content\":\"hello\\n\"}";
    var bound = gate.agent_gate().check_bound(arena, .{
        .id = "c1",
        .name = "write",
        .args = args_json,
    });
    defer bound.deinit(io);
    try testing.expect(bound.result == .allow);
    try testing.expect(bound.write_target != null);
    // Swap the checked parent folder for a link to the denied folder after check.
    try tmp.dir.rename("work/sub", tmp.dir, "work/sub_old", io);
    try tmp.dir.symLink(io, denied_dir, "work/sub", .{ .is_directory = true });
    const ctx: Context = .{
        .io = io,
        .root = work_root,
        .home = base,
        .write_target = bound.write_target,
    };
    const res = try write(arena, &ctx, Args.parse(arena, args_json), false);
    try testing.expect(!res.failed);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    var buf: [32]u8 = undefined;
    const got = try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf);
    try testing.expectEqualStrings("hello\n", got);

    // Edit through the bound handle after parent swap also reads old text and keeps mode 0o755.
    try tmp.dir.setFilePermissions(io, "work/sub_old/out.txt", .fromMode(0o755), .{});
    const edit_json = "{\"path\":\"sub/out.txt\",\"oldText\":\"hello\",\"newText\":\"edited\"}";
    const edited = try edit(arena, &ctx, Args.parse(arena, edit_json), false);
    try testing.expect(!edited.failed);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    try testing.expectEqualStrings(
        "edited\n",
        try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf),
    );
    const st = try tmp.dir.statFile(io, "work/sub_old/out.txt", .{});
    try testing.expectEqual(@as(u32, 0o755), @as(u32, st.permissions.toMode() & 0o777));
}

test "pw3 bad path: over 128 parts or NUL refuses with path error, not is a folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;

    // 130 nested parts exceeds PARTS_MAX (128).
    var deep: std.ArrayList(u8) = .empty;
    for (0..130) |_| try deep.appendSlice(arena, "a/");
    try deep.appendSlice(arena, "f.txt");
    const args = try arena.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{deep.items});
    const res = try fixture.call(write, args, false);
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "is a folder") == null);
    try testing.expect(std.mem.find(u8, res.text, "path is too long or too deep") != null);

    // Direct write_target.open on NUL byte or over 128 parts returns BadPathName / NameTooLong.
    const with_nul = try arena.print("{s}/bad\x00name.txt", .{fixture.context.root});
    try testing.expectError(error.BadPathName, write_target.open(arena, io, with_nul));
    const deep_abs = try std.fs.path.join(arena, &.{ fixture.context.root, deep.items });
    try testing.expectError(error.NameTooLong, write_target.open(arena, io, deep_abs));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "harness files: whole-file bytes read refuses a FIFO without blocking" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const fifo_full = try arena.print("{s}/pipe.fifo", .{root});
    const fifo_z = try std.posix.toPosixPath(fifo_full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo_z, 0o600));

    const Watch = struct {
        io: Io,
        fifo: [*:0]const u8,
        done: Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This()) void {
            w.done.waitTimeout(w.io, .{ .duration = .{
                .raw = .fromMilliseconds(250),
                .clock = .awake,
            } }) catch {
                w.timed_out.store(true, .release);
                const fd = std.c.open(w.fifo, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
                if (fd >= 0) _ = std.c.close(fd);
            };
        }
    };
    var watch: Watch = .{ .io = io, .fifo = &fifo_z };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    const context: Context = .{ .io = io, .root = root };
    const args = Args.parse(
        arena,
        "{\"path\":\"pipe.fifo\",\"whole\":true,\"byte\":0,\"bytes\":true}",
    );
    const res = try read(arena, &context, args, false);
    watch.done.set(io);
    thread.join();
    try testing.expect(!watch.timed_out.load(.acquire));
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "not a regular file") != null);
}

test "harness files: refused FIFO read neither opens nor releases a blocked writer" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const full = try arena.print("{s}/w.fifo", .{root});
    const full_z = try std.posix.toPosixPath(full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&full_z, 0o600));

    const Probe = struct {
        var opens: usize = 0;

        fn open(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (std.mem.endsWith(u8, path, "/w.fifo")) opens += 1;
            return testing.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    Probe.opens = 0;
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = Probe.open;
    io.vtable = &vtable;

    const Writer = struct {
        path: [std.posix.PATH_MAX - 1:0]u8,
        ready: std.Io.Event = .unset,
        opened: std.atomic.Value(bool) = .init(false),
        cancel: std.atomic.Value(bool) = .init(false),
        wrote: std.atomic.Value(isize) = .init(-99),

        fn run(w: *@This()) void {
            w.ready.set(testing.io);
            const fd = std.c.open(&w.path, .{ .ACCMODE = .WRONLY });
            w.opened.store(true, .release);
            if (fd < 0) return;
            defer _ = std.c.close(fd);
            if (w.cancel.load(.acquire)) return;
            w.wrote.store(std.c.write(fd, "data\n", 5), .release);
        }
    };
    var writer: Writer = .{ .path = full_z };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var reader_done = false;
    defer {
        if (!reader_done) {
            writer.cancel.store(true, .release);
            if (!writer.opened.load(.acquire)) {
                const fd = std.c.open(&full_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true });
                if (fd >= 0) _ = std.c.close(fd);
            }
        }
        thread.join();
    }

    try writer.ready.waitTimeout(testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(!writer.opened.load(.acquire));

    const context: Context = .{ .io = io, .root = root };
    const res = try read(arena, &context, Args.parse(arena, "{\"path\":\"w.fifo\"}"), false);
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "not a regular file") != null);
    try testing.expectEqual(@as(usize, 0), Probe.opens);
    try testing.expect(!writer.opened.load(.acquire));

    const rd = std.c.open(&full_z, .{ .ACCMODE = .RDONLY });
    try testing.expect(rd >= 0);
    defer _ = std.c.close(rd);
    var got: [16]u8 = undefined;
    const got_len = std.c.read(rd, &got, got.len);
    reader_done = true;
    try testing.expectEqual(@as(isize, 5), got_len);
    try testing.expectEqualStrings("data\n", got[0..5]);
    try testing.expect(writer.opened.load(.acquire));
    try testing.expectEqual(@as(isize, 5), writer.wrote.load(.acquire));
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

test "harness files: grep with few hits returns definition bodies under a line cap" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.context.finder = trees.finder();

    try fixture.put("src/a.zig",
        \\// Doc of alpha.
        \\fn alpha(x: i32) i32 {
        \\    const needle = x + 1;
        \\    return needle;
        \\}
        \\
        \\fn beta() void {
        \\    const shared = 1;
        \\    _ = shared;
        \\}
        \\
        \\fn gamma() void {
        \\    const shared = 2;
        \\    _ = shared;
        \\}
        \\
    );
    try fixture.put("src/b.zig",
        \\fn delta() void {
        \\    const shared = 3;
        \\    _ = shared;
        \\}
        \\
        \\fn epsilon() void {
        \\    const four_hit = 1;
        \\    _ = four_hit;
        \\}
        \\
    );
    try fixture.put("src/c.zig",
        \\const outside_hit = 1;
        \\fn zeta() void {
        \\    const three_files = 1;
        \\    _ = three_files;
        \\}
        \\
    );

    // 1 hit in 1 definition: returns the body directly, not the summary table.
    const one = try fixture.search(grep, "{\"pattern\":\"needle\",\"path\":\"src\"}", false);
    try testing.expect(!one.failed);
    try testing.expectEqualStrings(
        "alpha · src/a.zig:2-5 · 4 lines + 1 doc line\n" ++
            "     1\t// Doc of alpha.\n" ++
            "     2\tfn alpha(x: i32) i32 {\n" ++
            "     3\t    const needle = x + 1;\n" ++
            "     4\t    return needle;\n" ++
            "     5\t}\n",
        one.text,
    );

    // Structured=true keeps its table text and JSON items shape.
    const structured = try fixture.search(grep, "{\"pattern\":\"needle\",\"path\":\"src\"}", true);
    try testing.expect(!structured.failed);
    try testing.expect(std.mem.startsWith(u8, structured.text, "summary: 2 occurrences of needle"));
    try testing.expect(std.mem.find(u8, structured.details_json, "\"items\":[") != null);

    // 3 definitions across 2 files: returns all 3 bodies.
    const three = try fixture.search(grep, "{\"pattern\":\"shared\",\"path\":\"src\"}", false);
    try testing.expect(!three.failed);
    try testing.expect(std.mem.find(u8, three.text, "beta · src/a.zig:7-10") != null);
    try testing.expect(std.mem.find(u8, three.text, "gamma · src/a.zig:12-15") != null);
    try testing.expect(std.mem.find(u8, three.text, "delta · src/b.zig:1-4") != null);

    // More than 3 definitions (4 defs in 2 files): falls back to the summary table.
    const four = try fixture.search(
        grep,
        "{\"pattern\":\"shared|four_hit\",\"path\":\"src\"}",
        false,
    );
    try testing.expect(!four.failed);
    try testing.expect(std.mem.startsWith(u8, four.text, "summary: "));

    // More than 2 files (3 defs in 3 files): falls back to the summary table.
    const three_files = try fixture.search(
        grep,
        "{\"pattern\":\"needle|four_hit|three_files\",\"path\":\"src\"}",
        false,
    );
    try testing.expect(!three_files.failed);
    try testing.expect(std.mem.startsWith(u8, three_files.text, "summary: "));

    // A hit outside every definition: falls back to the summary table.
    try fixture.put("src/d.zig", "// stray comment\n");
    const outside = try fixture.search(
        grep,
        "{\"pattern\":\"stray\",\"path\":\"src/d.zig\"}",
        false,
    );
    try testing.expect(!outside.failed);
    try testing.expect(std.mem.startsWith(u8, outside.text, "summary: "));

    // A definition over 60 lines is cut at 60 lines with a cut marker.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "fn big() void {\n");
    for (0..80) |i| {
        try long.print(arena, "    const v{d} = {d};\n", .{ i, i });
    }
    try long.appendSlice(arena, "    const long_needle = 1;\n}\n");
    try fixture.put("src/long.zig", long.items);
    const cut = try fixture.search(
        grep,
        "{\"pattern\":\"long_needle\",\"path\":\"src/long.zig\"}",
        false,
    );
    try testing.expect(!cut.failed);
    try testing.expect(std.mem.find(u8, cut.text, "big · src/long.zig:1-83 · 83 lines") != null);
    const want_cut = "[cut at 60 lines: lines 1-60 shown, 23 of 83 left out; " ++
        "read on with offset=61]";
    try testing.expect(std.mem.find(u8, cut.text, want_cut) != null);
}
