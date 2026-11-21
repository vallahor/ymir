//! The file tools: read, write, edit, grep, find and ls. Each runs on the caller's thread and
//! puts its texts in the call's arena. A relative path is under the working folder; the caller
//! checked the call against the policy before it came here.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const catalog = @import("catalog.zig");
const model_text = @import("model_text.zig");
const cap = @import("cap.zig");
const pike = @import("../regex/pike.zig");
const rules = @import("../policy/rules.zig");
const read_defs = @import("read_defs.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const missing_path = @import("missing.zig");

const Result = catalog.Result;

/// Lines one read shows by default and at most.
pub const READ_LINES_MAX: u32 = cap.OUT_LINES;
/// Bytes of line text one read shows; a longer range ends early with a `next:` line.
pub const READ_TEXT_MAX: usize = cap.READ_CAP;
/// A longer line is cut in the text (the structured lines keep it whole).
pub const LINE_BYTES_MAX: usize = 2000;
/// The largest file read, edit and write load.
pub const FILE_BYTES_MAX: usize = 64 << 20;
/// The largest exact-bytes read (`raw=true`).
pub const RAW_BYTES_MAX: usize = 8 << 20;
/// Bytes at the start of a file that decide whether it is binary.
pub const BINARY_PROBE: usize = 8192;
/// The most files one grep or find walks.
pub const WALK_FILES_MAX: u32 = 50_000;
/// The most folders one walk opens.
const WALK_FOLDERS_MAX: u32 = 20_000;
/// The largest file grep searches; a larger one is skipped.
pub const GREP_FILE_BYTES_MAX: usize = 4 << 20;
/// The hits, paths and entries shown by default and at most.
pub const GREP_SHOWN_DEFAULT: u32 = 100;
/// expand: match lines outside every definition listed after the rows at most.
const GREP_OUTSIDE_MAX: u32 = 20;
pub const FIND_SHOWN_DEFAULT: u32 = 200;
pub const LS_SHOWN_DEFAULT: u32 = 500;
pub const SHOWN_MAX: u32 = 5000;
/// Bytes of a hit line in the text.
const HIT_BYTES_MAX: usize = 300;
/// The memory one regex run may take.
const REGEX_BYTES_MAX: usize = 16 << 20;
/// The most replacements of one edit call.
pub const EDITS_MAX: u32 = 64;
/// The most lines one file may have for read.
const LINES_MAX: u32 = 1 << 24;

/// Folders a walk never enters: build output and dependency stores. Hidden folders are
/// skipped too.
const SKIPPED_FOLDERS = [_][]const u8{ "node_modules", "zig-out", "target", "__pycache__" };

pub const Context = struct {
    io: Io,
    /// The working folder: an absolute path without a trailing separator.
    root: []const u8,
    /// The definitions and references of read's and grep's definition forms; null: the line
    /// finder's guesses. It must be safe to call from several threads.
    finder: ?finder_module.Finder = null,
};

/// The arguments of one call: a JSON object.
pub const Args = struct {
    object: ?std.json.ObjectMap,

    pub fn parse(arena: std.mem.Allocator, args_json: []const u8) Args {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return .{ .object = null };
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

pub fn fail(arena: std.mem.Allocator, comptime format: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .text = try std.fmt.allocPrint(arena, format, args), .failed = true };
}

/// A count argument: `fallback` when missing, else clamped into 1..`max`.
fn count_arg(args: Args, name: []const u8, fallback: u32, max: u32) u32 {
    const n = args.int(name) orelse return fallback;
    if (n < 1) return 1;
    if (n > max) return max;
    return @intCast(n);
}

/// The absolute path of a tool path: under the root when relative.
pub fn resolve(arena: std.mem.Allocator, context: *const Context, path: []const u8) error{OutOfMemory}![]const u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(arena, &.{path});
    return std.fs.path.resolve(arena, &.{ context.root, path });
}

/// The path the model reads: relative to the root when inside it.
pub fn display(context: *const Context, full: []const u8) []const u8 {
    const root = context.root;
    if (std.mem.eql(u8, full, root)) return ".";
    if (full.len > root.len and std.mem.startsWith(u8, full, root) and std.fs.path.isSep(full[root.len])) {
        return full[root.len + 1 ..];
    }
    return full;
}

/// The refusal of a raw read over RAW_BYTES_MAX (read_all's limit): the size and the ways to
/// read the file in parts.
fn raw_too_big(arena: std.mem.Allocator, context: *const Context, full: []const u8, shown_path: []const u8) error{OutOfMemory}!Result {
    const size = if (Io.Dir.cwd().statFile(context.io, full, .{})) |stat| stat.size else |_| RAW_BYTES_MAX + 1;
    return fail(arena, "{s} is {d} bytes, over the {d} of read_all, nothing read: stream it with for l, n in lines(path) do ... end (any size), or page it with tools.read{{path=..., offset=N, limit=M}}", .{ shown_path, size, RAW_BYTES_MAX });
}

pub const LoadError = Io.Dir.ReadFileAllocError;
const StoreError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;
/// The failures of a file tool that the model reads as one line.
pub const FileError = LoadError || StoreError || Io.Dir.OpenError;

pub fn file_error(arena: std.mem.Allocator, path: []const u8, err: FileError) error{OutOfMemory}!Result {
    return switch (err) {
        error.FileNotFound => fail(arena, "{s}: no such file", .{path}),
        error.IsDir => fail(arena, "{s} is a folder: use ls", .{path}),
        error.NotDir => fail(arena, "{s}: a part of the path is not a folder", .{path}),
        error.AccessDenied, error.PermissionDenied => fail(arena, "{s}: permission denied", .{path}),
        error.StreamTooLong, error.FileTooBig => fail(arena, "{s} is larger than {d} MiB", .{ path, FILE_BYTES_MAX >> 20 }),
        error.NoSpaceLeft => fail(arena, "{s}: the disk is full", .{path}),
        error.OutOfMemory => error.OutOfMemory,
        else => fail(arena, "{s}: {t}", .{ path, err }),
    };
}

/// The failure of a file tool that opens `full`: "cannot VERB PATH: WORD", with the nearest
/// folder that exists when the path does not.
fn open_error(arena: std.mem.Allocator, context: *const Context, comptime verb: []const u8, full: []const u8, err: FileError) error{OutOfMemory}!Result {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const shown_path = display(context, full);
    const near = if (err == error.FileNotFound) try missing_path.hint(arena, context, full) else "";
    return fail(arena, "cannot " ++ verb ++ " {s}: {s}{s}", .{ shown_path, missing_path.word(err), near });
}

pub fn load(arena: std.mem.Allocator, context: *const Context, full: []const u8, max: usize) LoadError![]u8 {
    return Io.Dir.cwd().readFileAlloc(context.io, full, arena, .limited(max + 1));
}

/// A NUL in the first bytes.
pub fn has_nul(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes[0..@min(bytes.len, BINARY_PROBE)], 0) != null;
}

