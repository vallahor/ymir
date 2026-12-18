//! fff (github.com/dmtrKovalenko/fff, MIT licence): a file index with a fuzzy path search and a
//! content grep, in a C library that the server loads at run time. Nothing links it: a machine
//! without the library, or with one that does not load, searches with rg or the server's own
//! search. The C layouts are the ones of fff's C header (crates/fff-c/include/fff.h) at the
//! pinned VERSION; the comptime blocks lock their sizes and offsets.
//!
//! An `Index` scans one folder on fff's own threads. Its calls are not safe from two threads at
//! once: the owner serializes them.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const DynamicLibrary = @import("../plugin/native_plugin.zig").Library;
const Stop = @import("stop.zig");
const test_options = @import("test_options");

/// The fff version the release ships beside the server.
pub const VERSION = "0.11.0";

/// The file name of the library: the release puts it beside the server's binary.
pub const LIBRARY_NAME = switch (builtin.os.tag) {
    .macos => "libfff_c.dylib",
    .windows => "libfff_c.dll",
    else => "libfff_c.so",
};

/// The most hits, files and entries one call gives (the C API counts in u32).
pub const RESULTS_MAX: u32 = 1_000_000;
/// One grep page searches at most this long (fff checks it between files); the stop is
/// checked between pages, so a search ends within about this time after a stop.
pub const GREP_PAGE_MS: u64 = 100;
/// The most pages of one grep: the deadline normally ends a long grep first.
const GREP_PAGES_MAX: u32 = 100_000;
/// The first scan is waited for in slices of this length; the stop is checked between them.
const SCAN_SLICE_MS: u64 = 50;
/// The bytes of the `current` file of the installed versions.
const CURRENT_BYTES_MAX: usize = 256;

// The C layouts --------------------------------------------------------------------------------

/// FffResult: every call but the frees answers with one; `free_result` frees it.
pub const FfiResult = extern struct {
    success: bool,
    error_text: ?[*:0]const u8,
    handle: ?*anyopaque,
    int_value: i64,
};

/// FffCreateOptions, version 1.
pub const CreateOptions = extern struct {
    version: u32 = 1,
    base_path: [*:0]const u8,
    frecency_db_path: ?[*:0]const u8 = null,
    history_db_path: ?[*:0]const u8 = null,
    enable_mmap_cache: bool = false,
    enable_content_indexing: bool = false,
    watch: bool = false,
    ai_mode: bool = false,
    log_file_path: ?[*:0]const u8 = null,
    log_level: ?[*:0]const u8 = null,
    cache_budget_max_files: u64 = 0,
    cache_budget_max_bytes: u64 = 0,
    cache_budget_max_file_size: u64 = 0,
    enable_fs_root_scanning: bool = false,
    enable_home_dir_scanning: bool = false,
};

/// FffMixedSearchResult: the head that the server reads.
pub const MixedResult = extern struct {
    items: ?*anyopaque,
    scores: ?*anyopaque,
    count: u32,
    total_matched: u32,
    total_files: u32,
    total_dirs: u32,
};

/// FffMixedItem: the head that the server reads.
pub const MixedItem = extern struct {
    /// 0 a file, 1 a folder.
    kind: u8,
    relative_path: ?[*:0]const u8,
    display: ?[*:0]const u8,
};

pub const GrepMatch = extern struct {
    relative_path: ?[*:0]const u8,
    file_name: ?[*:0]const u8,
    git_status: ?[*:0]const u8,
    line_content: ?[*:0]const u8,
    match_ranges: ?*anyopaque,
    context_before: ?*anyopaque,
    context_after: ?*anyopaque,
    size: u64,
    modified: u64,
    total_frecency: i64,
    access_frecency: i64,
    modification_frecency: i64,
    line_number: u64,
    byte_offset: u64,
    column: u32,
    match_ranges_count: u32,
    before_count: u32,
    after_count: u32,
    fuzzy_score: u16,
    has_fuzzy: bool,
    is_binary: bool,
    is_definition: bool,
};

pub const GrepResult = extern struct {
    items: ?[*]const GrepMatch,
    count: u32,
    total_matched: u32,
    files_searched: u32,
    total_files: u32,
    filtered_files: u32,
    /// The file offset where the next page starts; 0: every file was searched.
    next_offset: u32,
    regex_fallback_error: ?[*:0]const u8,
};

pub const FileItem = extern struct {
    relative_path: ?[*:0]const u8,
    file_name: ?[*:0]const u8,
    git_status: ?[*:0]const u8,
    size: u64,
    modified: u64,
    access_frecency: i64,
    modification_frecency: i64,
    total_frecency: i64,
    is_binary: bool,
};

pub const SearchResult = extern struct {
    items: ?[*]const FileItem,
    scores: ?*anyopaque,
    count: u32,
    total_matched: u32,
    total_files: u32,
    location: extern struct { tag: u8, line: i32, column: i32, end_line: i32, end_column: i32 },
};

comptime {
    assert(@sizeOf(CreateOptions) == 88);
    assert(@offsetOf(CreateOptions, "ai_mode") == 35);
    assert(@offsetOf(MixedResult, "count") == 16);
    assert(@offsetOf(MixedResult, "total_dirs") == 28);
    assert(@offsetOf(MixedItem, "relative_path") == 8);
    assert(@offsetOf(MixedItem, "display") == 16);
    assert(@sizeOf(GrepMatch) == 136);
    assert(@offsetOf(GrepMatch, "total_frecency") == 72);
    assert(@offsetOf(GrepMatch, "line_number") == 96);
    assert(@offsetOf(GrepMatch, "column") == 112);
    assert(@offsetOf(GrepMatch, "fuzzy_score") == 128);
    assert(@offsetOf(GrepMatch, "has_fuzzy") == 130);
    assert(@offsetOf(GrepMatch, "is_binary") == 131);
    assert(@offsetOf(GrepMatch, "is_definition") == 132);
    assert(@sizeOf(GrepResult) == 40);
    assert(@sizeOf(FileItem) == 72);
    assert(@offsetOf(FileItem, "size") == 24);
    assert(@offsetOf(FileItem, "total_frecency") == 56);
    assert(@offsetOf(FileItem, "is_binary") == 64);
    assert(@sizeOf(SearchResult) == 48);
}

