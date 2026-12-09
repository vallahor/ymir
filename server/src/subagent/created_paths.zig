//! Per-run created paths and refs recorded in project.db (`created_path`).
//!
//! Every engine site that creates a per-run path or git branch records it after creation
//! succeeds; every engine site that removes a recorded path sets `removed_at`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const paths = @import("../platform/paths.zig");

pub const Db = sqlite.Db;

/// Maximum rows returned by one list read.
pub const ROWS_MAX: u32 = 1024;

pub const Error = sqlite.Error || store.OpenError || error{
    OutOfMemory,
    InvalidKind,
    InvalidRow,
};

/// Closed set of per-run artifact kinds tracked in `created_path`.
pub const Kind = enum {
    worktree,
    branch,
    run_folder,
    run_out,
    scratch,
    bundle,

    pub fn parse(text: []const u8) Error!Kind {
        return std.meta.stringToEnum(Kind, text) orelse error.InvalidKind;
    }
};

/// One row of the `created_path` table.
pub const Row = struct {
    run: []const u8 = "",
    kind: Kind = .worktree,
    path: []const u8 = "",
    created_at: i64 = 0,
    removed_at: ?i64 = null,
};

/// Ensures the `created_path` table and its index exist in `project.db`.
pub fn ensure(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.created_path, &refusal);
    try store.ensure(db, schema.in_place.created_path_run, &refusal);
}

fn table_exists(db: Db) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='created_path'",
    );
    defer stmt.finalize();
    return stmt.step();
}

/// Records a path or ref created by the engine for `run_id`.
/// Idempotent while open; re-opens the row if a previously removed path is created again.
pub fn record(
    db: Db,
    run_id: []const u8,
    kind: Kind,
    path: []const u8,
    now_ms: i64,
) Error!void {
    if (run_id.len == 0 or path.len == 0) return;
    try ensure(db);
    var stmt = try db.prepare(
        \\INSERT INTO created_path (run, kind, path, created_at, removed_at)
        \\ VALUES (?1, ?2, ?3, ?4, NULL)
        \\ ON CONFLICT(run, kind, path) DO UPDATE SET
        \\  created_at = CASE
        \\   WHEN created_path.removed_at IS NOT NULL THEN excluded.created_at
        \\   ELSE created_path.created_at
        \\  END,
        \\  removed_at = NULL
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_text(2, @tagName(kind));
    try stmt.bind_text(3, path);
    try stmt.bind_int(4, now_ms);
    _ = try stmt.step();
}

/// Marks a recorded path as removed at `now_ms`. Returns true when an open row was updated.
pub fn mark_removed(
    db: Db,
    run_id: []const u8,
    kind: Kind,
    path: []const u8,
    now_ms: i64,
) Error!bool {
    if (run_id.len == 0 or path.len == 0) return false;
    if (!try table_exists(db)) return false;
    var stmt = try db.prepare(
        \\UPDATE created_path SET removed_at = ?1
        \\ WHERE run = ?2 AND kind = ?3 AND path = ?4 AND removed_at IS NULL
    );
    defer stmt.finalize();
    try stmt.bind_int(1, now_ms);
    try stmt.bind_text(2, run_id);
    try stmt.bind_text(3, @tagName(kind));
    try stmt.bind_text(4, path);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Lists all open (`removed_at IS NULL`) created paths of `run_id` in creation order.
pub fn list_open(db: Db, arena: Allocator, run_id: []const u8) Error![]Row {
    if (run_id.len == 0) return &.{};
    if (!try table_exists(db)) return &.{};
    var stmt = try db.prepare(
        \\SELECT run, kind, path, created_at, removed_at FROM created_path
        \\ WHERE run = ?1 AND removed_at IS NULL
        \\ ORDER BY created_at, kind, path LIMIT ?2
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_int(2, ROWS_MAX);
    var rows: std.ArrayList(Row) = .empty;
    var count: u32 = 0;
    while (try stmt.step()) : (count += 1) {
        if (count >= ROWS_MAX) break;
        const kind = Kind.parse(stmt.column_text(1)) catch return error.InvalidRow;
        const removed_at: ?i64 = if (stmt.column_type(4) == .null) null else stmt.column_int(4);
        try rows.append(arena, .{
            .run = try arena.dupe(u8, stmt.column_text(0)),
            .kind = kind,
            .path = try arena.dupe(u8, stmt.column_text(2)),
            .created_at = stmt.column_int(3),
            .removed_at = removed_at,
        });
    }
    return rows.toOwnedSlice(arena);
}

/// Rewrites a leading `real_path(project_root)` prefix back to `project_root` so runner sites that
/// resolve the project root for sandbox grants record the same unresolved root form as host sites.
fn rebase_to_project_root(
    alloc: Allocator,
    io: Io,
    project_root: []const u8,
    path: []const u8,
) []const u8 {
    const real_root = paths.real_path(alloc, io, project_root) catch return path;
    if (std.mem.eql(u8, real_root, project_root)) return path;
    if (!std.mem.startsWith(u8, path, real_root)) return path;
    const rest = path[real_root.len..];
    if (rest.len == 0) return project_root;
    if (rest[0] != '/' and rest[0] != '\\') return path;
    return std.mem.concat(alloc, u8, &.{ project_root, rest }) catch path;
}

/// Opens `<project_root>/.ymir/local/project.db` when it exists and records one created path.
/// Intended for runner sites that do not hold a long-lived `project.db` handle.
pub fn record_in_project(
    io: Io,
    project_root: []const u8,
    run_id: []const u8,
    kind: Kind,
    path: []const u8,
    now_ms: i64,
) void {
    if (project_root.len == 0 or run_id.len == 0 or path.len == 0) return;
    var buf: [paths.PATH_BYTES_MAX * 4 + 128]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const alloc = fixed.allocator();
    const db_path = paths.project_file(
        alloc,
        paths.Os.native,
        project_root,
        .project_db,
    ) catch return;
    // Only write into an existing project.db so standalone tests stay clean.
    Io.Dir.cwd().access(io, db_path, .{}) catch return;
    const db_path_z = alloc.dupeSentinel(u8, db_path, 0) catch return;
    const record_path = if (kind == .branch)
        path
    else
        rebase_to_project_root(alloc, io, project_root, path);
    var refusal: store.Refusal = .{};
    var db = store.open(.project, db_path_z, .read_write, &refusal) catch |err| {
        std.log.warn("subagents: created_paths open for {s} failed: {t}", .{ run_id, err });
        return;
    };
    defer db.close();
    record(db, run_id, kind, record_path, now_ms) catch |err| {
        std.log.warn("subagents: created_paths record {t} for {s}: {t}", .{ kind, run_id, err });
    };
}