/// A NUL in the first bytes, or mostly invalid text.
pub fn is_binary(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    const probe = bytes[0..@min(bytes.len, BINARY_PROBE)];
    if (std.mem.findScalar(u8, probe, 0) != null) return true;
    return (try model_text.clean(arena, probe)).binary;
}

fn json(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

// read ---------------------------------------------------------------------------------------

pub fn read(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const path = args.string("path") orelse return fail(arena, "read needs path", .{});
    if (read_defs.wanted(args)) return read_defs.read(arena, context, args, structured);
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    const raw = args.boolean("raw");
    const bytes = load(arena, context, full, if (raw) RAW_BYTES_MAX else FILE_BYTES_MAX) catch |err| switch (err) {
        error.StreamTooLong, error.FileTooBig => return if (raw) raw_too_big(arena, context, full, shown_path) else file_error(arena, shown_path, err),
        error.IsDir => return fail(arena, "{s} is a folder, not a file: list it with ls{{path=...}} or find{{pattern=\"dir/**/*.ext\"}}", .{shown_path}),
        else => return open_error(arena, context, "read", full, err),
    };
    if (try is_binary(arena, bytes)) return fail(arena, "{s} is a binary file ({d} bytes)", .{ shown_path, bytes.len });
    if (raw) {
        if (bytes.len > RAW_BYTES_MAX) return raw_too_big(arena, context, full, shown_path);
        const details = if (structured) try json(arena, .{ .path = shown_path, .content = bytes }) else "";
        return .{ .text = bytes, .details_json = details };
    }
    if (bytes.len > FILE_BYTES_MAX) return file_error(arena, shown_path, error.FileTooBig);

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
    if (total == 0) return .{ .text = try std.fmt.allocPrint(arena, "({s} is empty)", .{shown_path}) };
    const offset_arg = args.int("offset") orelse 1;
    const offset: u32 = if (offset_arg < 1) 1 else @intCast(@min(offset_arg, @as(i64, LINES_MAX)));
    const limit = count_arg(args, "limit", READ_LINES_MAX, READ_LINES_MAX);
    // Past the end: the last page, said once (a retry with a smaller offset costs a round trip).
    const clamped = offset > total;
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
            line = try std.fmt.allocPrint(arena, "{s}… [line cut: {d} of {d} bytes shown]", .{ kept, kept.len, line.len });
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
    write_page(writer, shown_path, offset, clamped, first, total, shown.items, long_lines, cut and last < total) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        const lines = all.items[first - 1 .. first - 1 + shown.items.len];
        details = try json(arena, .{ .path = shown_path, .first = first, .last = last, .total = total, .lines = lines });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// A read page: the clamp line of an offset past the end, the lines, the long line note and the
/// cut note of a page over READ_TEXT_MAX.
fn write_page(w: *Io.Writer, shown_path: []const u8, offset: u32, clamped: bool, first: u32, total: u32, lines: []const []const u8, long_lines: u32, cut: bool) Io.Writer.Error!void {
    if (clamped) try w.print("[offset {d} clamped: the file has {d} lines; its last lines follow]\n", .{ offset, total });
    try model_text.read(w, shown_path, first, total, lines);
    if (long_lines > 0) try w.print("[{d} long lines cut at {d} bytes; codemode read_all(path) gives the exact bytes]\n", .{ long_lines, LINE_BYTES_MAX });
    const last = first + @as(u32, @intCast(lines.len)) -| 1;
    if (cut) try w.print("[output cut at {d} bytes; read on with offset={d}]\n", .{ READ_TEXT_MAX, last + 1 });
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

fn store(context: *const Context, full: []const u8, data: []const u8) StoreError!void {
    if (std.fs.path.dirname(full)) |parent| try Io.Dir.cwd().createDirPath(context.io, parent);
    try Io.Dir.cwd().writeFile(context.io, .{ .sub_path = full, .data = data });
}

pub fn write(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const path = args.string("path") orelse return fail(arena, "write needs path", .{});
    const content = args.string("content") orelse return fail(arena, "write needs content", .{});
    if (content.len > FILE_BYTES_MAX) return fail(arena, "content is larger than {d} MiB", .{FILE_BYTES_MAX >> 20});
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    const existed = if (Io.Dir.cwd().statFile(context.io, full, .{})) |_| true else |_| false;
    store(context, full, content) catch |err| return file_error(arena, shown_path, err);
    const lines = std.mem.count(u8, content, "\n") + @intFromBool(content.len > 0 and content[content.len - 1] != '\n');
    const text = try std.fmt.allocPrint(arena, "{s} {s}: {d} bytes, {d} lines\n", .{ if (existed) "replaced" else "created", shown_path, content.len, lines });
    const details = if (structured) try json(arena, .{ .path = shown_path, .bytes = content.len, .created = !existed }) else "";
    return .{ .text = text, .details_json = details };
}

const Replacement = struct { old: []const u8, new: []const u8 };

pub fn edit(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const path = args.string("path") orelse return fail(arena, "edit needs path", .{});
    var replacements: std.ArrayList(Replacement) = .empty;
    if (args.get("edits")) |edits| {
        const items = switch (edits) {
            .array => |array| array.items,
            else => return fail(arena, "edits must be a list of {{oldText, newText}}", .{}),
        };
        if (items.len > EDITS_MAX) return fail(arena, "at most {d} edits in one call", .{EDITS_MAX});
        for (items, 1..) |item, number| {
            const object = switch (item) {
                .object => |object| object,
                else => return fail(arena, "edit {d}: needs oldText and newText", .{number}),
            };
            const one: Args = .{ .object = object };
            const old = one.string("oldText") orelse return fail(arena, "edit {d}: needs oldText", .{number});
            const new = one.string("newText") orelse return fail(arena, "edit {d}: needs newText", .{number});
            try replacements.append(arena, .{ .old = old, .new = new });
        }
    }
    if (args.string("oldText")) |old| {
        const new = args.string("newText") orelse return fail(arena, "edit needs newText", .{});
        try replacements.append(arena, .{ .old = old, .new = new });
    }
    if (replacements.items.len == 0) return fail(arena, "edit needs oldText and newText, or edits", .{});
    const full = try resolve(arena, context, path);
    const shown_path = display(context, full);
    var content: []const u8 = load(arena, context, full, FILE_BYTES_MAX) catch |err| return file_error(arena, shown_path, err);
    if (content.len > FILE_BYTES_MAX) return file_error(arena, shown_path, error.FileTooBig);
    var first_line: u32 = 0;
    for (replacements.items, 1..) |replacement, number| {
        if (replacement.old.len == 0) return fail(arena, "edit {d}: oldText is empty", .{number});
        const at = std.mem.find(u8, content, replacement.old) orelse
            return fail(arena, "edit {d}: oldText was not found in {s} (it must match exactly, with its blanks)", .{ number, shown_path });
        const matches = std.mem.count(u8, content, replacement.old);
        if (matches > 1) return fail(arena, "edit {d}: oldText matches {d} times in {s}; add text around it so it matches once", .{ number, matches, shown_path });
        if (number == 1) first_line = @intCast(std.mem.count(u8, content[0..at], "\n") + 1);
        content = try std.mem.concat(arena, u8, &.{ content[0..at], replacement.new, content[at + replacement.old.len ..] });
    }
    if (content.len > FILE_BYTES_MAX) return fail(arena, "the edited {s} would be larger than {d} MiB", .{ shown_path, FILE_BYTES_MAX >> 20 });
    store(context, full, content) catch |err| return file_error(arena, shown_path, err);
    const count = replacements.items.len;
    const text = try std.fmt.allocPrint(arena, "edited {s}: {d} {s}, first at line {d}\n", .{ shown_path, count, if (count == 1) "replacement" else "replacements", first_line });
    const details = if (structured) try json(arena, .{ .path = shown_path, .edits = count, .line = first_line }) else "";
    return .{ .text = text, .details_json = details };
}

// walks --------------------------------------------------------------------------------------

pub const Walk = struct {
    /// Paths relative to the walk's start, in name order (depth first).
    files: std.ArrayList([]const u8) = .empty,
    truncated: bool = false,
};

fn skipped_folder(name: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return true;
    for (SKIPPED_FOLDERS) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The files under `start` (a folder), depth first in name order, without recursion: the
/// pending folders are a stack.
pub fn walk(arena: std.mem.Allocator, io: Io, start: []const u8) error{OutOfMemory}!Walk {
    var result: Walk = .{};
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(arena, "");
    var opened: u32 = 0;
    var names: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    while (stack.pop()) |relative| {
        opened += 1;
        if (opened > WALK_FOLDERS_MAX) {
            result.truncated = true;
            break;
        }
        const full = if (relative.len == 0) start else try std.fs.path.join(arena, &.{ start, relative });
        var dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        names.clearRetainingCapacity();
        folders.clearRetainingCapacity();
        var iterator = dir.iterate();
        var entries: u32 = 0;
        while (iterator.next(io) catch |err| walk_end(err)) |entry| : (entries += 1) {
            if (entries >= WALK_FILES_MAX) {
                result.truncated = true;
                break;
            }
            const name = try arena.dupe(u8, entry.name);
            if (entry.kind == .directory) {
                if (!skipped_folder(name)) try folders.append(arena, name);
            } else try names.append(arena, name);
        }
        std.mem.sort([]const u8, names.items, {}, less_than);
        std.mem.sort([]const u8, folders.items, {}, less_than);
        for (names.items) |name| {
            if (result.files.items.len >= WALK_FILES_MAX) {
                result.truncated = true;
                return result;
            }
            try result.files.append(arena, if (relative.len == 0) name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ relative, name }));
        }
        // Reverse order on the stack: the first name comes out first.
        var index = folders.items.len;
        while (index > 0) {
            index -= 1;
            const name = folders.items[index];
            try stack.append(arena, if (relative.len == 0) name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ relative, name }));
        }
    }
    return result;
}