/// The library's functions that the server calls. Each field is the C symbol without its
/// `fff_` prefix.
pub const Api = struct {
    create_instance_with: *const fn (options: *const CreateOptions) callconv(.c) ?*FfiResult,
    destroy: *const fn (handle: *anyopaque) callconv(.c) void,
    wait_for_scan: *const fn (handle: *anyopaque, timeout_ms: u64) callconv(.c) ?*FfiResult,
    scan_files: *const fn (handle: *anyopaque) callconv(.c) ?*FfiResult,
    search_mixed: *const fn (
        handle: *anyopaque,
        query: [*:0]const u8,
        current: [*:0]const u8,
        max_threads: u32,
        page_index: u32,
        page_size: u32,
        combo_boost: i32,
        min_combo: u32,
    ) callconv(.c) ?*FfiResult,
    mixed_search_result_get_item: *const fn (
        result: *anyopaque,
        index: u32,
    ) callconv(.c) ?*const MixedItem,
    free_mixed_search_result: *const fn (result: *anyopaque) callconv(.c) void,
    free_result: *const fn (result: *FfiResult) callconv(.c) void,
    live_grep_ex: *const fn (
        handle: *anyopaque,
        query: [*:0]const u8,
        mode: u8,
        max_file_size: u64,
        max_per_file: u32,
        smart_case: bool,
        file_offset: u32,
        page_limit: u32,
        budget_ms: u64,
        enforce_budget: bool,
        before: u32,
        after: u32,
        classify: u8,
    ) callconv(.c) ?*FfiResult,
    free_grep_result: *const fn (result: *GrepResult) callconv(.c) void,
    glob: *const fn (
        handle: *anyopaque,
        pattern: [*:0]const u8,
        current: ?[*:0]const u8,
        max_threads: u32,
        page_index: u32,
        page_size: u32,
    ) callconv(.c) ?*FfiResult,
    free_search_result: *const fn (result: *SearchResult) callconv(.c) void,
    /// Optional 0.11.0 AI symbol (`fff_search`): frecency-ranked fuzzy file search.
    search: ?*const fn (
        handle: *anyopaque,
        query: [*:0]const u8,
        current: ?[*:0]const u8,
        max_threads: u32,
        page_index: u32,
        page_size: u32,
        combo_boost: i32,
        min_combo: u32,
    ) callconv(.c) ?*FfiResult = null,
    /// Optional 0.11.0 AI symbol (`fff_multi_grep_ex`): single-pass multi-pattern grep.
    multi_grep_ex: ?*const fn (
        handle: *anyopaque,
        patterns: [*:0]const u8,
        constraints: ?[*:0]const u8,
        max_file_size: u64,
        max_per_file: u32,
        smart_case: bool,
        file_offset: u32,
        page_limit: u32,
        budget_ms: u64,
        enforce_budget: bool,
        before: u32,
        after: u32,
        classify: u8,
    ) callconv(.c) ?*FfiResult = null,
};

// The library ----------------------------------------------------------------------------------

pub const LoadError = error{
    /// The file is missing or is not a library for this machine.
    LibraryOpen,
    /// The library lacks a function the server calls: another program, or an older fff.
    SymbolMissing,
    OutOfMemory,
};

pub const Library = struct {
    /// Null: functions the caller gave (a fake in tests).
    library: ?DynamicLibrary,
    api: Api,

    /// Opens the library at `path` and finds every function of `Api`. On an error nothing
    /// stays open.
    pub fn open(scratch: Allocator, path: []const u8) LoadError!Library {
        assert(path.len > 0);
        var library = DynamicLibrary.open(scratch, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |open_error| {
                std.log.debug("fff: {s} did not open: {t}", .{ path, open_error });
                return error.LibraryOpen;
            },
        };
        errdefer library.close();
        var api: Api = undefined;
        const field_names = @typeInfo(Api).@"struct".field_names;
        inline for (field_names) |name| {
            const FieldType = @FieldType(Api, name);
            if (@typeInfo(FieldType) == .optional) {
                const ChildType = @typeInfo(FieldType).optional.child;
                @field(api, name) = library.lookup(ChildType, "fff_" ++ name);
            } else {
                @field(api, name) = library.lookup(FieldType, "fff_" ++ name) orelse {
                    std.log.debug("fff: {s} has no fff_{s}", .{ path, name });
                    return error.SymbolMissing;
                };
            }
        }
        return .{ .library = library, .api = api };
    }

    /// Every index opened on it must be closed first: fff's threads run the library's code.
    pub fn close(library: *Library) void {
        if (library.library) |*open_library| open_library.close();
        library.* = undefined;
    }
};

/// Where the library is looked for.
pub const Places = struct {
    /// The path of YMIR_FFF_LIB: when set, the only candidate.
    override: ?[]const u8 = null,
    /// The folder of installed versions (`<state>/fff`): its `current` file names the version
    /// in use on its first line, and `<version>/LIBRARY_NAME` is that library.
    installed: ?[]const u8 = null,
    /// The folder of the server's binary: the release puts the bundled library there.
    program: ?[]const u8 = null,
};

/// The paths to try, in order: the override alone; else the installed version, then the one
/// beside the program. A broken installed version falls back to the bundled one.
pub fn candidates(arena: Allocator, io: Io, places: Places) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, 2);
    if (places.override) |path| {
        if (path.len > 0) {
            out.appendAssumeCapacity(path);
            return out.items;
        }
    }
    if (places.installed) |folder| {
        if (try installed_path(arena, io, folder)) |path| out.appendAssumeCapacity(path);
    }
    if (places.program) |folder| out.appendAssumeCapacity(
        try std.fs.path.join(arena, &.{ folder, LIBRARY_NAME }),
    );
    assert(out.items.len <= 2);
    return out.items;
}

/// The library of the installed version that `<folder>/current` names; null: none, or a
/// version name that is not one path part.
fn installed_path(arena: Allocator, io: Io, folder: []const u8) error{OutOfMemory}!?[]const u8 {
    const marker = try read_marker(arena, io, folder);
    if (marker.current.len == 0) return null;
    return try std.fs.path.join(arena, &.{ folder, marker.current, LIBRARY_NAME });
}

pub const Marker = struct { current: []const u8 = "", previous: []const u8 = "" };

pub fn read_marker(arena: Allocator, io: Io, folder: []const u8) Allocator.Error!Marker {
    const current_path = try std.fs.path.join(arena, &.{ folder, "current" });
    const data = Io.Dir.cwd().readFileAlloc(
        io,
        current_path,
        arena,
        .limited(CURRENT_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, data, " \t\r\n"), '\n');
    const current = std.mem.trim(u8, lines.next() orelse "", " \t\r");
    const previous = std.mem.trim(u8, lines.next() orelse "", " \t\r");
    if (!version_name(current)) return .{};
    return .{ .current = current, .previous = if (version_name(previous)) previous else "" };
}

pub const VERSION_BYTES_MAX = 64;

/// A version folder name: one path component on every system.
pub fn version_name(text: []const u8) bool {
    if (text.len == 0 or text.len > VERSION_BYTES_MAX) return false;
    if (text[0] == '.') return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '+' => {},
        else => return false,
    };
    return !std.mem.endsWith(u8, text, ".");
}

pub const Loaded = struct { library: Library, path: []const u8 };

/// The first candidate that loads; null when none does (the search falls back).
pub fn load_first(arena: Allocator, io: Io, places: Places) error{OutOfMemory}!?Loaded {
    const paths = try candidates(arena, io, places);
    for (paths) |path| {
        const library = Library.open(arena, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LibraryOpen, error.SymbolMissing => continue,
        };
        return .{ .library = library, .path = path };
    }
    return null;
}

