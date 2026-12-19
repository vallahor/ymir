//! The file search behind grep and find: which files a search reads. fff answers first, then
//! rg, then the server's own walk (harness/files.zig); the `search` setting can start the order
//! at rg or at the walk. A backend that cannot answer (missing, broken, a request it cannot
//! take, a failure) gives way to the next one. A cancel or the deadline ends the search on every
//! backend: it is an error, never a fallback.
//!
//! A backend only picks files: for grep a superset of the files with a matching line, for find
//! every file. The caller reads them and matches each line itself, so every backend gives the
//! same lines for the same files. rg and the walk follow `.rgignore`, `.ignore`, `.gitignore`
//! and `.git/info/exclude` (search/ignore.zig for the walk); fff's answer counts only when its
//! index holds the walk's files (harness/files.zig), so they pick the same files.

const Searcher = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fff = @import("fff.zig");
const Stop = @import("stop.zig");
const find_program = @import("../platform/paths.zig").find_program;
const ignore_module = @import("ignore.zig");

gpa: Allocator,
io: Io,
/// The project folder: absolute, without a trailing separator. Borrowed.
root: []const u8,
/// Set from another thread when the settings change.
order: std.atomic.Value(Order) = .init(.builtin),
environment_order: ?Order = null,
/// The strings of `configure`.
setup_arena: std.heap.ArenaAllocator,
rg: ?[]const u8 = null,
places: fff.Places = .{},
mutex: Io.Mutex = .init,
fff_state: FffState = .untried,
/// A tool may have changed files since the last fff search: the next one rescans first.
changed: std.atomic.Value(bool) = .init(false),
/// The rescans of fff's index so far: a coverage verdict from before the last one is stale.
/// Guarded by `mutex`, as `covers` and `cover_next` are.
rescans: u32 = 0,
/// The kept verdicts of fff's coverage of a grep (`cover_get`, `cover_put`).
covers: [COVERS_MAX]Cover = @splat(.{}),
/// The entry the next new folder takes when none is free.
cover_next: u8 = 0,
/// The kept verdict of fff's coverage of the `@` file finder on `root`.
finder_cover: FinderCover = .{},

// The reference uses this word for the builtin setting and the reported backend.
pub const ENV_WALK = "odin";

pub const Backend = enum(u8) { fff, rg, builtin };

/// The `search` setting: the first backend; each one falls back to the ones after it.
pub const Order = enum(u8) {
    fff,
    rg,
    builtin,

    pub fn backends(order: Order) []const Backend {
        return switch (order) {
            .fff => &.{ .fff, .rg, .builtin },
            .rg => &.{ .rg, .fff, .builtin },
            .builtin => &.{ .builtin, .fff, .rg },
        };
    }
};

pub const Query = union(enum) {
    /// The files that may hold a line that matches.
    grep: Grep,
    /// Every visible file (grep and find tools).
    list,
    /// Every file for the `@` file finder, including hidden files and dot-folders
    /// (except `.git` and `.ymir/local`).
    finder,

    pub const Grep = struct { pattern: []const u8, literal: bool, ignore_case: bool };
};

pub const Found = struct {
    /// Relative to the search folder, with `/` separators, in no set order.
    paths: []const []const u8,
    /// More files than the limit: `paths` holds some of them.
    truncated: bool,
    backend: Backend,
};

pub const Error = Allocator.Error || Stop.Error;

/// The program name of rg.
const RG_NAME = if (builtin.os.tag == .windows) "rg.exe" else "rg";
/// The most bytes of rg's file list; more ends the search, cut.
const RG_OUTPUT_BYTES_MAX: usize = 64 << 20;
/// rg's output is waited for in slices of this length; the stop is checked between them.
const RG_READ_MS: u64 = 50;
/// The most reads of rg's output: the deadline or the output limit normally ends it first.
const RG_READS_MAX: u32 = 1_000_000;
/// The most arguments of one rg call.
const RG_ARGS_MAX = 32;
/// Confine each batch of explicit paths to the process argument budget.
const RG_ARGV_BYTES_MAX = 128 << 10;
/// The most folders between the root and a scoped rg search; a deeper scope goes to the walk.
const RG_SCOPE_DEPTH_MAX = 256;
/// The most search folders whose fff coverage verdict is kept.
const COVERS_MAX = 8;
/// How long a coverage verdict holds when no rescan comes: a file that changes outside the
/// tools (an editor, a checkout) reaches the verdict at the next check.
pub const COVER_MS_MAX: u64 = 10_000;

pub const Setup = struct {
    order: Order = .fff,
    environment_order: ?[]const u8 = null,
    /// rg: a path, or a name looked for in `path_env`.
    rg: []const u8 = RG_NAME,
    path_env: []const u8 = "",
    fff: fff.Places = .{},
};

const FffState = union(enum) {
    untried,
    /// No library loads, or its index did not open: fff is skipped.
    absent,
    open: Open,
};

const Open = struct { library: fff.Library, index: fff.Index, scanned: bool };

const Cover = struct {
    /// The search folder, owned by `gpa`; empty: a free entry.
    start: []u8 = &.{},
    /// `rescans` when the check started.
    rescans: u32 = 0,
    /// On the awake clock: the verdict is stale after it.
    expires: Io.Clock.Timestamp = undefined,
    covered: bool = false,
};

const FinderCover = struct {
    valid: bool = false,
    rescans: u32 = 0,
    expires: Io.Clock.Timestamp = undefined,
    covered: bool = false,
};

/// What `cover_get` knows of a folder: a kept verdict, or the rescan count that a new
/// check gives to `cover_put`.
pub const CoverLookup = union(enum) { kept: bool, check: u32 };

/// A searcher that uses the walk alone until `configure`.
pub fn init(gpa: Allocator, io: Io, root: []const u8) Searcher {
    assert(root.len > 0);
    return .{ .gpa = gpa, .io = io, .root = root, .setup_arena = .init(gpa) };
}

pub fn deinit(searcher: *Searcher) void {
    switch (searcher.fff_state) {
        .open => |*open| {
            open.index.close(&open.library.api);
            open.library.close();
        },
        .untried, .absent => {},
    }
    for (searcher.covers) |cover| searcher.gpa.free(cover.start);
    searcher.setup_arena.deinit();
    searcher.* = undefined;
}