/// The display prefix of the walk's files: the start's display path and a `/`, or "" at the
/// root.
pub fn walk_prefix(arena: std.mem.Allocator, context: *const Context, start: []const u8) error{OutOfMemory}![]const u8 {
    const shown = display(context, start);
    if (std.mem.eql(u8, shown, ".")) return "";
    return std.fmt.allocPrint(arena, "{s}/", .{shown});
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

// grep ---------------------------------------------------------------------------------------

const Matcher = struct {
    literal: ?[]const u8,
    ignore_case: bool,
    program: pike.Program = undefined,
    machine: pike.Machine = undefined,
    unicode: bool = true,

    /// The 0-based byte column of the first match in `line`, or null.
    fn find(matcher: *Matcher, arena: std.mem.Allocator, line: []const u8) ?usize {
        if (matcher.literal) |needle| {
            if (!matcher.ignore_case) return std.mem.find(u8, line, needle);
            return std.ascii.findIgnoreCase(line, needle);
        }
        const run = pike.run(arena, &matcher.machine, &matcher.program, line, 0, matcher.unicode) catch |err| switch (err) {
            // A line over the match budget, or with no memory for it, counts as no match.
            error.OutOfMemory, error.Over => return null,
        };
        if (!run.matched) return null;
        return @intCast(@max(run.saved[0], 0));
    }
};

pub fn grep(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const pattern = args.string("pattern") orelse return fail(arena, "grep needs pattern", .{});
    if (pattern.len == 0) return fail(arena, "grep needs a pattern that is not empty", .{});
    const limit = count_arg(args, "limit", GREP_SHOWN_DEFAULT, SHOWN_MAX);
    const glob = args.string("glob");
    const expand: read_defs.Expand = if (args.string("expand")) |text|
        std.meta.stringToEnum(read_defs.Expand, text) orelse return fail(arena, "unknown expand \"{s}\"; expand: definition, none", .{text})
    else
        .none;
    var lines_state: line_finder.LineFinder = .{};
    const finder = context.finder orelse lines_state.finder();
    var matcher: Matcher = .{ .literal = null, .ignore_case = args.boolean("ignore_case") };
    if (args.boolean("literal")) {
        matcher.literal = pattern;
    } else {
        const flags: pike.Flags = .{ .case_insensitive = matcher.ignore_case };
        matcher.program = pike.create(arena, pattern, flags) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadRegex => return fail(arena, "bad regex: {s} (RE2-like syntax; literal=true searches the text as it is)", .{pattern}),
            error.ProgramTooBig => return fail(arena, "the regex is too large: {s}", .{pattern}),
        };
        matcher.unicode = flags.unicode;
        matcher.machine = try pike.Machine.init(arena, &matcher.program, REGEX_BYTES_MAX);
    }
    const full = try resolve(arena, context, args.string("path") orelse ".");
    var files: []const []const u8 = &.{};
    var prefix: []const u8 = "";
    var truncated = false;
    var single: [1][]const u8 = undefined;
    const kind = kind_of_path(context.io, full) orelse return fail(arena, "{s}: no such file or folder", .{display(context, full)});
    if (kind == .directory) {
        const walked = try walk(arena, context.io, full);
        files = walked.files.items;
        truncated = walked.truncated;
        prefix = try walk_prefix(arena, context, full);
    } else {
        single[0] = display(context, full);
        files = &single;
    }

    var hits: std.ArrayList(model_text.Hit) = .empty;
    var columns: std.ArrayList(u32) = .empty;
    var definitions: std.ArrayList(?read_defs.Enclosing) = .empty;
    // expand: the shown matches outside every definition, as "path:line:text".
    var outside: std.ArrayList([]const u8) = .empty;
    var outside_count: u32 = 0;
    // expand: the files with a match whose references refs cannot read (read_defs.refs_skip).
    var unparsed: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    var file_count: u64 = 0;
    for (files) |file| {
        if (glob) |g| {
            if (!glob_matches(g, file)) continue;
        }
        const file_full = if (kind == .directory) try std.fs.path.join(arena, &.{ full, file }) else full;
        var scratch_state: std.heap.ArenaAllocator = .init(arena);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const bytes = load(scratch, context, file_full, GREP_FILE_BYTES_MAX) catch continue;
        if (bytes.len > GREP_FILE_BYTES_MAX) continue;
        if (std.mem.findScalar(u8, bytes[0..@min(bytes.len, BINARY_PROBE)], 0) != null) continue;
        var in_file = false;
        // The file's definitions, read at its first shown row (expand only).
        var file_defs: ?read_defs.FileDefs = null;
        var defs_read = false;
        var line_number: u32 = 0;
        var rest: []const u8 = bytes;
        while (rest.len > 0 and line_number < LINES_MAX) {
            line_number += 1;
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const line = rest[0..end];
            rest = if (end < rest.len) rest[end + 1 ..] else rest[rest.len..];
            const column = matcher.find(scratch, line) orelse continue;
            total += 1;
            if (!in_file) {
                in_file = true;
                file_count += 1;
                if (expand == .definition) {
                    if (try read_defs.refs_skip(scratch, context, finder, file_full) != null) {
                        try unparsed.append(arena, if (kind == .directory) try std.mem.concat(arena, u8, &.{ prefix, file }) else file);
                    }
                }
            }
            if (hits.items.len + outside_count >= limit) continue;
            const shown_path = if (kind == .directory) try std.mem.concat(arena, u8, &.{ prefix, file }) else file;
            const cut = try arena.dupe(u8, utf8_prefix(std.mem.trimEnd(u8, line, "\r"), HIT_BYTES_MAX));
            var suffix: []const u8 = "";
            var definition: ?read_defs.Enclosing = null;
            if (expand == .definition) {
                if (!defs_read) {
                    defs_read = true;
                    file_defs = try read_defs.file_defs(scratch, finder, file_full, bytes);
                }
                if (file_defs) |defs| {
                    if (try read_defs.enclosing(arena, defs, line_number)) |found| {
                        suffix = found.suffix;
                        definition = found.def;
                    }
                }
                if (definition == null) {
                    outside_count += 1;
                    if (outside.items.len < GREP_OUTSIDE_MAX) try outside.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}:{s}", .{ shown_path, line_number, cut }));
                    continue;
                }
            }
            try hits.append(arena, .{ .path = shown_path, .line = line_number, .text = cut, .suffix = suffix });
            try columns.append(arena, @intCast(@min(column + 1, std.math.maxInt(u32))));
            try definitions.append(arena, definition);
        }
    }
    if (total == 0) {
        const text = try std.fmt.allocPrint(arena, "summary: no match of {s} in {d} {s}\n", .{ pattern, files.len, if (files.len == 1) "file" else "files" });
        const details = if (structured) try json(arena, .{ .items = &[_]u8{}, .truncated = truncated }) else "";
        return .{ .text = text, .details_json = details };
    }
    var out: Io.Writer.Allocating = .init(arena);
    model_text.grep(&out.writer, pattern, total, file_count, hits.items, hits.items.len + outside_count) catch return error.OutOfMemory;
    if (outside_count > 0) {
        const w = &out.writer;
        w.print("[{d} matches outside every definition]\n", .{outside_count}) catch return error.OutOfMemory;
        for (outside.items) |line| w.print("{s}\n", .{line}) catch return error.OutOfMemory;
        if (outside_count > outside.items.len) w.print("[{d} more]\n", .{outside_count - outside.items.len}) catch return error.OutOfMemory;
    }
    if (truncated) out.writer.print("note: the search stopped at {d} files\n", .{WALK_FILES_MAX}) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        const Item = struct { path: []const u8, line: u32, col: u32, text: []const u8, def: ?read_defs.Enclosing = null };
        const items = try arena.alloc(Item, hits.items.len);
        for (hits.items, columns.items, definitions.items, items) |hit, column, definition, *item| {
            item.* = .{ .path = hit.path, .line = hit.line, .col = column, .text = hit.text, .def = definition };
        }
        const shown_all = hits.items.len + outside_count >= total;
        details = if (expand == .definition)
            std.json.Stringify.valueAlloc(arena, .{ .items = items, .outside = outside.items, .unparsed = unparsed.items, .truncated = truncated or !shown_all }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory
        else
            std.json.Stringify.valueAlloc(arena, .{ .items = items, .truncated = truncated or !shown_all }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    }
    return .{ .text = out.written(), .details_json = details };
}