// The index ------------------------------------------------------------------------------------

pub const IndexOptions = struct {
    /// fff follows the folder's changes itself (an index kept for long).
    watch: bool = false,
    /// fff's index of file contents and its mmap cache: a grep skips the files that cannot
    /// match, for more memory.
    content: bool = false,
    /// Activates libfff_c 0.11.0 AI features (`CreateOptions.ai_mode`); falls back to `false`
    /// if the loaded library rejects `ai_mode = true`.
    ai_mode: bool = true,
};

pub const CallError = error{
    /// The library answered with a failure or nothing.
    Failed,
    OutOfMemory,
};

pub const AiCallError = CallError || error{
    /// Optional 0.11.0 AI symbol is absent in the loaded library.
    Unsupported,
};

pub const GrepMode = enum(u8) { plain = 0, regex = 1, fuzzy = 2 };

/// Definition/usage classification mode for `fff_live_grep_ex` and `fff_multi_grep_ex`.
pub const ClassifyMode = enum(u8) {
    none = 0,
    classify = 1,
    definition_only = 2,
    usage_only = 3,
};

pub const GrepOptions = struct {
    mode: GrepMode = .plain,
    limit: u32 = 64,
    per_file: u32 = 0,
    smart_case: bool = false,
    before: u32 = 0,
    after: u32 = 0,
    classify: ClassifyMode = .none,
};

/// One matched line. `path` is relative to the index's folder, with `/` separators.
pub const Hit = struct {
    path: []const u8,
    line: u32,
    column: u32,
    text: []const u8,
    is_definition: bool = false,
    total_frecency: i64 = 0,
    fuzzy_score: u16 = 0,
    has_fuzzy: bool = false,
};

/// One frecency-ranked file returned by `fff_search`.
pub const FileHit = struct {
    relative_path: []const u8,
    size: u64,
    modified: u64,
    total_frecency: i64,
    access_frecency: i64,
    modification_frecency: i64,
    git_status: []const u8,
    is_binary: bool,
};

pub const FileSearch = struct {
    files: []const FileHit,
    total_matched: u64,
    total_files: u64,
};

pub const Grep = struct {
    hits: []const Hit,
    /// The matches fff counted over the pages searched.
    total: u64,
    /// Every file was searched and every match is in `hits`.
    complete: bool,
    /// fff searched the regex as plain text because it did not parse: why.
    regex_error: ?[]const u8,
};

pub const IndexedFile = struct { path: []const u8, binary: bool };

pub const Glob = struct { files: []const IndexedFile, total: u64 };

/// One file or folder of a path search; a folder's path ends with `/`.
pub const Entry = struct { path: []const u8, folder: bool };