/// Once, before the first search: finds rg and keeps where fff is looked for.
pub fn configure(searcher: *Searcher, setup: Setup) Allocator.Error!void {
    assert(searcher.fff_state == .untried);
    assert(searcher.rg == null);
    const arena = searcher.setup_arena.allocator();
    if (setup.rg.len > 0) searcher.rg = try find_program(
        arena,
        searcher.io,
        setup.path_env,
        setup.rg,
    );
    // rg runs in the search folder: a relative path must not depend on the server's folder.
    if (searcher.rg) |path| searcher.rg = Io.Dir.cwd().realPathFileAlloc(
        searcher.io,
        path,
        arena,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    searcher.places = .{
        .override = if (setup.fff.override) |path| try arena.dupe(u8, path) else null,
        .installed = if (setup.fff.installed) |path| try arena.dupe(u8, path) else null,
        .program = if (setup.fff.program) |path| try arena.dupe(u8, path) else null,
    };
    // An explicit process setting takes precedence over a live settings reload.
    const orders = std.StaticStringMap(Order).initComptime(.{
        .{ "fff", .fff }, .{ "rg", .rg }, .{ ENV_WALK, .builtin }, .{ "builtin", .builtin },
    });
    if (setup.environment_order) |value| searcher.environment_order = orders.get(value);
    searcher.set_order(setup.order);
}

pub fn set_order(searcher: *Searcher, order: Order) void {
    searcher.order.store(searcher.environment_order orelse order, .release);
}

/// A tool wrote files (write, edit, a shell): fff rescans before its next search.
pub fn note_change(searcher: *Searcher) void {
    searcher.changed.store(true, .release);
}

/// True when the fff index is already open, scanned, and clean (a query needs no scan wait).
pub fn fff_ready(searcher: *Searcher) bool {
    if (searcher.order.load(.acquire) != .fff) return false;
    if (searcher.changed.load(.acquire)) return false;
    searcher.mutex.lockUncancelable(searcher.io);
    defer searcher.mutex.unlock(searcher.io);
    return switch (searcher.fff_state) {
        .open => |open| open.scanned,
        .untried, .absent => false,
    };
}

/// The files under `start` (an absolute folder) that `query` reads, at most `files_max`;
/// null: the walk answers.
pub fn files(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: Query,
    files_max: u32,
    stop: Stop,
) Error!?Found {
    return searcher.files_from(arena, start, query, files_max, stop, true);
}

/// `files` from the backends after fff: fff's answer did not cover the search.
pub fn files_after_fff(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: Query,
    files_max: u32,
    stop: Stop,
) Error!?Found {
    return searcher.files_from(arena, start, query, files_max, stop, false);
}

fn files_from(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: Query,
    files_max: u32,
    stop: Stop,
    with_fff: bool,
) Error!?Found {
    assert(files_max >= 1 and files_max <= fff.RESULTS_MAX);
    try stop.check();
    for (searcher.order.load(.acquire).backends()) |backend| {
        const found = switch (backend) {
            .fff => if (with_fff) try searcher.by_fff(
                arena,
                start,
                query,
                files_max,
                stop,
            ) else null,
            .rg => try searcher.by_rg(arena, start, query, files_max, stop),
            .builtin => return null,
        };
        if (found) |answer| {
            assert(answer.backend == backend);
            return answer;
        }
    }
    return null;
}

/// fff's best `limit` paths for `query`, best first, files only; null: fff is not the first
/// backend, or it is absent, and the caller ranks.
pub fn ranked(
    searcher: *Searcher,
    arena: Allocator,
    query: []const u8,
    limit: u32,
    stop: Stop,
) Error!?[]const []const u8 {
    assert(limit >= 1 and limit <= fff.RESULTS_MAX);
    try stop.check();
    switch (searcher.order.load(.acquire)) {
        .fff => {},
        .rg, .builtin => return null,
    }
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const entries = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        break :blk open.index.search(
            &open.library.api,
            arena,
            query,
            limit,
        ) catch |err| switch (err) {
            error.Failed => return null,
            else => |rest| return rest,
        };
    };
    var paths: std.ArrayList([]const u8) = try .initCapacity(arena, entries.len);
    for (entries) |entry| {
        if (entry.folder) continue;
        paths.appendAssumeCapacity(try normal_separators(arena, entry.path));
    }
    return paths.items;
}

/// Frecency-ranked fuzzy file search via `fff_search` under `start`; paths are relative to
/// `start` with `/` separators. Returns `null` when `fff` is not first, absent, fails, or
/// lacks the optional 0.11.0 `fff_search` symbol.
pub fn search_files(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: []const u8,
    limit: u32,
    stop: Stop,
) Error!?fff.FileSearch {
    assert(limit >= 1 and limit <= fff.RESULTS_MAX);
    try stop.check();
    switch (searcher.order.load(.acquire)) {
        .fff => {},
        .rg, .builtin => return null,
    }
    const scope = scope_of(searcher.root, start) orelse return null;
    if (!fff_scope(scope)) return null;
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const prefix = if (scope.len > 0) try std.mem.concat(arena, u8, &.{ scope, "/" }) else "";
    // A single-token "<scope>/" query is demoted to fuzzy text by FileSearchConfig; use a glob
    // constraint "<scope>/**" when `query` is empty.
    const effective_query = if (scope.len > 0)
        if (query.len > 0)
            try std.mem.concat(arena, u8, &.{ prefix, " ", query })
        else
            try std.mem.concat(arena, u8, &.{ prefix, "**" })
    else
        query;
    const raw = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        break :blk open.index.search_files(
            &open.library.api,
            arena,
            effective_query,
            limit,
        ) catch |err| switch (err) {
            error.Failed, error.Unsupported => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
    };
    var out: std.ArrayList(fff.FileHit) = try .initCapacity(arena, raw.files.len);
    for (raw.files) |item| {
        const norm = try normal_separators(arena, item.relative_path);
        if (!is_safe_relative_path(norm)) continue;
        if (!std.mem.startsWith(u8, norm, prefix) or norm.len <= prefix.len) continue;
        var hit = item;
        hit.relative_path = norm[prefix.len..];
        out.appendAssumeCapacity(hit);
    }
    const truncated = raw.total_matched > raw.files.len;
    const total_matched = if (scope.len > 0 and !truncated)
        out.items.len
    else
        @max(raw.total_matched, out.items.len);
    return .{
        .files = out.items,
        .total_matched = total_matched,
        .total_files = raw.total_files,
    };
}

/// Extended `fff_live_grep_ex` search under `start` supporting plain, regex, and fuzzy modes
/// plus definition classification (`is_definition`, `total_frecency`, `fuzzy_score`). Returns
/// `null` when `fff` is not first, absent, or fails.
pub fn grep_ex(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: []const u8,
    options: fff.GrepOptions,
    stop: Stop,
) Error!?fff.Grep {
    assert(options.limit >= 1 and options.limit <= fff.RESULTS_MAX);
    try stop.check();
    switch (searcher.order.load(.acquire)) {
        .fff => {},
        .rg, .builtin => return null,
    }
    const scope = scope_of(searcher.root, start) orelse return null;
    if (!fff_scope(scope)) return null;
    if (options.mode == .plain and !fff_multi_literal(query)) return null;
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const prefix = if (scope.len > 0) try std.mem.concat(arena, u8, &.{ scope, "/" }) else "";
    const raw: fff.Grep = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        if (options.mode == .plain) {
            // Route plain-literal searches through `fff_multi_grep_ex` so `AiGrepConfig` does not
            // misparse dotted, hyphenated, or braced literals as path constraints.
            const constraints: ?[]const u8 = if (scope.len > 0) prefix else null;
            if (open.index.multi_grep(
                &open.library.api,
                arena,
                &.{query},
                constraints,
                options,
                stop,
            )) |mres| {
                break :blk mres;
            } else |err| switch (err) {
                error.Unsupported => {
                    if (!fff_word(query, true)) return null;
                },
                error.Failed => return null,
                else => |rest| return rest,
            }
        }
        const text = if (scope.len > 0)
            try std.mem.concat(arena, u8, &.{ prefix, " ", query })
        else
            query;
        break :blk open.index.grep_ex(
            &open.library.api,
            arena,
            text,
            options,
            stop,
        ) catch |err| switch (err) {
            error.Failed => return null,
            else => |rest| return rest,
        };
    };
    return try scope_grep_hits(arena, raw, prefix);
}

/// Convenience fuzzy grep via `fff_live_grep_ex` (`.mode = .fuzzy`, `.smart_case = true`).
/// Returns `null` when `fff` is unavailable or fails.
pub fn fuzzy_grep(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: []const u8,
    limit: u32,
    classify: fff.ClassifyMode,
    stop: Stop,
) Error!?fff.Grep {
    return searcher.grep_ex(arena, start, query, .{
        .mode = .fuzzy,
        .limit = limit,
        .smart_case = true,
        .classify = classify,
    }, stop);
}

/// Single-pass multi-pattern grep via optional `fff_multi_grep_ex` under `start`.
/// Returns `null` when `fff` is not first, absent, fails, or lacks `fff_multi_grep_ex`.
pub fn multi_grep(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    patterns: []const []const u8,
    constraints: ?[]const u8,
    options: fff.GrepOptions,
    stop: Stop,
) Error!?fff.Grep {
    assert(options.limit >= 1 and options.limit <= fff.RESULTS_MAX);
    try stop.check();
    switch (searcher.order.load(.acquire)) {
        .fff => {},
        .rg, .builtin => return null,
    }
    const scope = scope_of(searcher.root, start) orelse return null;
    if (!fff_scope(scope)) return null;
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const prefix = if (scope.len > 0) try std.mem.concat(arena, u8, &.{ scope, "/" }) else "";
    const effective_constraints: ?[]const u8 = if (scope.len > 0)
        if (constraints) |c|
            if (c.len > 0)
                try std.mem.concat(arena, u8, &.{ prefix, " ", c })
            else
                prefix
        else
            prefix
    else
        constraints;
    const raw = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        break :blk open.index.multi_grep(
            &open.library.api,
            arena,
            patterns,
            effective_constraints,
            options,
            stop,
        ) catch |err| switch (err) {
            error.Failed, error.Unsupported => return null,
            else => |rest| return rest,
        };
    };
    return try scope_grep_hits(arena, raw, prefix);
}