/// A glob without `/` matches the file's name at any depth; one with `/` the whole relative
/// path.
fn glob_matches(glob: []const u8, relative: []const u8) bool {
    if (std.mem.findScalar(u8, glob, '/') != null) return rules.glob_match(glob, relative);
    const slash = std.mem.findScalarLast(u8, relative, '/');
    const name = if (slash) |at| relative[at + 1 ..] else relative;
    return rules.glob_match(glob, name);
}

// find and ls --------------------------------------------------------------------------------

pub fn find(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const pattern = args.string("pattern") orelse return fail(arena, "find needs pattern", .{});
    const limit = count_arg(args, "limit", FIND_SHOWN_DEFAULT, SHOWN_MAX);
    const full = try resolve(arena, context, args.string("path") orelse ".");
    if (kind_of_path(context.io, full) != .directory) return fail(arena, "{s}: no such folder", .{display(context, full)});
    const walked = try walk(arena, context.io, full);
    const prefix = try walk_prefix(arena, context, full);
    var paths: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    for (walked.files.items) |file| {
        if (!glob_matches(pattern, file)) continue;
        total += 1;
        if (paths.items.len < limit) try paths.append(arena, try std.mem.concat(arena, u8, &.{ prefix, file }));
    }
    var out: Io.Writer.Allocating = .init(arena);
    if (total == 0) {
        out.writer.print("summary: no file matches {s}\n", .{pattern}) catch return error.OutOfMemory;
    } else model_text.find(&out.writer, arena, paths.items, total) catch return error.OutOfMemory;
    if (walked.truncated) out.writer.print("note: the search stopped at {d} files\n", .{WALK_FILES_MAX}) catch return error.OutOfMemory;
    const details = if (structured) try json(arena, .{ .paths = paths.items, .total = total, .truncated = walked.truncated or paths.items.len < total }) else "";
    return .{ .text = out.written(), .details_json = details };
}