/// An index of one folder. Its calls take the `Api` of the library that opened it.
pub const Index = struct {
    handle: *anyopaque,

    /// An index of the folder `root` (absolute). Its first scan starts at once on fff's threads.
    pub fn open(
        api: *const Api,
        scratch: Allocator,
        root: []const u8,
        options: IndexOptions,
    ) CallError!Index {
        assert(root.len > 0);
        if (has_nul(root)) return error.Failed;
        const base = try scratch.dupeSentinel(u8, root, 0);
        const create: CreateOptions = .{
            .base_path = base.ptr,
            .watch = options.watch,
            .enable_content_indexing = options.content,
            .enable_mmap_cache = options.content,
            .ai_mode = options.ai_mode,
        };
        if (try_open_with(api, &create)) |handle| return .{ .handle = handle };
        if (options.ai_mode) {
            std.log.debug("fff: ai_mode=true failed for {s}; retrying with ai_mode=false", .{root});
            var fallback = create;
            fallback.ai_mode = false;
            if (try_open_with(api, &fallback)) |handle| return .{ .handle = handle };
        }
        return error.Failed;
    }

    fn try_open_with(api: *const Api, create: *const CreateOptions) ?*anyopaque {
        const result = api.create_instance_with(create) orelse return null;
        defer api.free_result(result);
        if (!result.success) return null;
        return result.handle;
    }

    /// fff's threads stop; the library may close after.
    pub fn close(index: *Index, api: *const Api) void {
        api.destroy(index.handle);
        index.* = undefined;
    }

    /// True when the scan ended within `timeout_ms`.
    pub fn scanned(index: Index, api: *const Api, timeout_ms: u64) bool {
        const result = api.wait_for_scan(index.handle, timeout_ms) orelse return false;
        defer api.free_result(result);
        return result.success and result.int_value != 0;
    }

    /// Waits for the scan in slices, the stop checked between them.
    pub fn wait_scan(index: Index, api: *const Api, stop: Stop) Stop.Error!void {
        var slices: u64 = 0;
        // The deadline ends the wait; the slice count bounds it without one (one hour).
        while (slices < 3_600_000 / SCAN_SLICE_MS) : (slices += 1) {
            try stop.check();
            if (index.scanned(api, stop.left_ms(SCAN_SLICE_MS))) return;
        }
        return error.Timeout;
    }

    /// Scans the folder again: the changes the watcher did not give yet are in the next search.
    pub fn rescan(index: Index, api: *const Api) void {
        const result = api.scan_files(index.handle) orelse return;
        api.free_result(result);
    }

    /// The lines that `query` matches, at most `limit` and at most `per_file` a file (0: no
    /// limit a file), in fff's order. `query` uses fff's grammar: a word with `/` or a glob is
    /// a path filter. Case sensitive. The stop is checked between pages of at most
    /// GREP_PAGE_MS.
    pub fn grep(
        index: Index,
        api: *const Api,
        arena: Allocator,
        query: []const u8,
        mode: GrepMode,
        limit: u32,
        per_file: u32,
        stop: Stop,
    ) (CallError || Stop.Error)!Grep {
        return index.grep_ex(api, arena, query, .{
            .mode = mode,
            .limit = limit,
            .per_file = per_file,
        }, stop);
    }

    /// Extended `live_grep_ex` wrapper supporting plain/regex/fuzzy modes, definition
    /// classification (`classify`), smart-case, and context lines.
    pub fn grep_ex(
        index: Index,
        api: *const Api,
        arena: Allocator,
        query: []const u8,
        options: GrepOptions,
        stop: Stop,
    ) (CallError || Stop.Error)!Grep {
        const limit = options.limit;
        assert(limit >= 1 and limit <= RESULTS_MAX);
        if (has_nul(query)) return error.Failed;
        const text = try arena.dupeSentinel(u8, query, 0);
        var hits: std.ArrayList(Hit) = .empty;
        var total: u64 = 0;
        var complete = false;
        var regex_error: ?[]const u8 = null;
        var offset: u32 = 0;
        var pages: u32 = 0;
        while (pages < GREP_PAGES_MAX) : (pages += 1) {
            try stop.check();
            const wanted: u32 = limit - @as(u32, @intCast(hits.items.len));
            const result = api.live_grep_ex(
                index.handle,
                text.ptr,
                @backingInt(options.mode),
                0,
                options.per_file,
                options.smart_case,
                offset,
                wanted,
                stop.left_ms(GREP_PAGE_MS),
                true,
                options.before,
                options.after,
                @backingInt(options.classify),
            ) orelse return error.Failed;
            defer api.free_result(result);
            if (!result.success) return error.Failed;
            const page: *GrepResult = @ptrCast(
                @alignCast(result.handle orelse return error.Failed),
            );
            defer api.free_grep_result(page);
            // A page stops between files, so one file can give more matches than asked.
            const taken = @min(page.count, wanted);
            if (taken > 0) {
                const items = page.items orelse return error.Failed;
                try hits.ensureUnusedCapacity(arena, taken);
                for (items[0..taken]) |match| hits.appendAssumeCapacity(try hit_of(arena, match));
            }
            total += page.total_matched;
            if (page.regex_fallback_error) |why| {
                if (regex_error == null) regex_error = try arena.dupe(u8, std.mem.span(why));
            }
            offset = page.next_offset;
            if (page.count > taken) break;
            if (offset == 0) {
                complete = true;
                break;
            }
            if (hits.items.len >= limit) break;
        }
        // A stop during the last page must not publish its matches.
        try stop.check();
        return .{
            .hits = hits.items,
            .total = @max(total, hits.items.len),
            .complete = complete,
            .regex_error = regex_error,
        };
    }

    /// Single-pass multi-pattern grep via optional `fff_multi_grep_ex`.
    /// Returns `error.Unsupported` when the loaded library lacks `fff_multi_grep_ex`.
    pub fn multi_grep(
        index: Index,
        api: *const Api,
        arena: Allocator,
        patterns: []const []const u8,
        constraints: ?[]const u8,
        options: GrepOptions,
        stop: Stop,
    ) (AiCallError || Stop.Error)!Grep {
        const multi_fn = api.multi_grep_ex orelse return error.Unsupported;
        const limit = options.limit;
        assert(limit >= 1 and limit <= RESULTS_MAX);
        const joined = (try join_patterns_sentinel(arena, patterns)) orelse return .{
            .hits = &.{},
            .total = 0,
            .complete = true,
            .regex_error = null,
        };
        const constraint_c: ?[:0]const u8 = if (constraints) |c| blk: {
            if (has_nul(c)) return error.Failed;
            break :blk if (c.len > 0) try arena.dupeSentinel(u8, c, 0) else null;
        } else null;
        var hits: std.ArrayList(Hit) = .empty;
        var total: u64 = 0;
        var complete = false;
        var regex_error: ?[]const u8 = null;
        var offset: u32 = 0;
        var pages: u32 = 0;
        while (pages < GREP_PAGES_MAX) : (pages += 1) {
            try stop.check();
            const wanted: u32 = limit - @as(u32, @intCast(hits.items.len));
            const result = multi_fn(
                index.handle,
                joined.ptr,
                if (constraint_c) |c| c.ptr else null,
                0,
                options.per_file,
                options.smart_case,
                offset,
                wanted,
                stop.left_ms(GREP_PAGE_MS),
                true,
                options.before,
                options.after,
                @backingInt(options.classify),
            ) orelse return error.Failed;
            defer api.free_result(result);
            if (!result.success) return error.Failed;
            const page: *GrepResult = @ptrCast(
                @alignCast(result.handle orelse return error.Failed),
            );
            defer api.free_grep_result(page);
            const taken = @min(page.count, wanted);
            if (taken > 0) {
                const items = page.items orelse return error.Failed;
                try hits.ensureUnusedCapacity(arena, taken);
                for (items[0..taken]) |match| hits.appendAssumeCapacity(try hit_of(arena, match));
            }
            total += page.total_matched;
            if (page.regex_fallback_error) |why| {
                if (regex_error == null) regex_error = try arena.dupe(u8, std.mem.span(why));
            }
            offset = page.next_offset;
            if (page.count > taken) break;
            if (offset == 0) {
                complete = true;
                break;
            }
            if (hits.items.len >= limit) break;
        }
        try stop.check();
        return .{
            .hits = hits.items,
            .total = @max(total, hits.items.len),
            .complete = complete,
            .regex_error = regex_error,
        };
    }

    /// Frecency-ranked fuzzy file search via optional `fff_search`.
    /// Returns `error.Unsupported` when the loaded library lacks `fff_search`.
    pub fn search_files(
        index: Index,
        api: *const Api,
        arena: Allocator,
        query: []const u8,
        limit: u32,
    ) AiCallError!FileSearch {
        const search_fn = api.search orelse return error.Unsupported;
        assert(limit >= 1 and limit <= RESULTS_MAX);
        if (has_nul(query)) return error.Failed;
        const text = try arena.dupeSentinel(u8, query, 0);
        const result = search_fn(
            index.handle,
            text.ptr,
            null,
            0,
            0,
            limit,
            0,
            0,
        ) orelse return error.Failed;
        defer api.free_result(result);
        if (!result.success) return error.Failed;
        const found: *SearchResult = @ptrCast(@alignCast(result.handle orelse return error.Failed));
        defer api.free_search_result(found);
        const count = @min(found.count, limit);
        const files = try arena.alloc(FileHit, count);
        if (count > 0) {
            const items = found.items orelse return error.Failed;
            for (items[0..count], files) |item, *out| {
                out.* = .{
                    .relative_path = try owned(arena, item.relative_path),
                    .size = item.size,
                    .modified = item.modified,
                    .total_frecency = item.total_frecency,
                    .access_frecency = item.access_frecency,
                    .modification_frecency = item.modification_frecency,
                    .git_status = try owned(arena, item.git_status),
                    .is_binary = item.is_binary,
                };
            }
        }
        return .{
            .files = files,
            .total_matched = @max(found.total_matched, count),
            .total_files = found.total_files,
        };
    }

    /// The indexed files that `pattern` matches (`*` also crosses `/`), at most `limit`.
    pub fn glob(
        index: Index,
        api: *const Api,
        arena: Allocator,
        pattern: []const u8,
        limit: u32,
    ) CallError!Glob {
        assert(limit >= 1 and limit <= RESULTS_MAX);
        if (has_nul(pattern)) return error.Failed;
        const text = try arena.dupeSentinel(u8, pattern, 0);
        const result = api.glob(
            index.handle,
            text.ptr,
            null,
            0,
            0,
            limit,
        ) orelse return error.Failed;
        defer api.free_result(result);
        if (!result.success) return error.Failed;
        const found: *SearchResult = @ptrCast(@alignCast(result.handle orelse return error.Failed));
        defer api.free_search_result(found);
        const count = @min(found.count, limit);
        const files = try arena.alloc(IndexedFile, count);
        if (count > 0) {
            const items = found.items orelse return error.Failed;
            for (items[0..count], files) |item, *file| {
                file.* = .{
                    .path = try owned(arena, item.relative_path),
                    .binary = item.is_binary,
                };
            }
        }
        return .{ .files = files, .total = @max(found.total_matched, count) };
    }

    /// The best `limit` files and folders for `query`, best first.
    pub fn search(
        index: Index,
        api: *const Api,
        arena: Allocator,
        query: []const u8,
        limit: u32,
    ) CallError![]const Entry {
        assert(limit >= 1 and limit <= RESULTS_MAX);
        if (has_nul(query)) return error.Failed;
        const text = try arena.dupeSentinel(u8, query, 0);
        const result = api.search_mixed(
            index.handle,
            text.ptr,
            "",
            0,
            0,
            limit,
            0,
            0,
        ) orelse return error.Failed;
        defer api.free_result(result);
        if (!result.success) return error.Failed;
        const handle = result.handle orelse return error.Failed;
        defer api.free_mixed_search_result(handle);
        const head: *const MixedResult = @ptrCast(@alignCast(handle));
        const count = @min(head.count, limit);
        var entries: std.ArrayList(Entry) = try .initCapacity(arena, count);
        for (0..count) |position| {
            const item = api.mixed_search_result_get_item(
                handle,
                @intCast(position),
            ) orelse continue;
            const path = std.mem.span(item.relative_path orelse continue);
            const folder = item.kind == 1;
            const shown = if (folder and !std.mem.endsWith(u8, path, "/"))
                try std.mem.concat(arena, u8, &.{ path, "/" })
            else
                try arena.dupe(u8, path);
            entries.appendAssumeCapacity(.{ .path = shown, .folder = folder });
        }
        return entries.items;
    }
};