fn scope_grep_hits(
    arena: Allocator,
    raw: fff.Grep,
    prefix: []const u8,
) Allocator.Error!fff.Grep {
    var out: std.ArrayList(fff.Hit) = try .initCapacity(arena, raw.hits.len);
    for (raw.hits) |hit| {
        const norm = try normal_separators(arena, hit.path);
        if (!is_safe_relative_path(norm)) continue;
        if (!std.mem.startsWith(u8, norm, prefix) or norm.len <= prefix.len) continue;
        var scoped = hit;
        scoped.path = norm[prefix.len..];
        out.appendAssumeCapacity(scoped);
    }
    const total = if (prefix.len > 0 and raw.complete)
        out.items.len
    else
        @max(raw.total, out.items.len);
    return .{
        .hits = out.items,
        .total = total,
        .complete = raw.complete,
        .regex_error = raw.regex_error,
    };
}

// fff --------------------------------------------------------------------------------------

/// The kept verdict of fff's coverage of a grep under `start`, while no rescan came and
/// COVER_MS_MAX did not pass; else the rescan count for the new check.
pub fn cover_get(searcher: *Searcher, start: []const u8) Error!CoverLookup {
    try searcher.mutex.lock(searcher.io);
    defer searcher.mutex.unlock(searcher.io);
    for (searcher.covers) |cover| {
        if (!std.mem.eql(u8, cover.start, start) or cover.start.len == 0) continue;
        if (cover.rescans != searcher.rescans) break;
        if (cover.expires.durationFromNow(searcher.io).raw.nanoseconds <= 0) break;
        return .{ .kept = cover.covered };
    }
    return .{ .check = searcher.rescans };
}

/// Keeps the verdict of a check of `start` that started at rescan count `rescans`: in the
/// folder's entry, else a free one, else the next one in turn.
pub fn cover_put(searcher: *Searcher, start: []const u8, rescans: u32, covered: bool) Error!void {
    assert(start.len > 0);
    try searcher.mutex.lock(searcher.io);
    defer searcher.mutex.unlock(searcher.io);
    const index = for (searcher.covers, 0..) |cover, index| {
        if (std.mem.eql(u8, cover.start, start)) break index;
    } else for (searcher.covers, 0..) |cover, index| {
        if (cover.start.len == 0) break index;
    } else taken: {
        const index = searcher.cover_next;
        searcher.cover_next = @intCast((index + 1) % COVERS_MAX);
        break :taken index;
    };
    const cover = &searcher.covers[index];
    if (!std.mem.eql(u8, cover.start, start)) {
        const copy = try searcher.gpa.dupe(u8, start);
        searcher.gpa.free(cover.start);
        cover.start = copy;
    }
    cover.rescans = rescans;
    cover.expires = .fromNow(searcher.io, .{
        .raw = .fromMilliseconds(COVER_MS_MAX),
        .clock = .awake,
    });
    cover.covered = covered;
}

/// The kept verdict of fff's coverage of the `@` file finder on `root`, while no rescan came
/// and COVER_MS_MAX did not pass; else the rescan count for the new check.
pub fn finder_cover_get(searcher: *Searcher) Error!CoverLookup {
    try searcher.mutex.lock(searcher.io);
    defer searcher.mutex.unlock(searcher.io);
    const cover = searcher.finder_cover;
    if (cover.valid and cover.rescans == searcher.rescans and
        cover.expires.durationFromNow(searcher.io).raw.nanoseconds > 0)
    {
        return .{ .kept = cover.covered };
    }
    return .{ .check = searcher.rescans };
}

/// Keeps the verdict of a finder coverage check that started at rescan count `rescans`.
pub fn finder_cover_put(searcher: *Searcher, rescans: u32, covered: bool) Error!void {
    try searcher.mutex.lock(searcher.io);
    defer searcher.mutex.unlock(searcher.io);
    searcher.finder_cover = .{
        .valid = true,
        .rescans = rescans,
        .expires = .fromNow(searcher.io, .{
            .raw = .fromMilliseconds(COVER_MS_MAX),
            .clock = .awake,
        }),
        .covered = covered,
    };
}

/// fff's indexed files under `start`, relative to it with `/` separators; null: fff is
/// absent or fails, `start` is outside the root, or it holds more than `files_max`.
pub fn fff_indexed(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    files_max: u32,
    stop: Stop,
) Error!?[]const fff.IndexedFile {
    assert(files_max >= 1 and files_max <= fff.RESULTS_MAX);
    const scope = scope_of(searcher.root, start) orelse return null;
    if (!fff_scope(scope)) return null;
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const prefix = if (scope.len > 0) try std.mem.concat(arena, u8, &.{ scope, "/" }) else "";
    const pattern = try std.mem.concat(arena, u8, &.{ prefix, "**" });
    const result = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        break :blk open.index.glob(
            &open.library.api,
            arena,
            pattern,
            files_max,
        ) catch |err| switch (err) {
            error.Failed => return null,
            else => |rest| return rest,
        };
    };
    if (result.total > result.files.len) return null;
    const indexed = try arena.alloc(fff.IndexedFile, result.files.len);
    for (result.files, indexed) |file, *out| {
        if (!std.mem.startsWith(u8, file.path, prefix)) return null;
        out.* = .{ .path = file.path[prefix.len..], .binary = file.binary };
    }
    return indexed;
}

pub fn by_fff(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: Query,
    files_max: u32,
    stop: Stop,
) Error!?Found {
    const scope = scope_of(searcher.root, start) orelse return null;
    if (!fff_scope(scope)) return null;
    switch (query) {
        .grep => |grep| {
            if (grep.ignore_case) return null;
            if (grep.literal) {
                if (!fff_multi_literal(grep.pattern)) return null;
            } else {
                if (!fff_word(grep.pattern, false)) return null;
            }
        },
        .list, .finder => {},
    }
    const open = try searcher.fff_open(arena, stop) orelse return null;
    const api = &open.library.api;
    // A slash ends a path filter in fff's query grammar.
    const prefix = if (scope.len > 0) try std.mem.concat(arena, u8, &.{ scope, "/" }) else "";
    var paths: std.ArrayList([]const u8) = .empty;
    var truncated = false;
    switch (query) {
        .grep => |grep| {
            // One hit a file: the files that hold a match.
            const result = blk: {
                try searcher.mutex.lock(searcher.io);
                defer searcher.mutex.unlock(searcher.io);
                if (grep.literal) {
                    const constraints: ?[]const u8 = if (scope.len > 0) prefix else null;
                    if (open.index.multi_grep(
                        api,
                        arena,
                        &.{grep.pattern},
                        constraints,
                        .{ .mode = .plain, .limit = files_max, .per_file = 1, .smart_case = false },
                        stop,
                    )) |mres| {
                        break :blk mres;
                    } else |err| switch (err) {
                        error.Unsupported => {
                            if (!fff_word(grep.pattern, true)) return null;
                        },
                        error.Failed => return null,
                        else => |rest| return rest,
                    }
                }
                const text = if (scope.len > 0) try std.mem.concat(
                    arena,
                    u8,
                    &.{ prefix, " ", grep.pattern },
                ) else grep.pattern;
                break :blk open.index.grep(
                    api,
                    arena,
                    text,
                    .plain,
                    files_max,
                    1,
                    stop,
                ) catch |err| switch (err) {
                    error.Failed => return null,
                    else => |rest| return rest,
                };
            };
            if (result.regex_error != null) return null;
            truncated = !result.complete;
            try paths.ensureTotalCapacity(arena, result.hits.len);
            for (result.hits) |hit| {
                const norm = try normal_separators(arena, hit.path);
                if (!is_safe_relative_path(norm)) return null;
                // A library that reads the scope another way must not widen the search.
                if (!std.mem.startsWith(u8, norm, prefix) or norm.len <= prefix.len) return null;
                paths.appendAssumeCapacity(norm[prefix.len..]);
            }
        },
        .list, .finder => {
            const pattern = try std.mem.concat(arena, u8, &.{ prefix, "**" });
            const result = blk: {
                try searcher.mutex.lock(searcher.io);
                defer searcher.mutex.unlock(searcher.io);
                break :blk open.index.glob(
                    api,
                    arena,
                    pattern,
                    files_max,
                ) catch |err| switch (err) {
                    error.Failed => return null,
                    else => |rest| return rest,
                };
            };
            truncated = result.total > result.files.len;
            try paths.ensureTotalCapacity(arena, result.files.len);
            for (result.files) |file| {
                const norm = try normal_separators(arena, file.path);
                if (!is_safe_relative_path(norm)) return null;
                if (!std.mem.startsWith(u8, norm, prefix) or norm.len <= prefix.len) return null;
                paths.appendAssumeCapacity(norm[prefix.len..]);
            }
        },
    }
    return .{ .paths = paths.items, .truncated = truncated, .backend = .fff };
}