fn entry_less_than(_: void, a: model_text.Entry, b: model_text.Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn ls(arena: std.mem.Allocator, context: *const Context, args: Args, structured: bool) error{OutOfMemory}!Result {
    const limit = count_arg(args, "limit", LS_SHOWN_DEFAULT, SHOWN_MAX);
    const full = try resolve(arena, context, args.string("path") orelse ".");
    const shown_path = display(context, full);
    var dir = Io.Dir.cwd().openDir(context.io, full, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return fail(arena, "{s} is a file: use read", .{shown_path}),
        else => return open_error(arena, context, "list", full, err),
    };
    defer dir.close(context.io);
    var entries: std.ArrayList(model_text.Entry) = .empty;
    var total: u64 = 0;
    var iterator = dir.iterate();
    while (iterator.next(context.io) catch |err| walk_end(err)) |entry| {
        total += 1;
        if (entries.items.len >= WALK_FILES_MAX) continue;
        var folder = entry.kind == .directory;
        if (entry.kind == .sym_link) {
            const target = try std.fs.path.join(arena, &.{ full, entry.name });
            folder = kind_of_path(context.io, target) == .directory;
        }
        try entries.append(arena, .{ .name = try arena.dupe(u8, entry.name), .folder = folder });
    }
    std.mem.sort(model_text.Entry, entries.items, {}, entry_less_than);
    const shown = entries.items[0..@min(entries.items.len, limit)];
    var out: Io.Writer.Allocating = .init(arena);
    model_text.ls(&out.writer, arena, shown, total) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        const Item = struct { name: []const u8, folder: bool };
        const items = try arena.alloc(Item, shown.len);
        for (shown, items) |entry, *item| item.* = .{ .name = entry.name, .folder = entry.folder };
        details = try json(arena, .{ .entries = items, .total = total, .truncated = shown.len < total });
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

    fn call(fixture: *Fixture, comptime tool: anytype, args_json: []const u8, structured: bool) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(arena, &fixture.context, Args.parse(arena, args_json), structured);
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "harness files: read numbers lines, pages with offset and refuses binary files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.txt", "one\r\ntwo\nthree\n");
    const all = try fixture.call(read, "{\"path\":\"a.txt\"}", true);
    try testing.expect(!all.failed);
    try testing.expectEqualStrings("path: a.txt\nlines: 1-3 of 3\ntext[3\t]{line\ttext:raw}:\n  1\tone\n  2\ttwo\n  3\tthree\n", all.text);
    try testing.expectEqualStrings("{\"path\":\"a.txt\",\"first\":1,\"last\":3,\"total\":3,\"lines\":[\"one\",\"two\",\"three\"]}", all.details_json);
    const page = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}", false);
    try testing.expectEqualStrings("path: a.txt\nlines: 2-2 of 3\ntext[1\t]{line\ttext:raw}:\n  2\ttwo\n", page.text);
    const past = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":9,\"limit\":2}", false);
    try testing.expect(!past.failed);
    try testing.expectEqualStrings("[offset 9 clamped: the file has 3 lines; its last lines follow]\npath: a.txt\nlines: 2-3 of 3\ntext[2\t]{line\ttext:raw}:\n  2\ttwo\n  3\tthree\n", past.text);
    try fixture.put("empty.txt", "");
    try testing.expectEqualStrings("(empty.txt is empty)", (try fixture.call(read, "{\"path\":\"empty.txt\"}", false)).text);
    const long = try fixture.arena_state.allocator().alloc(u8, LINE_BYTES_MAX + 5);
    @memset(long, 'y');
    try fixture.put("long.txt", long);
    const cut_line = try fixture.call(read, "{\"path\":\"long.txt\"}", false);
    try testing.expect(std.mem.endsWith(u8, cut_line.text, "y… [line cut: 2000 of 2005 bytes shown]\n[1 long lines cut at 2000 bytes; codemode read_all(path) gives the exact bytes]\n"));
    const raw = try fixture.call(read, "{\"path\":\"a.txt\",\"raw\":true}", true);
    try testing.expectEqualStrings("{\"path\":\"a.txt\",\"content\":\"one\\r\\ntwo\\nthree\\n\"}", raw.details_json);
    try fixture.put("b.bin", "a\x00b");
    const binary = try fixture.call(read, "{\"path\":\"b.bin\",\"raw\":true}", true);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("b.bin is a binary file (3 bytes)", binary.text);
    const big = try fixture.arena_state.allocator().alloc(u8, RAW_BYTES_MAX + 1);
    @memset(big, 'x');
    try fixture.put("big.txt", big);
    const over = try fixture.call(read, "{\"path\":\"big.txt\",\"raw\":true}", true);
    try testing.expect(over.failed);
    try testing.expectEqualStrings("big.txt is 8388609 bytes, over the 8388608 of read_all, nothing read: stream it with for l, n in lines(path) do ... end (any size), or page it with tools.read{path=..., offset=N, limit=M}", over.text);
    const gone = try fixture.call(read, "{\"path\":\"qqqq.txt\"}", false);
    try testing.expect(gone.failed);
    try testing.expectEqualStrings("cannot read qqqq.txt: Not_Exist\nNearest folder that exists: .. It has: a.txt, b.bin, big.txt, empty.txt, long.txt.", gone.text);
    try fixture.put("src/parser.zig", "");
    const near = try fixture.call(read, "{\"path\":\"src/parsr.zig\"}", false);
    try testing.expectEqualStrings("cannot read src/parsr.zig: Not_Exist\nNearest folder that exists: src. Close names there: parser.zig.", near.text);
    const folder = try fixture.call(read, "{\"path\":\"src\"}", false);
    try testing.expectEqualStrings("src is a folder, not a file: list it with ls{path=...} or find{pattern=\"dir/**/*.ext\"}", folder.text);
}