fn owned(arena: Allocator, text: ?[*:0]const u8) error{OutOfMemory}![]const u8 {
    return arena.dupe(u8, std.mem.span(text orelse return ""));
}

fn has_nul(text: []const u8) bool {
    return std.mem.findScalar(u8, text, 0) != null;
}

fn join_patterns_sentinel(
    arena: Allocator,
    patterns: []const []const u8,
) CallError!?[:0]const u8 {
    var total_len: usize = 0;
    var count: usize = 0;
    for (patterns) |pat| {
        if (pat.len == 0) continue;
        if (has_nul(pat) or std.mem.findScalar(u8, pat, '\n') != null) return error.Failed;
        if (count > 0) total_len += 1;
        total_len += pat.len;
        count += 1;
    }
    if (count == 0) return null;
    const buf = try arena.allocSentinel(u8, total_len, 0);
    var pos: usize = 0;
    var written: usize = 0;
    for (patterns) |pat| {
        if (pat.len == 0) continue;
        if (written > 0) {
            buf[pos] = '\n';
            pos += 1;
        }
        @memcpy(buf[pos .. pos + pat.len], pat);
        pos += pat.len;
        written += 1;
    }
    return buf;
}

fn hit_of(arena: Allocator, match: GrepMatch) error{OutOfMemory}!Hit {
    return .{
        .path = try owned(arena, match.relative_path),
        .line = @intCast(@min(match.line_number, std.math.maxInt(u32))),
        .column = match.column,
        .text = try owned(arena, match.line_content),
        .is_definition = match.is_definition,
        .total_frecency = match.total_frecency,
        .fuzzy_score = match.fuzzy_score,
        .has_fuzzy = match.has_fuzzy,
    };
}

// Tests ----------------------------------------------------------------------------------------

const testing = std.testing;

// reference: src/harness/fff_search.odin:151-153
test "search receiver: a cancel during the final fff page discards that page" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    var flag: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .pages = 1, .per_page = 1, .stop_flag = &flag };
    const index: Index = .{ .handle = &fake };
    try testing.expectError(error.Canceled, index.grep(
        &Fake.API,
        memory.allocator(),
        "word",
        .plain,
        10,
        0,
        .{ .io = testing.io, .flag = &flag },
    ));
    try testing.expectEqual(1, fake.calls);
}

test "fff: a missing file, a file that is not a library and a library without fff's functions do not load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const missing = try std.fs.path.join(arena, &.{ root, LIBRARY_NAME });
    try testing.expectError(error.LibraryOpen, Library.open(arena, missing));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = LIBRARY_NAME, .data = "not a library" });
    try testing.expectError(error.LibraryOpen, Library.open(arena, missing));
    try testing.expectEqual(null, try load_first(arena, testing.io, .{ .override = missing }));
    // A real library of the system that is not fff.
    const system: ?[]const u8 = switch (builtin.os.tag) {
        .macos => "/usr/lib/libSystem.B.dylib",
        .linux => "libc.so.6",
        .windows => "kernel32.dll",
        else => null,
    };
    if (system) |path| try testing.expectError(error.SymbolMissing, Library.open(arena, path));
}

test "fff: a library whose index does not open fails cleanly and the next candidate is tried" {
    if (test_options.fake_fff.len == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var library = try Library.open(arena, test_options.fake_fff);
    defer library.close();
    try testing.expectError(error.Failed, Index.open(&library.api, arena, "/", .{}));
    // A broken installed version: the bundled library beside the program is the next one.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    try tmp.dir.createDirPath(testing.io, "fff/9.9.9");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fff/current", .data = "9.9.9\n" });
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "fff/9.9.9/" ++ LIBRARY_NAME, .data = "broken" },
    );
    const installed = try std.fs.path.join(arena, &.{ root, "fff" });
    // The fixture is not named LIBRARY_NAME: copy it there.
    try tmp.dir.createDirPath(testing.io, "bin");
    try Io.Dir.copyFile(
        Io.Dir.cwd(),
        test_options.fake_fff,
        tmp.dir,
        "bin/" ++ LIBRARY_NAME,
        testing.io,
        .{},
    );
    var loaded = (try load_first(arena, testing.io, .{
        .installed = installed,
        .program = try std.fs.path.join(arena, &.{ root, "bin" }),
    })) orelse return error.TestExpectedLoad;
    defer loaded.library.close();
    try testing.expect(
        std.mem.endsWith(u8, loaded.path, "bin" ++ std.fs.path.sep_str ++ LIBRARY_NAME),
    );
}