/// The index of the root, scanned and with the latest changes; null: fff is absent. The
/// library loads and the index opens at the first call. The scan is waited for without the
/// lock: a stop ends the wait, the scan goes on.
fn fff_open(searcher: *Searcher, arena: Allocator, stop: Stop) Error!?*Open {
    const open, const scanned = blk: {
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        switch (searcher.fff_state) {
            .absent => return null,
            .open => |*open| break :blk .{ open, open.scanned },
            .untried => {},
        }
        searcher.fff_state = .absent;
        const loaded = try fff.load_first(arena, searcher.io, searcher.places) orelse return null;
        var library = loaded.library;
        const index = fff.Index.open(
            &library.api,
            arena,
            searcher.root,
            .{ .watch = true, .content = true, .ai_mode = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                library.close();
                return error.OutOfMemory;
            },
            error.Failed => {
                std.log.debug(
                    "fff: {s} did not open an index of {s}",
                    .{ loaded.path, searcher.root },
                );
                library.close();
                return null;
            },
        };
        // The index starts with every file: the changes before it need no rescan.
        searcher.changed.store(false, .release);
        searcher.fff_state = .{ .open = .{ .library = library, .index = index, .scanned = false } };
        break :blk .{ &searcher.fff_state.open, false };
    };
    const api = &open.library.api;
    if (searcher.changed.swap(false, .acq_rel)) {
        {
            try searcher.mutex.lock(searcher.io);
            defer searcher.mutex.unlock(searcher.io);
            open.index.rescan(api);
            searcher.rescans +%= 1;
        }
        open.index.wait_scan(api, stop) catch |err| {
            // The next search waits again.
            searcher.note_change();
            return err;
        };
    } else if (!scanned) {
        try open.index.wait_scan(api, stop);
        try searcher.mutex.lock(searcher.io);
        defer searcher.mutex.unlock(searcher.io);
        open.scanned = true;
    }
    return open;
}

// rg ---------------------------------------------------------------------------------------

pub const Output = union(enum) { bytes: []const u8, failure: []const u8 };

// Pipe EOF does not imply process exit. Leave the child owned by the caller until
// exit, so its deferred kill reaps a process that exceeds the deadline. The wait blocks on
// the exit itself, a slice at a time, so it ends when rg ends and the stop is checked
// between slices.
fn wait_rg(child: *std.process.Child, stop: Stop) Stop.Error!?std.process.Child.Term {
    const id = child.id.?;
    for (0..RG_READS_MAX) |_| {
        try stop.check();
        switch (exit_within(id, stop.left_ms(RG_READ_MS))) {
            .exited => return child.wait(stop.io) catch null,
            .running => {},
            .failed => return null,
        }
    }
    return error.Timeout;
}

const ExitWait = enum { exited, running, failed };

/// Blocks until the child `id` exits or `ms` pass; the child is not reaped.
fn exit_within(id: std.process.Child.Id, ms: u64) ExitWait {
    switch (builtin.os.tag) {
        .windows => {
            const windows = std.os.windows;
            // Relative, in 100 ns units.
            const timeout: i64 = -@as(i64, @intCast(ms)) * 10_000;
            return switch (windows.ntdll.NtWaitForSingleObject(id, .FALSE, &timeout)) {
                .WAIT_0 => .exited,
                .TIMEOUT => .running,
                else => .failed,
            };
        },
        .linux => {
            const linux = std.os.linux;
            const opened = linux.pidfd_open(id, 0);
            if (linux.errno(opened) != .SUCCESS) return .failed;
            const fd: linux.fd_t = @intCast(opened);
            defer _ = linux.close(fd);
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, @intCast(ms)) catch return .failed;
            return if (ready > 0) .exited else .running;
        },
        else => {
            const queue = std.c.kqueue();
            if (queue < 0) return .failed;
            defer _ = std.c.close(queue);
            const change: std.c.Kevent = .{
                .ident = @intCast(id),
                .filter = std.c.EVFILT.PROC,
                .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                .fflags = std.c.NOTE.EXIT,
                .data = 0,
                .udata = 0,
            };
            var event: std.c.Kevent = undefined;
            const timeout: std.c.timespec = .{
                .sec = @intCast(ms / 1000),
                .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
            };
            const ready = std.c.kevent(queue, @ptrCast(&change), 1, @ptrCast(&event), 1, &timeout);
            if (ready < 0) return switch (std.c.errno(ready)) {
                .INTR => .running,
                // A child that exited and is not reaped yet.
                .SRCH => .exited,
                else => .failed,
            };
            if (ready == 0) return .running;
            if (event.flags & std.c.EV.ERROR == 0) return .exited;
            return if (event.data == @backingInt(std.c.E.SRCH)) .exited else .failed;
        },
    }
}