test "harness files: write makes folders, edit needs one match" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const wrote = try fixture.call(write, "{\"path\":\"d/e/f.txt\",\"content\":\"a = 1\\nb = 1\\n\"}", false);
    try testing.expectEqualStrings("created d/e/f.txt: 12 bytes, 2 lines\n", wrote.text);
    const twice = try fixture.call(edit, "{\"path\":\"d/e/f.txt\",\"oldText\":\" = 1\",\"newText\":\" = 2\"}", false);
    try testing.expect(twice.failed);
    try testing.expectEqualStrings("edit 1: oldText matches 2 times in d/e/f.txt; add text around it so it matches once", twice.text);
    const missing = try fixture.call(edit, "{\"path\":\"d/e/f.txt\",\"oldText\":\"c = 1\",\"newText\":\"\"}", false);
    try testing.expect(missing.failed);
    const ok = try fixture.call(edit, "{\"path\":\"d/e/f.txt\",\"edits\":[{\"oldText\":\"a = 1\",\"newText\":\"a = 2\"},{\"oldText\":\"b = 1\",\"newText\":\"b = 3\"}]}", false);
    try testing.expectEqualStrings("edited d/e/f.txt: 2 replacements, first at line 1\n", ok.text);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("a = 2\nb = 3\n", try fixture.tmp.dir.readFile(testing.io, "d/e/f.txt", &buffer));
}