test "fff: candidates: an override alone, else the installed version, then the bundled one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const installed = try std.fs.path.join(arena, &.{ root, "fff" });
    const program = try std.fs.path.join(arena, &.{ root, "bin" });
    const only = try candidates(
        arena,
        testing.io,
        .{ .override = "/x/lib", .installed = installed, .program = program },
    );
    try testing.expectEqual(1, only.len);
    try testing.expectEqualStrings("/x/lib", only[0]);
    // No current file: only the bundled library.
    const bundled = try candidates(
        arena,
        testing.io,
        .{ .installed = installed, .program = program },
    );
    try testing.expectEqual(1, bundled.len);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ program, LIBRARY_NAME }),
        bundled[0],
    );
    try tmp.dir.createDirPath(testing.io, "fff");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fff/current", .data = "0.12.0\n0.11.0\n" });
    const both = try candidates(arena, testing.io, .{ .installed = installed, .program = program });
    try testing.expectEqual(2, both.len);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ installed, "0.12.0", LIBRARY_NAME }),
        both[0],
    );
    // A version name that is not one path part is ignored.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fff/current", .data = "../evil\n" });
    try testing.expectEqual(
        1,
        (try candidates(arena, testing.io, .{ .installed = installed, .program = program })).len,
    );
    // Neither loads here: the search falls back.
    try testing.expectEqual(
        null,
        try load_first(arena, testing.io, .{ .installed = installed, .program = program }),
    );
}

/// A fake library: each grep page gives `per_page` matches of one file and costs `page_ms`.
const Fake = struct {
    pages: u32,
    per_page: u32,
    page_ms: u64 = 0,
    calls: u32 = 0,
    budget_ms: u64 = 0,
    last_mode: u8 = 0,
    last_classify: u8 = 0,
    last_smart_case: bool = false,
    last_multi_patterns: []const u8 = "",
    last_multi_constraints: []const u8 = "",
    fail: bool = false,
    stop_flag: ?*std.atomic.Value(bool) = null,
    result: FfiResult = undefined,
    page: GrepResult = undefined,
    matches: [8]GrepMatch = undefined,
    search_result: SearchResult = undefined,
    file_items: [4]FileItem = undefined,

    const API: Api = .{
        .create_instance_with = create_instance_with,
        .destroy = destroy,
        .wait_for_scan = wait_for_scan,
        .scan_files = scan_files,
        .search_mixed = search_mixed,
        .mixed_search_result_get_item = mixed_item,
        .free_mixed_search_result = free_mixed,
        .free_result = free_result,
        .live_grep_ex = live_grep_ex,
        .free_grep_result = free_grep,
        .glob = glob_files,
        .free_search_result = free_search,
    };

    const API_WITH_AI: Api = .{
        .create_instance_with = create_instance_with,
        .destroy = destroy,
        .wait_for_scan = wait_for_scan,
        .scan_files = scan_files,
        .search_mixed = search_mixed,
        .mixed_search_result_get_item = mixed_item,
        .free_mixed_search_result = free_mixed,
        .free_result = free_result,
        .live_grep_ex = live_grep_ex,
        .free_grep_result = free_grep,
        .glob = glob_files,
        .free_search_result = free_search,
        .search = search_files_c,
        .multi_grep_ex = multi_grep_ex_c,
    };

    fn create_instance_with(_: *const CreateOptions) callconv(.c) ?*FfiResult {
        return null;
    }
    fn destroy(_: *anyopaque) callconv(.c) void {}
    fn wait_for_scan(_: *anyopaque, _: u64) callconv(.c) ?*FfiResult {
        return null;
    }
    fn scan_files(_: *anyopaque) callconv(.c) ?*FfiResult {
        return null;
    }
    fn search_mixed(
        _: *anyopaque,
        _: [*:0]const u8,
        _: [*:0]const u8,
        _: u32,
        _: u32,
        _: u32,
        _: i32,
        _: u32,
    ) callconv(.c) ?*FfiResult {
        return null;
    }
    fn mixed_item(_: *anyopaque, _: u32) callconv(.c) ?*const MixedItem {
        return null;
    }
    fn free_mixed(_: *anyopaque) callconv(.c) void {}
    fn free_result(_: *FfiResult) callconv(.c) void {}
    fn free_grep(_: *GrepResult) callconv(.c) void {}
    fn glob_files(
        _: *anyopaque,
        _: [*:0]const u8,
        _: ?[*:0]const u8,
        _: u32,
        _: u32,
        _: u32,
    ) callconv(.c) ?*FfiResult {
        return null;
    }
    fn free_search(_: *SearchResult) callconv(.c) void {}

    fn live_grep_ex(
        handle: *anyopaque,
        _: [*:0]const u8,
        mode: u8,
        _: u64,
        _: u32,
        smart_case: bool,
        offset: u32,
        page_limit: u32,
        budget_ms: u64,
        _: bool,
        _: u32,
        _: u32,
        classify: u8,
    ) callconv(.c) ?*FfiResult {
        const fake: *Fake = @ptrCast(@alignCast(handle));
        fake.calls += 1;
        fake.budget_ms = budget_ms;
        fake.last_mode = mode;
        fake.last_classify = classify;
        fake.last_smart_case = smart_case;
        if (fake.page_ms > 0) testing.io.sleep(
            .fromMilliseconds(@intCast(fake.page_ms)),
            .awake,
        ) catch return null;
        if (fake.stop_flag) |flag| flag.store(true, .release);
        const count = @min(fake.per_page, fake.matches.len);
        for (fake.matches[0..count], 0..) |*match, position| {
            match.* = std.mem.zeroes(GrepMatch);
            match.relative_path = "src/a.txt";
            match.line_content = "word";
            match.line_number = offset * 100 + position + 1;
            match.total_frecency = 42 - @as(i64, @intCast(position));
            match.is_definition = classify != 0 and position == 0;
            match.has_fuzzy = mode == @backingInt(GrepMode.fuzzy);
            match.fuzzy_score = if (match.has_fuzzy) 95 - @as(u16, @intCast(position)) else 0;
        }
        _ = page_limit;
        const next = offset + 1;
        fake.page = .{
            .items = &fake.matches,
            .count = count,
            .total_matched = count,
            .files_searched = 1,
            .total_files = fake.pages,
            .filtered_files = 0,
            .next_offset = if (next >= fake.pages) 0 else next,
            .regex_fallback_error = null,
        };
        fake.result = .{
            .success = !fake.fail,
            .error_text = null,
            .handle = &fake.page,
            .int_value = 0,
        };
        return &fake.result;
    }

    fn search_files_c(
        handle: *anyopaque,
        _: [*:0]const u8,
        _: ?[*:0]const u8,
        _: u32,
        _: u32,
        page_size: u32,
        _: i32,
        _: u32,
    ) callconv(.c) ?*FfiResult {
        const fake: *Fake = @ptrCast(@alignCast(handle));
        fake.calls += 1;
        const count = @min(@min(fake.per_page, fake.file_items.len), page_size);
        for (fake.file_items[0..count], 0..) |*item, i| {
            item.* = std.mem.zeroes(FileItem);
            item.relative_path = if (i == 0) "src/hot.zig" else "src/cold.zig";
            item.file_name = if (i == 0) "hot.zig" else "cold.zig";
            item.git_status = if (i == 0) "M" else "";
            item.size = 1024 + i * 256;
            item.modified = 1_700_000_000 + i;
            item.access_frecency = 30 - @as(i64, @intCast(i * 10));
            item.modification_frecency = 20 - @as(i64, @intCast(i * 5));
            item.total_frecency = 50 - @as(i64, @intCast(i * 15));
            item.is_binary = false;
        }
        fake.search_result = .{
            .items = &fake.file_items,
            .count = count,
            .total_matched = count,
            .total_files = count,
            .scores = null,
            .location = .{ .tag = 0, .line = 0, .column = 0, .end_line = 0, .end_column = 0 },
        };
        fake.result = .{
            .success = !fake.fail,
            .error_text = null,
            .handle = &fake.search_result,
            .int_value = 0,
        };
        return &fake.result;
    }

    fn multi_grep_ex_c(
        handle: *anyopaque,
        patterns: [*:0]const u8,
        constraints: ?[*:0]const u8,
        _: u64,
        _: u32,
        smart_case: bool,
        offset: u32,
        page_limit: u32,
        budget_ms: u64,
        _: bool,
        _: u32,
        _: u32,
        classify: u8,
    ) callconv(.c) ?*FfiResult {
        const fake: *Fake = @ptrCast(@alignCast(handle));
        fake.last_multi_patterns = std.mem.span(patterns);
        fake.last_multi_constraints = if (constraints) |c| std.mem.span(c) else "";
        return live_grep_ex(
            handle,
            patterns,
            0,
            0,
            0,
            smart_case,
            offset,
            page_limit,
            budget_ms,
            true,
            0,
            0,
            classify,
        );
    }
};