/// Null means that rg did not start. A search error is an answer, not a fallback.
fn rg_output(
    searcher: *Searcher,
    arena: Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    stop: Stop,
) Error!?Output {
    try stop.check();
    const io = searcher.io;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return null;
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    for (0..RG_READS_MAX) |_| {
        try stop.check();
        const ms: i64 = @intCast(stop.left_ms(RG_READ_MS));
        multi.fill(4096, .{ .duration = .{
            .raw = .fromMilliseconds(ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => continue,
            error.Canceled => return error.Canceled,
            else => return .{ .failure = "search failed: could not read rg output" },
        };
        if (multi.reader(0).buffered().len + multi.reader(1).buffered().len > RG_OUTPUT_BYTES_MAX)
            return .{ .failure = "search failed: rg output exceeded the byte limit" };
    } else return error.Timeout;
    multi.checkAnyError() catch return .{ .failure = "search failed: could not read rg output" };
    const term = try wait_rg(&child, stop) orelse
        return .{ .failure = "search failed: rg did not finish" };
    if (term != .exited) return .{ .failure = "search failed: rg did not finish" };
    if (term.exited <= 1) return .{ .bytes = try multi.toOwnedSlice(0) };
    const errors = std.mem.trim(u8, multi.reader(1).buffered(), " \r\n\t");
    const prefix = try arena.print("{s}: ", .{std.fs.path.basename(argv[0])});
    var message: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, errors, '\n');
    while (lines.next()) |line| {
        if (message.items.len > 0) try message.append(arena, '\n');
        const part = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
        try message.appendSlice(arena, part[0..@min(part.len, 2048 - message.items.len)]);
        if (message.items.len >= 2048) break;
    }
    return .{ .failure = try arena.print("search failed (exit {d}): {s}", .{
        term.exited, message.items,
    }) };
}

pub const GrepRequest = struct {
    pattern: []const u8,
    glob: []const u8,
    literal: bool,
    ignore_case: bool,
    context: u32,
    one: bool,
};

/// Splits a comma-separated glob (preserving commas inside `{...}` brace groups) into
/// individual ripgrep `-g <pattern>` arguments.
fn append_rg_globs(
    arena: Allocator,
    argv: *std.ArrayList([]const u8),
    pattern: []const u8,
) Allocator.Error!void {
    if (pattern.len == 0) return;
    var brace_depth: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= pattern.len) : (i += 1) {
        if (i < pattern.len) {
            if (pattern[i] == '{') {
                brace_depth += 1;
                continue;
            }
            if (pattern[i] == '}') {
                brace_depth -|= 1;
                continue;
            }
            if (pattern[i] != ',' or brace_depth > 0) continue;
        }
        const token = std.mem.trim(u8, pattern[start..i], " \t");
        start = i + 1;
        if (token.len > 0) try argv.appendSlice(arena, &.{ "-g", token });
    }
}
pub fn rg_lines(
    searcher: *Searcher,
    arena: Allocator,
    full: []const u8,
    request: GrepRequest,
    excludes: []const []const u8,
    stop: Stop,
) Error!?Output {
    if (searcher.order.load(.acquire) == .builtin) return null;
    const program = searcher.rg orelse return null;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.ensureTotalCapacity(arena, RG_ARGS_MAX + excludes.len * 2);
    argv.appendSliceAssumeCapacity(&.{
        program,
        "--no-config",
        "--line-number",
        "--with-filename",
        "--no-heading",
        "--color",
        "never",
        "--null",
    });
    if (request.ignore_case) argv.appendAssumeCapacity("-i");
    if (request.literal) argv.appendAssumeCapacity("-F");
    if (request.context > 0) argv.appendSliceAssumeCapacity(&.{
        "-C", try arena.print("{d}", .{request.context}),
    });
    if (!request.one and request.glob.len > 0) {
        try append_rg_globs(arena, &argv, request.glob);
        try argv.appendSlice(arena, &.{ "-g", "!.git" });
    }
    for (excludes) |glob| try argv.appendSlice(arena, &.{ "-g", glob });
    try argv.appendSlice(arena, &.{ "-e", request.pattern, if (request.one) full else "." });
    const cwd = if (request.one) std.fs.path.dirname(full) orelse full else full;
    return searcher.rg_output(arena, cwd, argv.items, stop);
}

/// Explicit file arguments confine the subprocess. Disable its separate ignore-file reads.
pub fn rg_admitted(
    searcher: *Searcher,
    arena: Allocator,
    cwd: []const u8,
    paths: []const []const u8,
    request: union(enum) { grep: GrepRequest, find: []const u8 },
    stop: Stop,
) Error!?Output {
    const program = searcher.rg orelse return null;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ program, "--no-config", "--no-ignore", "--color", "never" });
    switch (request) {
        .find => |pattern| {
            try argv.appendSlice(arena, &.{ "--files", "--null" });
            try append_rg_globs(arena, &argv, pattern);
        },
        .grep => |g| {
            try argv.appendSlice(arena, &.{
                "--line-number",
                "--with-filename",
                "--no-heading",
                "--null",
            });
            if (g.ignore_case) try argv.append(arena, "-i");
            if (g.literal) try argv.append(arena, "-F");
            if (g.context > 0) try argv.appendSlice(arena, &.{
                "-C", try arena.print("{d}", .{g.context}),
            });
            if (g.glob.len > 0) try append_rg_globs(arena, &argv, g.glob);
            try argv.appendSlice(arena, &.{ "-e", g.pattern });
        },
    }
    if (paths.len == 0) try argv.appendSlice(arena, &.{ "--max-depth", "0" });
    try argv.append(arena, "--");
    const fixed = argv.items.len;
    var bytes: std.ArrayList(u8) = .empty;
    var first: usize = 0;
    while (true) {
        try stop.check();
        argv.shrinkRetainingCapacity(fixed);
        var used: usize = 0;
        for (argv.items) |arg| used += arg.len + 1 + @sizeOf(usize);
        var end = first;
        while (end < paths.len) : (end += 1) {
            const cost = paths[end].len + 3 + @sizeOf(usize);
            if (used + cost > RG_ARGV_BYTES_MAX) {
                if (end == first) return null;
                break;
            }
            used += cost;
            try argv.append(arena, try arena.print("./{s}", .{paths[end]}));
        }
        if (paths.len == 0) try argv.append(arena, ".");
        const result = try searcher.rg_output(arena, cwd, argv.items, stop) orelse return null;
        switch (result) {
            .failure => return result,
            .bytes => |part| {
                if (part.len > RG_OUTPUT_BYTES_MAX - bytes.items.len)
                    return .{ .failure = "search failed: rg output exceeded the byte limit" };
                try bytes.appendSlice(arena, part);
            },
        }
        if (end == paths.len) break;
        first = end;
    }
    return .{ .bytes = bytes.items };
}

pub fn rg_paths(
    searcher: *Searcher,
    arena: Allocator,
    cwd: []const u8,
    pattern: []const u8,
    excludes: []const []const u8,
    stop: Stop,
) Error!?Output {
    if (searcher.order.load(.acquire) == .builtin) return null;
    const program = searcher.rg orelse return null;
    const base = [_][]const u8{
        program,
        "--no-config",
        "--files",
        "--null",
        "--color",
        "never",
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &base);
    try append_rg_globs(arena, &argv, pattern);
    try argv.appendSlice(arena, &.{ "-g", "!.git", "-g", "!.ymir/local" });
    for (excludes) |glob| try argv.appendSlice(arena, &.{ "-g", glob });
    try argv.append(arena, ".");
    return searcher.rg_output(arena, cwd, argv.items, stop);
}