test "harness files: grep rows carry no column, find and ls group their names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "fn main() void {}\nconst x = main;\n");
    try fixture.put("src/b.txt", "main here\n");
    try fixture.put(".hidden/c.zig", "fn main() void {}\n");
    try fixture.put("README.md", "no match\n");
    const hits = try fixture.call(grep, "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}", true);
    try testing.expect(!hits.failed);
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of ma[i]n\b in 1 file
        \\shown: all
        \\"src/a.zig"[2]{line,text:raw}:
        \\  1,fn main() void {}
        \\  2,const x = main;
        \\
    , hits.text);
    try testing.expectEqualStrings("{\"items\":[{\"path\":\"src/a.zig\",\"line\":1,\"col\":4,\"text\":\"fn main() void {}\"},{\"path\":\"src/a.zig\",\"line\":2,\"col\":11,\"text\":\"const x = main;\"}],\"truncated\":false}", hits.details_json);
    const bad = try fixture.call(grep, "{\"pattern\":\"(a\"}", false);
    try testing.expect(bad.failed);
    const found = try fixture.call(find, "{\"pattern\":\"*.zig\",\"limit\":5}", true);
    try testing.expectEqualStrings("summary: 1 file in 1 folder\n\"src/\"[1]: a.zig\n", found.text);
    const listed = try fixture.call(ls, "{}", false);
    try testing.expectEqualStrings("dirs[2]: .hidden,src\nfiles[1]: README.md\n", listed.text);
}