test "fff: ai_mode defaults true and falls back cleanly to ai_mode=false on rejection" {
    const State = struct {
        var saw_true: u32 = 0;
        var saw_false: u32 = 0;
        var reject_ai: bool = true;
        var dummy_handle: u8 = 7;
        var res_fail: FfiResult = .{
            .success = false,
            .error_text = "no ai",
            .handle = null,
            .int_value = 0,
        };
        var res_ok: FfiResult = .{
            .success = true,
            .error_text = null,
            .handle = &dummy_handle,
            .int_value = 0,
        };

        fn create(opts: *const CreateOptions) callconv(.c) ?*FfiResult {
            if (opts.ai_mode) {
                saw_true += 1;
                if (reject_ai) return &res_fail;
                return &res_ok;
            }
            saw_false += 1;
            return &res_ok;
        }
    };
    State.saw_true = 0;
    State.saw_false = 0;
    State.reject_ai = true;

    var api = Fake.API;
    api.create_instance_with = State.create;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Default IndexOptions has ai_mode = true; rejection retries once with ai_mode = false.
    var idx = try Index.open(&api, arena, "/tmp/demo", .{});
    defer idx.close(&api);
    try testing.expectEqual(@as(u32, 1), State.saw_true);
    try testing.expectEqual(@as(u32, 1), State.saw_false);

    // When ai_mode = true succeeds, no fallback call happens.
    State.saw_true = 0;
    State.saw_false = 0;
    State.reject_ai = false;
    var idx2 = try Index.open(&api, arena, "/tmp/demo", .{});
    defer idx2.close(&api);
    try testing.expectEqual(@as(u32, 1), State.saw_true);
    try testing.expectEqual(@as(u32, 0), State.saw_false);
}

test "fff: optional 0.11.0 AI symbols degrade and populate metadata" {
    if (test_options.fake_fff.len == 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open_stop: Stop = .{ .io = testing.io };

    // fake_fff lacks fff_search and fff_multi_grep_ex: Library.open still succeeds.
    var fake_lib = try Library.open(arena, test_options.fake_fff);
    defer fake_lib.close();
    try testing.expect(fake_lib.api.search == null);
    try testing.expect(fake_lib.api.multi_grep_ex == null);

    var fake: Fake = .{ .pages = 1, .per_page = 2 };
    const idx: Index = .{ .handle = &fake };
    // Missing optional symbols return error.Unsupported cleanly.
    try testing.expectError(error.Unsupported, idx.search_files(&Fake.API, arena, "hot", 10));
    try testing.expectError(
        error.Unsupported,
        idx.multi_grep(&Fake.API, arena, &.{ "alpha", "beta" }, null, .{ .limit = 10 }, open_stop),
    );

    // grep_ex with classify + fuzzy populates definition, frecency, and fuzzy score fields.
    const fuzzy = try idx.grep_ex(&Fake.API_WITH_AI, arena, "wrod", .{
        .mode = .fuzzy,
        .limit = 10,
        .smart_case = true,
        .classify = .classify,
    }, open_stop);
    try testing.expectEqual(@backingInt(GrepMode.fuzzy), fake.last_mode);
    try testing.expectEqual(@backingInt(ClassifyMode.classify), fake.last_classify);
    try testing.expect(fake.last_smart_case);
    try testing.expectEqual(@as(usize, 2), fuzzy.hits.len);
    try testing.expect(fuzzy.hits[0].is_definition);
    try testing.expect(!fuzzy.hits[1].is_definition);
    try testing.expectEqual(@as(i64, 42), fuzzy.hits[0].total_frecency);
    try testing.expect(fuzzy.hits[0].has_fuzzy);
    try testing.expectEqual(@as(u16, 95), fuzzy.hits[0].fuzzy_score);

    // search_files copies frecency, size, modified, git_status, and is_binary.
    const files = try idx.search_files(&Fake.API_WITH_AI, arena, "hot", 10);
    try testing.expectEqual(@as(usize, 2), files.files.len);
    try testing.expectEqualStrings("src/hot.zig", files.files[0].relative_path);
    try testing.expectEqual(@as(i64, 50), files.files[0].total_frecency);
    try testing.expectEqual(@as(i64, 30), files.files[0].access_frecency);
    try testing.expectEqual(@as(i64, 20), files.files[0].modification_frecency);
    try testing.expectEqualStrings("M", files.files[0].git_status);
    try testing.expect(!files.files[0].is_binary);

    // multi_grep joins patterns with newline and forwards constraints + classify.
    const multi = try idx.multi_grep(
        &Fake.API_WITH_AI,
        arena,
        &.{ "alpha", "", "beta" },
        "src/ *.zig",
        .{ .limit = 10, .classify = .definition_only, .smart_case = true },
        open_stop,
    );
    try testing.expectEqualStrings("alpha\nbeta", fake.last_multi_patterns);
    try testing.expectEqualStrings("src/ *.zig", fake.last_multi_constraints);
    try testing.expectEqual(@backingInt(ClassifyMode.definition_only), fake.last_classify);
    try testing.expectEqual(@as(usize, 2), multi.hits.len);
}

test "fff: grep reads every page; the limit, a failure, a cancel and the deadline end it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open: Stop = .{ .io = testing.io };
    var fake: Fake = .{ .pages = 3, .per_page = 2 };
    const index: Index = .{ .handle = &fake };
    const all = try index.grep(&Fake.API, arena, "word", .plain, 100, 0, open);
    try testing.expect(all.complete);
    try testing.expectEqual(6, all.hits.len);
    try testing.expectEqual(3, fake.calls);
    try testing.expectEqualStrings("src/a.txt", all.hits[5].path);
    try testing.expectEqual(202, all.hits[5].line);
    try testing.expectEqual(GREP_PAGE_MS, fake.budget_ms);
    // The limit inside a page: cut, not complete.
    fake.calls = 0;
    const cut = try index.grep(&Fake.API, arena, "word", .plain, 3, 0, open);
    try testing.expect(!cut.complete);
    try testing.expectEqual(3, cut.hits.len);
    try testing.expectEqual(2, fake.calls);
    fake.fail = true;
    try testing.expectError(
        error.Failed,
        index.grep(&Fake.API, arena, "word", .plain, 100, 0, open),
    );
    fake.fail = false;
    // A cancel set while a page runs ends the grep before the next page.
    var flag: std.atomic.Value(bool) = .init(false);
    fake.stop_flag = &flag;
    fake.calls = 0;
    try testing.expectError(
        error.Canceled,
        index.grep(&Fake.API, arena, "word", .plain, 100, 0, .{ .io = testing.io, .flag = &flag }),
    );
    try testing.expectEqual(1, fake.calls);
    fake.stop_flag = null;
    // The deadline: each page gets at most the time left, and the grep ends after it.
    var slow: Fake = .{ .pages = 1000, .per_page = 0, .page_ms = 20 };
    const slow_index: Index = .{ .handle = &slow };
    const start = Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectError(
        error.Timeout,
        slow_index.grep(
            &Fake.API,
            arena,
            "word",
            .plain,
            100,
            0,
            Stop.after_ms(testing.io, null, 60),
        ),
    );
    const took = start.untilNow(testing.io).raw.toMilliseconds();
    try testing.expect(took < 500);
    try testing.expect(slow.calls < 10);
    try testing.expect(slow.budget_ms <= 60);
}