fn by_rg(
    searcher: *Searcher,
    arena: Allocator,
    start: []const u8,
    query: Query,
    files_max: u32,
    stop: Stop,
) Error!?Found {
    const program = searcher.rg orelse return null;
    const io = searcher.io;
    // Under the root rg starts there; the folders above the root never apply.
    const scope = scope_of(searcher.root, start);
    const cwd = if (scope != null) searcher.root else start;
    // Inside a repository (a `.git` at `cwd` or above it) `--no-require-git` gives the walk's
    // rules, as rg does not look above its path. Outside one rg's own rule is the walk's: a
    // `.gitignore` applies only under a `.git` it finds.
    const repository = try ignore_module.in_repository(arena, io, cwd);
    // rg reads no ignore file above its path: for a folder under the root, the root's
    // exclude and `.gitignore` go in as `--ignore-file` (matched from the root, the later
    // file wins, as in git). A `.gitignore` between the root and the folder sends the
    // search to the walk: rg would match its lines from the root.
    var ignore_files: [2][]const u8 = undefined;
    var ignore_count: u32 = 0;
    if (scope) |inside| if (inside.len > 0) {
        if (try ignore_between(arena, io, searcher.root, inside)) return null;
        // An `--ignore-file` ranks below every ignore file rg finds: a `.rgignore` or an
        // `.ignore` of the root, which ranks above a folder's `.gitignore`, sends the search
        // to the walk.
        for ([_]ignore_module.Kind{ .rg, .dot }) |kind| {
            const name = ignore_module.FILE_NAMES.get(kind);
            if (exists(io, try std.fs.path.join(arena, &.{ searcher.root, name }))) return null;
        }
        if (try ignore_module.exclude_path(arena, io, searcher.root)) |exclude| {
            if (exists(io, exclude)) {
                ignore_files[ignore_count] = exclude;
                ignore_count += 1;
            }
        }
        const top_file = try std.fs.path.join(arena, &.{ searcher.root, ignore_module.FILE_NAME });
        if (repository and exists(io, top_file)) {
            ignore_files[ignore_count] = top_file;
            ignore_count += 1;
        }
    };
    const path = if (scope) |inside| (if (inside.len > 0) inside else ".") else ".";
    var argv_buffer: [RG_ARGS_MAX][]const u8 = undefined;
    var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
    argv.appendSliceAssumeCapacity(&.{
        program,
        "--no-config",
        "--no-messages",
        "--no-ignore-parent",
        "--null",
        "--color=never",
    });
    // The walk's ignore files: `.rgignore`, `.ignore`, `.gitignore` and `.git/info/exclude`;
    // no global file.
    argv.appendAssumeCapacity("--no-ignore-global");
    if (repository) argv.appendAssumeCapacity("--no-require-git");
    for (ignore_files[0..ignore_count]) |file| argv.appendSliceAssumeCapacity(
        &.{ "--ignore-file", file },
    );
    switch (query) {
        .grep => |grep| {
            // The walk's files: hidden files, but no hidden folder.
            argv.appendSliceAssumeCapacity(&.{ "--hidden", "--glob=!.*/" });
            argv.appendAssumeCapacity("--files-with-matches");
            if (grep.literal) argv.appendAssumeCapacity("--fixed-strings");
            if (grep.ignore_case) argv.appendAssumeCapacity("--ignore-case");
            argv.appendSliceAssumeCapacity(&.{ "--regexp", grep.pattern });
        },
        .list => {
            argv.appendSliceAssumeCapacity(&.{ "--hidden", "--glob=!.*/" });
            argv.appendAssumeCapacity("--files");
        },
        .finder => {
            // The file finder includes hidden files and dot-folders (e.g. `.config`, `.zshrc`),
            // excluding `.git` and `.ymir/local`.
            argv.appendSliceAssumeCapacity(&.{
                "--hidden",
                "--glob=!.git/",
                "--glob=!**/.ymir/local/",
                "--files",
            });
        },
    }
    argv.appendSliceAssumeCapacity(&.{ "--", path });
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| {
        std.log.debug("search: rg did not start: {t}", .{err});
        return null;
    };
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(1) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, buffer.toStreams(), &.{child.stdout.?});
    defer multi.deinit();
    var cut = false;
    var reads: u32 = 0;
    read: while (reads < RG_READS_MAX) : (reads += 1) {
        try stop.check();
        const slice_ms: i64 = @intCast(stop.left_ms(RG_READ_MS));
        multi.fill(4096, .{ .duration = .{
            .raw = .fromMilliseconds(slice_ms),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.EndOfStream => break :read,
            error.Timeout => continue :read,
            error.Canceled => return error.Canceled,
            else => |rest| {
                std.log.debug("search: rg output: {t}", .{rest});
                return null;
            },
        };
        if (multi.reader(0).buffered().len > RG_OUTPUT_BYTES_MAX) {
            cut = true;
            break :read;
        }
    } else return null;
    const output = try multi.toOwnedSlice(0);
    if (!cut) {
        multi.checkAnyError() catch return null;
        const term = try wait_rg(&child, stop) orelse return null;
        switch (term) {
            // 1: no file matched.
            .exited => |code| if (code > 1) return null,
            else => return null,
        }
    }
    var paths: std.ArrayList([]const u8) = .empty;
    var truncated = cut;
    const strip: []const u8 = if (std.mem.eql(
        u8,
        path,
        ".",
    )) "./" else try std.mem.concat(arena, u8, &.{ path, "/" });
    var parts = std.mem.splitScalar(u8, output, 0);
    while (parts.next()) |part| {
        // The text after the last NUL is empty, or a path that the cut ended.
        if (parts.index == null) break;
        if (part.len == 0) continue;
        if (paths.items.len >= files_max) {
            truncated = true;
            break;
        }
        const relative = if (std.mem.startsWith(u8, part, strip)) part[strip.len..] else part;
        try paths.append(arena, try normal_separators(arena, relative));
    }
    return .{ .paths = paths.items, .truncated = truncated, .backend = .rg };
}

/// An ignore file of any kind in a folder between `root` and `root/scope` (both excluded); true
/// too for a scope deeper than RG_SCOPE_DEPTH_MAX folders, which the walk then takes.
fn ignore_between(
    arena: Allocator,
    io: Io,
    root: []const u8,
    scope: []const u8,
) Allocator.Error!bool {
    var parts = std.mem.tokenizeAny(u8, scope, "/\\");
    var base: []const u8 = root;
    var depth: u32 = 0;
    while (parts.next()) |part| : (depth += 1) {
        if (depth >= RG_SCOPE_DEPTH_MAX) return true;
        if (parts.peek() == null) return false;
        base = try std.fs.path.join(arena, &.{ base, part });
        for (ignore_module.FILE_NAMES.values) |name| {
            if (exists(io, try std.fs.path.join(arena, &.{ base, name }))) return true;
        }
    }
    return false;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `start` relative to `root`: "" for the root itself; null when it is not under it.
pub fn scope_of(root: []const u8, start: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, start, root)) return "";
    if (start.len > root.len and std.mem.startsWith(u8, start, root) and std.fs.path.isSep(
        start[root.len],
    )) {
        return start[root.len + 1 ..];
    }
    return null;
}

/// A scope fff's grammar reads as a path filter only: plain ASCII folder names.
fn fff_scope(scope: []const u8) bool {
    for (scope) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '/')) return false;
    }
    return true;
}

/// A pattern safe for raw `fff_live_grep_ex` under `ai_mode = true`: ASCII letters, digits, and
/// `_` only. Dots, braces, hyphens, and other punctuation can be parsed by `AiGrepConfig`.
pub fn fff_word(pattern: []const u8, literal: bool) bool {
    _ = literal;
    if (pattern.len == 0) return false;
    for (pattern) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '_') continue;
        return false;
    }
    return true;
}

/// A plain literal safe for `fff_multi_grep_ex` (bypasses `AiGrepConfig` query grammar):
/// non-empty, with no embedded NUL or newline delimiters.
pub fn fff_multi_literal(pattern: []const u8) bool {
    if (pattern.len == 0) return false;
    for (pattern) |byte| {
        if (byte == 0 or byte == '\n' or byte == '\r') return false;
    }
    return true;
}

/// True when `path` is a non-empty relative path without leading `/`, drive prefix, NUL, or `..`
/// traversal components.
fn is_safe_relative_path(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\' or std.fs.path.isAbsolute(path)) return false;
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (part.len == 2 and part[0] == '.' and part[1] == '.') return false;
    }
    return true;
}

/// `/` separators (rg gives `\` on Windows).
fn normal_separators(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.sep == '/' or std.mem.findScalar(u8, path, '\\') == null) return path;
    const copy = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

// Tests ----------------------------------------------------------------------------------------

const testing = std.testing;
const test_options = @import("test_options");

test "search backends: the environment selects the first backend across setting changes" {
    const cases = [_]struct { word: ?[]const u8, first: Order, after: Order }{
        .{ .word = "rg", .first = .rg, .after = .rg },
        .{ .word = ENV_WALK, .first = .builtin, .after = .builtin },
        .{ .word = "builtin", .first = .builtin, .after = .builtin },
        .{ .word = "fff", .first = .fff, .after = .fff },
        .{ .word = "other", .first = .rg, .after = .builtin },
        .{ .word = null, .first = .rg, .after = .builtin },
    };
    for (cases) |case| {
        var searcher = init(testing.allocator, testing.io, ".");
        defer searcher.deinit();
        try searcher.configure(.{ .rg = "", .order = .rg, .environment_order = case.word });
        try testing.expectEqual(case.first, searcher.order.load(.acquire));
        searcher.set_order(.builtin);
        try testing.expectEqual(case.after, searcher.order.load(.acquire));
    }
}

test "search backends: the order, the scope and what fff takes" {
    try testing.expectEqualSlices(Backend, &.{ .fff, .rg, .builtin }, Order.fff.backends());
    try testing.expectEqualSlices(Backend, &.{ .rg, .fff, .builtin }, Order.rg.backends());
    try testing.expectEqualSlices(Backend, &.{ .builtin, .fff, .rg }, Order.builtin.backends());
    try testing.expectEqualStrings("", scope_of("/a/b", "/a/b").?);
    try testing.expectEqualStrings("c/d", scope_of("/a/b", "/a/b/c/d").?);
    try testing.expectEqual(null, scope_of("/a/b", "/a/bc"));
    try testing.expectEqual(null, scope_of("/a/b", "/a"));
    try testing.expect(fff_word("main_1", false));
    try testing.expect(!fff_word("a.b", true));
    try testing.expect(!fff_word("a.b", false));
    try testing.expect(!fff_word("a b", true));
    try testing.expect(!fff_word("", true));
    try testing.expect(fff_multi_literal("a.b"));
    try testing.expect(fff_multi_literal("--flag"));
    try testing.expect(fff_multi_literal("{a,b}"));
    try testing.expect(!fff_multi_literal(""));
    try testing.expect(!fff_multi_literal("a\nb"));
    try testing.expect(!fff_multi_literal("a\x00b"));
    try testing.expect(fff_scope("src/sub_1"));
    try testing.expect(!fff_scope("src/a-b"));
}