/// The real library from YMIR_FFF_LIB; null (the test skips) when it is not set.
fn real_library(arena: Allocator) !?Library {
    const path = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    return try Library.open(arena, path);
}

test "fff: the real library indexes a folder, greps a word, globs and ranks paths (YMIR_FFF_LIB)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // skip: missing YMIR_FFF_LIB shared library.
    var library = try real_library(arena) orelse return error.SkipZigTest;
    defer library.close();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "docs");
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = "src/trigger.zig",
            .data = "pub fn start_engine() void {}\n" ++
                "const a = 1;\nymir probe word here\nprobe word again\n",
        },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = "src/engine.rs",
            .data = "pub fn start_engine() {}\nfn call() { start_engine(); }\n",
        },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "docs/other.md", .data = "nothing\n" });
    var index = try Index.open(&library.api, arena, root, .{ .content = true, .ai_mode = true });
    defer index.close(&library.api);
    try index.wait_scan(&library.api, Stop.after_ms(testing.io, null, 20_000));
    const api = &library.api;
    try testing.expect(api.search != null);
    try testing.expect(api.multi_grep_ex != null);
    const found = try index.grep(api, arena, "probe word", .plain, 10, 0, .{ .io = testing.io });
    try testing.expect(found.complete);
    try testing.expectEqual(2, found.hits.len);
    try testing.expectEqualStrings("src/trigger.zig", found.hits[0].path);
    try testing.expectEqual(3, found.hits[0].line);
    try testing.expectEqual(5, found.hits[0].column);
    try testing.expectEqualStrings("ymir probe word here", found.hits[0].text);
    // One hit a file: the files that hold a match.
    const per_file = try index.grep(api, arena, "probe word", .plain, 10, 1, .{ .io = testing.io });
    try testing.expectEqual(1, per_file.hits.len);
    const none = try index.grep(api, arena, "absentword", .plain, 10, 0, .{ .io = testing.io });
    try testing.expect(none.complete);
    try testing.expectEqual(0, none.hits.len);
    // 0.11.0 AI features: classify definitions, fuzzy grep, multi_grep, and search_files.
    const classified = try index.grep_ex(api, arena, "start_engine", .{
        .mode = .plain,
        .limit = 10,
        .classify = .classify,
    }, .{ .io = testing.io });
    try testing.expect(classified.hits.len >= 2);
    const fuzzy = try index.grep_ex(api, arena, "start_engne", .{
        .mode = .fuzzy,
        .limit = 10,
        .classify = .classify,
    }, .{ .io = testing.io });
    try testing.expect(fuzzy.hits.len >= 1);
    const multi = try index.multi_grep(
        api,
        arena,
        &.{ "start_engine", "nothing" },
        null,
        .{ .limit = 10, .classify = .classify },
        .{ .io = testing.io },
    );
    try testing.expect(multi.hits.len >= 2);
    const file_hits = try index.search_files(api, arena, "trigger", 8);
    try testing.expect(file_hits.files.len >= 1);
    try testing.expectEqualStrings("src/trigger.zig", file_hits.files[0].relative_path);
    try testing.expect(file_hits.files[0].size > 0);
    const zig_files = try index.glob(api, arena, "**/*.zig", 10);
    try testing.expectEqual(1, zig_files.files.len);
    try testing.expectEqualStrings("src/trigger.zig", zig_files.files[0].path);
    const ranked = try index.search(api, arena, "trigger", 8);
    var seen = false;
    for (ranked) |entry| {
        if (std.mem.eql(u8, entry.path, "src/trigger.zig") and !entry.folder) seen = true;
    }
    try testing.expect(seen);
}

test "fff: rejects embedded NUL bytes and embedded newlines in multi_grep patterns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open_stop: Stop = .{ .io = testing.io };

    var fake: Fake = .{ .pages = 1, .per_page = 1 };
    const idx: Index = .{ .handle = &fake };

    try testing.expectError(
        error.Failed,
        idx.grep_ex(&Fake.API_WITH_AI, arena, "bad\x00query", .{}, open_stop),
    );
    try testing.expectError(
        error.Failed,
        idx.search_files(&Fake.API_WITH_AI, arena, "bad\x00query", 10),
    );
    try testing.expectError(
        error.Failed,
        idx.glob(&Fake.API_WITH_AI, arena, "bad\x00glob", 10),
    );
    try testing.expectError(
        error.Failed,
        idx.search(&Fake.API_WITH_AI, arena, "bad\x00search", 10),
    );
    try testing.expectError(
        error.Failed,
        idx.multi_grep(&Fake.API_WITH_AI, arena, &.{ "ok", "bad\x00pat" }, null, .{}, open_stop),
    );
    try testing.expectError(
        error.Failed,
        idx.multi_grep(&Fake.API_WITH_AI, arena, &.{"line1\nline2"}, null, .{}, open_stop),
    );
    try testing.expectError(
        error.Failed,
        idx.multi_grep(&Fake.API_WITH_AI, arena, &.{"ok"}, "src/\x00extra", .{}, open_stop),
    );
}