// reference: src/harness/search_regression_test.odin:87
test "reference test_fff_scope_capability: scope and pattern bytes" {
    try testing.expectEqualStrings("Case", scope_of("/repo", "/repo/Case") orelse
        return error.ExpectedScope);
    try testing.expect(scope_of("/repo", "/repo-other/Case") == null);
    for ([_][]const u8{ "Case", "", "src/_AZaz09" }) |scope| {
        try testing.expect(fff_scope(scope));
    }
    for ([_][]const u8{
        "Case Space",      "wild*card", "question?", "bracket[", "close]", "quote\"", "single'",
        "name:value",      "-dash",     "dot.name",  "plus+",
        "café",
        "Case\x00missing",
    }) |scope| {
        try testing.expect(!fff_scope(scope));
    }
    const Word = struct { text: []const u8, literal: bool = false, supported: bool = false };
    const cases: []const Word = &.{
        .{ .text = "lower", .supported = true },
        .{ .text = "LOWER", .supported = true },
        .{ .text = "_AZaz09", .supported = true },
        .{ .text = "_AZaz09", .literal = true, .supported = true },
        .{ .text = "" },
        .{ .text = "", .literal = true },
        .{ .text = "literal.dot", .literal = true, .supported = false },
        .{ .text = "\\D+" },
        .{ .text = "\\S+" },
        .{ .text = "\\W+" },
        .{ .text = "." },
        .{ .text = "lower\n", .literal = true },
        .{ .text = "lower\x00missing" },
        .{ .text = "lower\x00missing", .literal = true },
        .{ .text = "*.txt", .literal = true },
        .{ .text = "Space WORD", .literal = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("pattern={q} literal={}\n", .{ case.text, case.literal });
        try testing.expectEqual(case.supported, fff_word(case.text, case.literal));
    }
    for ([_][]const u8{
        "name:value",
        "-lower",
        "--flag",
        "lower+",
        "std.mem",
        "{a,b}",
        "a,b",
        "~tilde",
        "(paren)",
        "[bracket]",
        "\"quote\"",
        "'single'",
        "#hash",
        "wild*card",
        "ask?mark",
        "!negate",
        "lower\\missing",
        "café",
        "検索",
    }) |pattern| {
        for ([_]bool{ false, true }) |literal| {
            errdefer std.debug.print("pattern={q} literal={}\n", .{ pattern, literal });
            try testing.expect(!fff_word(pattern, literal));
        }
    }
}

test "search backends: a coverage verdict holds per folder until a rescan or its time ends" {
    var searcher: Searcher = .init(testing.allocator, testing.io, "/r");
    defer searcher.deinit();
    try testing.expectEqual(Searcher.CoverLookup{ .check = 0 }, try searcher.cover_get("/r/a"));
    try searcher.cover_put("/r/a", 0, true);
    try testing.expectEqual(Searcher.CoverLookup{ .kept = true }, try searcher.cover_get("/r/a"));
    // Another folder has its own verdict.
    try testing.expectEqual(Searcher.CoverLookup{ .check = 0 }, try searcher.cover_get("/r/b"));
    try searcher.cover_put("/r/b", 0, false);
    try testing.expectEqual(Searcher.CoverLookup{ .kept = false }, try searcher.cover_get("/r/b"));
    // A rescan (fff_open counts it) makes both stale.
    searcher.rescans += 1;
    try testing.expectEqual(Searcher.CoverLookup{ .check = 1 }, try searcher.cover_get("/r/a"));
    try testing.expectEqual(Searcher.CoverLookup{ .check = 1 }, try searcher.cover_get("/r/b"));
    // A check that started before the rescan gives a stale verdict.
    try searcher.cover_put("/r/a", 0, true);
    try testing.expectEqual(Searcher.CoverLookup{ .check = 1 }, try searcher.cover_get("/r/a"));
    try searcher.cover_put("/r/a", 1, true);
    try testing.expectEqual(Searcher.CoverLookup{ .kept = true }, try searcher.cover_get("/r/a"));
    // The time of a verdict ends.
    try testing.expectEqualStrings("/r/a", searcher.covers[0].start);
    searcher.covers[0].expires = .fromNow(
        testing.io,
        .{ .raw = .fromMilliseconds(-1), .clock = .awake },
    );
    try testing.expectEqual(Searcher.CoverLookup{ .check = 1 }, try searcher.cover_get("/r/a"));
    // More folders than entries: a new one takes the next entry in turn.
    for (0..COVERS_MAX + 2) |n| {
        var path_buffer: [16]u8 = undefined;
        try searcher.cover_put(try std.mem.print(&path_buffer, "/r/f{d}", .{n}), 1, false);
    }
    try testing.expectEqual(Searcher.CoverLookup{ .kept = false }, try searcher.cover_get("/r/f9"));
    try testing.expectEqual(Searcher.CoverLookup{ .check = 1 }, try searcher.cover_get("/r/f0"));
}

/// The searcher of a test folder with `setup`.
fn test_searcher(root: []const u8, setup: Setup) !Searcher {
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    errdefer searcher.deinit();
    try searcher.configure(setup);
    return searcher;
}

test "search backends: a missing rg and a missing fff fall back to the walk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const missing = try std.fs.path.join(arena, &.{ root, "none" });
    var searcher = try test_searcher(root, .{ .rg = missing, .fff = .{ .override = missing } });
    defer searcher.deinit();
    try testing.expectEqual(
        null,
        try searcher.files(arena, root, .list, 10, .{ .io = testing.io }),
    );
    // A library whose index does not open: fff stays skipped.
    var broken = try test_searcher(
        root,
        .{ .rg = missing, .fff = .{ .override = test_options.fake_fff } },
    );
    defer broken.deinit();
    try testing.expectEqual(null, try broken.files(arena, root, .list, 10, .{ .io = testing.io }));
    try testing.expect(broken.fff_state == .absent);
}

test "search backends: rg's exit after its output ends is waited for without a sleep" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Probe = struct {
        threadlocal var sleeps: u32 = 0;

        fn sleep(p: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
            sleeps += 1;
            return testing.io.vtable.sleep(p, timeout);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.sleep = Probe.sleep;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var searcher: Searcher = .init(testing.allocator, io, root);
    defer searcher.deinit();
    // The output ends some time before the exit, as when rg closes its pipes first.
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec 1>&- 2>&-; sleep 0.3; exit 1" };
    Probe.sleeps = 0;
    const output = try searcher.rg_output(
        arena_state.allocator(),
        root,
        &argv,
        Stop.after_ms(io, null, 5_000),
    );
    try testing.expectEqualStrings("", output.?.bytes);
    try testing.expectEqual(0, Probe.sleeps);
}

fn set_after(flag: *std.atomic.Value(bool), ms: i64) void {
    testing.io.sleep(.fromMilliseconds(ms), .awake) catch return;
    flag.store(true, .release);
}

test "search backends: a cancel and the deadline end an rg that hangs, and its process ends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The fake rg prints one file and hangs.
    var searcher = try test_searcher(root, .{ .order = .rg, .rg = test_options.fake_rg });
    defer searcher.deinit();
    const query: Query = .{
        .grep = .{ .pattern = "word", .literal = false, .ignore_case = false },
    };
    var flag: std.atomic.Value(bool) = .init(false);
    const setter = try std.Thread.spawn(.{}, set_after, .{ &flag, 100 });
    const start = Io.Clock.Timestamp.now(testing.io, .awake);
    const canceled = searcher.files(arena, root, query, 10, .{ .io = testing.io, .flag = &flag });
    setter.join();
    try testing.expectError(error.Canceled, canceled);
    try testing.expect(start.untilNow(testing.io).raw.toMilliseconds() < 2_000);
    const timed = Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectError(
        error.Timeout,
        searcher.files(arena, root, query, 10, Stop.after_ms(testing.io, null, 150)),
    );
    try testing.expect(timed.untilNow(testing.io).raw.toMilliseconds() < 2_000);
    // A stop set before the search: no backend starts.
    try testing.expectError(
        error.Canceled,
        searcher.files(arena, root, query, 10, .{ .io = testing.io, .flag = &flag }),
    );
}

test "search backends: a cancel and the deadline end an fff search (YMIR_FFF_LIB)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "word\n" });
    var searcher = try test_searcher(root, .{ .rg = "", .fff = .{ .override = library } });
    defer searcher.deinit();
    const query: Query =
        .{ .grep = .{ .pattern = "word", .literal = false, .ignore_case = false } };
    var flag: std.atomic.Value(bool) = .init(true);
    try testing.expectError(
        error.Canceled,
        searcher.files(arena, root, query, 10, .{ .io = testing.io, .flag = &flag }),
    );
    const passed: Stop = .{
        .io = testing.io,
        .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    };
    try testing.expectError(error.Timeout, searcher.files(arena, root, query, 10, passed));
    // The stops came before the index opened: this search opens it, waits for its scan and answers.
    const found = (try searcher.files(
        arena,
        root,
        query,
        10,
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expectEqual(Backend.fff, found.backend);
    try testing.expectEqual(1, found.paths.len);
    try testing.expectEqualStrings("a.txt", found.paths[0]);
    // reference: src/harness/search_cancel_test.odin:84
    // The real index is warm; call fff directly, not the dispatcher's stop gate.
    const canceled_at = Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectError(error.Canceled, searcher.by_fff(arena, root, query, 200, .{
        .io = testing.io,
        .flag = &flag,
    }));
    try testing.expect(canceled_at.untilNow(testing.io).raw.toMilliseconds() < 1_000);
    // A file written after the scan: a noted change rescans before the next search.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b.txt", .data = "word\n" });
    searcher.note_change();
    const again = (try searcher.files(
        arena,
        root,
        query,
        10,
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expectEqual(2, again.paths.len);
    // The file finder: fff ranks the paths; another order leaves the ranking to the caller.
    const best = (try searcher.ranked(
        arena,
        "b.txt",
        5,
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expect(best.len >= 1);
    try testing.expectEqualStrings("b.txt", best[0]);
    const empty = (try searcher.ranked(arena, "", 5, Stop.after_ms(testing.io, null, 20_000))).?;
    try testing.expectEqual(2, empty.len);
    // 0.11.0 AI methods through backends.Searcher.
    const fsearch = (try searcher.search_files(
        arena,
        root,
        "b.txt",
        5,
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expect(fsearch.files.len >= 1);
    try testing.expectEqualStrings("b.txt", fsearch.files[0].relative_path);
    const classified = (try searcher.grep_ex(
        arena,
        root,
        "word",
        .{ .mode = .plain, .limit = 10, .classify = .classify },
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expectEqual(@as(usize, 2), classified.hits.len);
    const fuzzy = (try searcher.fuzzy_grep(
        arena,
        root,
        "wrd",
        10,
        .classify,
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expect(fuzzy.hits.len >= 1);
    const multi = (try searcher.multi_grep(
        arena,
        root,
        &.{ "word", "missing_pat" },
        null,
        .{ .limit = 10, .classify = .classify },
        Stop.after_ms(testing.io, null, 20_000),
    )).?;
    try testing.expectEqual(@as(usize, 2), multi.hits.len);

    searcher.set_order(.rg);
    try testing.expectEqual(null, try searcher.ranked(arena, "b.txt", 5, .{ .io = testing.io }));
    const no_stop: Stop = .{ .io = testing.io };
    try testing.expectEqual(null, try searcher.search_files(arena, root, "b.txt", 5, no_stop));
    try testing.expectEqual(null, try searcher.grep_ex(arena, root, "word", .{}, no_stop));
    try testing.expectEqual(
        null,
        try searcher.fuzzy_grep(arena, root, "word", 5, .classify, no_stop),
    );
    try testing.expectEqual(
        null,
        try searcher.multi_grep(arena, root, &.{"word"}, null, .{}, no_stop),
    );
}

test "search backends: AI helpers fall back cleanly when fff is missing or fake_fff fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open_stop: Stop = .{ .io = testing.io };

    var broken = try test_searcher(root, .{
        .rg = "",
        .fff = .{ .override = test_options.fake_fff },
    });
    defer broken.deinit();
    try testing.expectEqual(null, try broken.search_files(arena, root, "a", 10, open_stop));
    try testing.expectEqual(
        null,
        try broken.grep_ex(arena, root, "a", .{ .classify = .classify }, open_stop),
    );
    try testing.expectEqual(
        null,
        try broken.fuzzy_grep(arena, root, "a", 10, .classify, open_stop),
    );
    try testing.expectEqual(
        null,
        try broken.multi_grep(arena, root, &.{ "a", "b" }, null, .{}, open_stop),
    );
}

test "search backends: path safety and incomplete scope_grep_hits total" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(is_safe_relative_path("src/main.zig"));
    try testing.expect(is_safe_relative_path("src/foo..bar.zig"));
    try testing.expect(!is_safe_relative_path(""));
    try testing.expect(!is_safe_relative_path("/etc/passwd"));
    try testing.expect(!is_safe_relative_path("../escape.zig"));
    try testing.expect(!is_safe_relative_path("src/../../escape.zig"));
    try testing.expect(!is_safe_relative_path("src/.."));
    try testing.expect(!is_safe_relative_path("C:/Windows/win.ini"));
    try testing.expect(!is_safe_relative_path("src/bad\x00file.zig"));

    const raw_hits = [_]fff.Hit{
        .{ .path = "/etc/passwd", .line = 1, .column = 0, .text = "root" },
        .{ .path = "../secret.txt", .line = 2, .column = 0, .text = "secret" },
        .{ .path = "src/../escape.txt", .line = 3, .column = 0, .text = "escape" },
        .{ .path = "src/ok.zig", .line = 4, .column = 0, .text = "ok" },
    };
    const unscoped = try scope_grep_hits(arena, .{
        .hits = &raw_hits,
        .total = 4,
        .complete = true,
        .regex_error = null,
    }, "");
    try testing.expectEqual(@as(usize, 1), unscoped.hits.len);
    try testing.expectEqualStrings("src/ok.zig", unscoped.hits[0].path);

    const partial_scoped = try scope_grep_hits(arena, .{
        .hits = &raw_hits,
        .total = 25,
        .complete = false,
        .regex_error = null,
    }, "src/");
    try testing.expectEqual(@as(usize, 1), partial_scoped.hits.len);
    try testing.expectEqualStrings("ok.zig", partial_scoped.hits[0].path);
    try testing.expectEqual(@as(u64, 25), partial_scoped.total);
    try testing.expect(!partial_scoped.complete);
}

test "search backends: scoped dotted/hyphen/brace literals with ai_mode (YMIR_FFF_LIB)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.createDirPath(testing.io, "other");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "sub/sample.zig",
        .data = "const x = std.mem.eql;\nconst d = \"literal.dot\";\n" ++
            "const f = \"--flag\";\nconst b = \"{a,b}\";\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "other/ignore.zig",
        .data = "const x = std.mem.eql;\nconst d = \"literal.dot\";\n" ++
            "const f = \"--flag\";\nconst b = \"{a,b}\";\n",
    });

    var searcher = try test_searcher(root, .{
        .rg = "",
        .fff = .{ .override = library },
    });
    defer searcher.deinit();
    const sub_abs = try std.fs.path.join(arena, &.{ root, "sub" });
    const stop = Stop.after_ms(testing.io, null, 20_000);

    for ([_][]const u8{ "literal.dot", "std.mem", "--flag", "{a,b}" }) |lit| {
        const found = (try searcher.by_fff(
            arena,
            sub_abs,
            .{ .grep = .{ .pattern = lit, .literal = true, .ignore_case = false } },
            10,
            stop,
        )).?;
        try testing.expectEqual(@as(usize, 1), found.paths.len);
        try testing.expectEqualStrings("sample.zig", found.paths[0]);

        const g = (try searcher.grep_ex(
            arena,
            sub_abs,
            lit,
            .{ .mode = .plain, .limit = 10, .smart_case = false },
            stop,
        )).?;
        try testing.expect(g.complete);
        try testing.expectEqual(@as(usize, 1), g.hits.len);
        try testing.expectEqualStrings("sample.zig", g.hits[0].path);
    }

    // Scoped search_files with empty query must use glob constraint "<scope>/**" and return files.
    const listed = (try searcher.search_files(arena, sub_abs, "", 10, stop)).?;
    try testing.expectEqual(@as(usize, 1), listed.files.len);
    try testing.expectEqualStrings("sample.zig", listed.files[0].relative_path);
}
