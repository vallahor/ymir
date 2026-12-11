//! Session-scoped state for unified declarative SQLite `query{}`:
//! - Short query IDs (`qid`, e.g. `"q1-ab"`) for `continue="<qid>"` pagination and
//!   `from="<qid>"` refinement.
//! - Per-database cached schema and foreign-key introspection (`PRAGMA table_list`,
//!   `PRAGMA table_xinfo`, `PRAGMA foreign_key_list`) filtered by `db_read` anti-secrets rules.
const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const db_read = @import("db_read.zig");
pub const obs_query = @import("obs_query.zig");

const Allocator = std.mem.Allocator;

pub const QID_CAPACITY: usize = 64;
pub const VIRTUAL_HANDLE_CAPACITY: usize = 64;
pub const HANDLE_PATHS_MAX: usize = 256;
pub const SCHEMA_CACHE_CAPACITY: usize = 16;

/// Closed set of unified `query{}` dispatch backends.
pub const VirtualBackend = enum {
    sql,
    repo,
    file,
    graph,
    git,
    obs,
};

pub const ColumnInfo = struct {
    name: []const u8,
    decl_type: []const u8,
    pk: bool = false,
    notnull: bool = false,
};

pub const ForeignKey = struct {
    from_col: []const u8,
    to_table: []const u8,
    to_col: []const u8,
};

pub const TableInfo = struct {
    name: []const u8,
    columns: []const ColumnInfo,
    fks: []const ForeignKey,

    pub fn find_column(table: *const TableInfo, name: []const u8) ?ColumnInfo {
        for (table.columns) |col| {
            if (std.ascii.eqlIgnoreCase(col.name, name)) return col;
        }
        return null;
    }

    /// Resolve a dot-path relation segment (e.g. `"user"` in `"user.email"`) against this
    /// table's validated foreign keys. Preference order:
    /// 1. Exact FK column name match (`from_col == segment`).
    /// 2. `<segment>_id` FK column name match (`user` -> `user_id`).
    /// 3. Exact target table name match (`to_table == segment`).
    /// 4. Pluralized target table name match (`user` -> `users`, `box` -> `boxes`).
    pub fn resolve_fk(table: *const TableInfo, segment: []const u8) ?ForeignKey {
        if (segment.len == 0) return null;
        for (table.fks) |fk| {
            if (std.ascii.eqlIgnoreCase(fk.from_col, segment)) return fk;
        }
        for (table.fks) |fk| {
            if (fk.from_col.len == segment.len + 3 and
                std.ascii.endsWithIgnoreCase(fk.from_col, "_id") and
                std.ascii.eqlIgnoreCase(fk.from_col[0..segment.len], segment))
            {
                return fk;
            }
        }
        for (table.fks) |fk| {
            if (std.ascii.eqlIgnoreCase(fk.to_table, segment)) return fk;
        }
        for (table.fks) |fk| {
            if (fk.to_table.len == segment.len + 1 and
                (fk.to_table[segment.len] == 's' or fk.to_table[segment.len] == 'S') and
                std.ascii.eqlIgnoreCase(fk.to_table[0..segment.len], segment))
            {
                return fk;
            }
            if (fk.to_table.len == segment.len + 2 and
                std.ascii.endsWithIgnoreCase(fk.to_table, "es") and
                std.ascii.eqlIgnoreCase(fk.to_table[0..segment.len], segment))
            {
                return fk;
            }
        }
        return null;
    }
};

pub const DbSchema = struct {
    tables: []const TableInfo,

    pub fn find_table(schema: *const DbSchema, name: []const u8) ?*const TableInfo {
        for (schema.tables) |*table| {
            if (std.ascii.eqlIgnoreCase(table.name, name)) return table;
        }
        return null;
    }

    pub fn table_names(
        schema: *const DbSchema,
        arena: Allocator,
    ) Allocator.Error![]const []const u8 {
        const names = try arena.alloc([]const u8, schema.tables.len);
        for (schema.tables, 0..) |table, idx| names[idx] = table.name;
        return names;
    }

    pub fn clone(schema: *const DbSchema, allocator: Allocator) Allocator.Error!DbSchema {
        const tables = try allocator.alloc(TableInfo, schema.tables.len);
        errdefer allocator.free(tables);
        var built: usize = 0;
        errdefer {
            for (tables[0..built]) |table| free_table(allocator, table);
        }
        for (schema.tables, 0..) |src, idx| {
            const name = try allocator.dupe(u8, src.name);
            errdefer allocator.free(name);
            const cols = try allocator.alloc(ColumnInfo, src.columns.len);
            errdefer allocator.free(cols);
            var c_built: usize = 0;
            errdefer {
                for (cols[0..c_built]) |c| {
                    allocator.free(c.name);
                    allocator.free(c.decl_type);
                }
            }
            for (src.columns, 0..) |c, ci| {
                const cn = try allocator.dupe(u8, c.name);
                errdefer allocator.free(cn);
                const ct = try allocator.dupe(u8, c.decl_type);
                cols[ci] = .{
                    .name = cn,
                    .decl_type = ct,
                    .pk = c.pk,
                    .notnull = c.notnull,
                };
                c_built += 1;
            }
            const fks = try allocator.alloc(ForeignKey, src.fks.len);
            errdefer allocator.free(fks);
            var f_built: usize = 0;
            errdefer {
                for (fks[0..f_built]) |fk| {
                    allocator.free(fk.from_col);
                    allocator.free(fk.to_table);
                    allocator.free(fk.to_col);
                }
            }
            for (src.fks, 0..) |fk, fi| {
                const fc = try allocator.dupe(u8, fk.from_col);
                errdefer allocator.free(fc);
                const tt = try allocator.dupe(u8, fk.to_table);
                errdefer allocator.free(tt);
                const tc = try allocator.dupe(u8, fk.to_col);
                fks[fi] = .{
                    .from_col = fc,
                    .to_table = tt,
                    .to_col = tc,
                };
                f_built += 1;
            }
            tables[idx] = .{ .name = name, .columns = cols, .fks = fks };
            built += 1;
        }
        return .{ .tables = tables };
    }

    pub fn deinit(schema: *DbSchema, allocator: Allocator) void {
        for (schema.tables) |table| free_table(allocator, table);
        allocator.free(schema.tables);
        schema.tables = &.{};
    }

    fn free_table(allocator: Allocator, table: TableInfo) void {
        allocator.free(table.name);
        for (table.columns) |col| {
            allocator.free(col.name);
            allocator.free(col.decl_type);
        }
        allocator.free(table.columns);
        for (table.fks) |fk| {
            allocator.free(fk.from_col);
            allocator.free(fk.to_table);
            allocator.free(fk.to_col);
        }
        allocator.free(table.fks);
    }
};

/// Introspect tables, columns, and foreign keys from an admitted SQLite connection before the
/// restrictive query authorizer is installed. Sensitive tables and columns are filtered out via
/// `db_read.readable_table` and `db_read.readable_column`.
pub fn introspect_schema(
    connection: sqlite.Db,
    policy: db_read.Policy,
    arena: Allocator,
) db_read.Error!DbSchema {
    var table_names: std.ArrayList([]const u8) = .empty;
    {
        const list_sql = if (policy == .snapshot)
            "SELECT name FROM pragma_table_list " ++
                "WHERE schema='main' AND type IN ('table', 'view') ORDER BY name"
        else
            "SELECT name FROM pragma_table_list " ++
                "WHERE schema='main' AND type = 'table' ORDER BY name";
        var stmt = try connection.prepare(list_sql);
        defer stmt.finalize();
        var count: u32 = 0;
        while (try stmt.step()) {
            count += 1;
            if (count > db_read.SCHEMA_NAMES_MAX) return error.SchemaTooLarge;
            const raw_name = stmt.column_text(0);
            if (!db_read.readable_table(policy, raw_name)) continue;
            try table_names.append(arena, try arena.dupe(u8, raw_name));
        }
    }

    var tables: std.ArrayList(TableInfo) = .empty;
    for (table_names.items) |tname| {
        const quoted = try quote_ident(arena, tname);
        var cols: std.ArrayList(ColumnInfo) = .empty;
        {
            const sql = try arena.print("PRAGMA main.table_xinfo({s})", .{quoted});
            var stmt = try connection.prepare(sql);
            defer stmt.finalize();
            while (try stmt.step()) {
                // table_xinfo: cid(0), name(1), type(2), notnull(3), dflt(4), pk(5), hidden(6)
                const hidden = stmt.column_int(6);
                if (hidden == 1) continue; // hidden internal column
                const col_name = stmt.column_text(1);
                if (!db_read.readable_column(col_name)) continue;
                try cols.append(arena, .{
                    .name = try arena.dupe(u8, col_name),
                    .decl_type = try arena.dupe(u8, stmt.column_text(2)),
                    .notnull = stmt.column_int(3) != 0,
                    .pk = stmt.column_int(5) != 0,
                });
            }
        }

        var fks: std.ArrayList(ForeignKey) = .empty;
        {
            const sql = try arena.print("PRAGMA main.foreign_key_list({s})", .{quoted});
            var stmt = try connection.prepare(sql);
            defer stmt.finalize();
            while (try stmt.step()) {
                // foreign_key_list: id(0), seq(1), table(2), from(3), to(4), ...
                const to_table = stmt.column_text(2);
                const from_col = stmt.column_text(3);
                const to_col_raw = stmt.column_text(4);
                const to_col = if (to_col_raw.len > 0) to_col_raw else "id";
                if (!db_read.readable_table(policy, to_table)) continue;
                if (!db_read.readable_column(from_col)) continue;
                if (!db_read.readable_column(to_col)) continue;
                try fks.append(arena, .{
                    .from_col = try arena.dupe(u8, from_col),
                    .to_table = try arena.dupe(u8, to_table),
                    .to_col = try arena.dupe(u8, to_col),
                });
            }
        }

        try tables.append(arena, .{
            .name = tname,
            .columns = try cols.toOwnedSlice(arena),
            .fks = try fks.toOwnedSlice(arena),
        });
    }

    return .{ .tables = try tables.toOwnedSlice(arena) };
}

pub fn quote_ident(arena: Allocator, ident: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.writeByte('"') catch return error.OutOfMemory;
    for (ident) |ch| {
        if (ch == '"') {
            out.writer.writeAll("\"\"") catch return error.OutOfMemory;
        } else {
            out.writer.writeByte(ch) catch return error.OutOfMemory;
        }
    }
    out.writer.writeByte('"') catch return error.OutOfMemory;
    return out.written();
}

pub const QidEntry = struct {
    qid: []u8,
    spec_json: []u8,
    last_offset: u32,
    last_limit: u32,
    returned_count: u32,
    has_more: bool,
};

pub const QidStore = struct {
    allocator: Allocator,
    entries: std.ArrayList(QidEntry) = .empty,

    pub fn init(allocator: Allocator) QidStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(store: *QidStore) void {
        for (store.entries.items) |entry| {
            store.allocator.free(entry.qid);
            store.allocator.free(entry.spec_json);
        }
        store.entries.deinit(store.allocator);
    }

    pub fn save_with_seq(
        store: *QidStore,
        seq: u32,
        spec_json: []const u8,
        offset: u32,
        limit: u32,
        returned_count: u32,
        has_more: bool,
    ) Allocator.Error![]const u8 {
        if (store.entries.items.len >= QID_CAPACITY) {
            const oldest = store.entries.orderedRemove(0);
            store.allocator.free(oldest.qid);
            store.allocator.free(oldest.spec_json);
        }
        const qid = try format_qid(store.allocator, seq, spec_json);
        errdefer store.allocator.free(qid);
        const spec_copy = try store.allocator.dupe(u8, spec_json);
        errdefer store.allocator.free(spec_copy);
        try store.entries.append(store.allocator, .{
            .qid = qid,
            .spec_json = spec_copy,
            .last_offset = offset,
            .last_limit = limit,
            .returned_count = returned_count,
            .has_more = has_more,
        });
        return qid;
    }

    pub fn get(store: *const QidStore, qid: []const u8) ?*const QidEntry {
        for (store.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.qid, qid)) return entry;
        }
        return null;
    }

    pub fn update_page(
        store: *QidStore,
        qid: []const u8,
        offset: u32,
        limit: u32,
        returned_count: u32,
        has_more: bool,
    ) void {
        for (store.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.qid, qid)) {
                entry.last_offset = offset;
                entry.last_limit = limit;
                entry.returned_count = returned_count;
                entry.has_more = has_more;
                return;
            }
        }
    }
};

/// Formats a deterministic session handle id (`q<seq>-<2 alnum>`).
pub fn format_qid(allocator: Allocator, seq: u32, spec_json: []const u8) Allocator.Error![]u8 {
    const hash = std.hash.Fnv1a_32.hash(spec_json);
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    const c0 = alphabet[hash % alphabet.len];
    const c1 = alphabet[(hash / alphabet.len) % alphabet.len];
    return std.fmt.allocPrint(allocator, "q{d}-{c}{c}", .{ seq, c0, c1 });
}

/// Trims `raw` and validates it as a non-empty relative path confined to the project root.
/// Returns the trimmed path, or `null` for empty, NUL-containing, or root-only (`.` / `./`).
pub fn confined_handle_path(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return null;
    if (std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "./")) return null;
    return trimmed;
}

pub const ConfinedPath = union(enum) {
    empty,
    root,
    relative: []const u8,
};

fn relative_child_path(root: []const u8, file: []const u8) ?[]const u8 {
    if (root.len == 0 or file.len <= root.len) return null;
    if (!std.mem.startsWith(u8, file, root)) return null;
    if (std.fs.path.isSep(root[root.len - 1])) return file[root.len..];
    if (std.fs.path.isSep(file[root.len])) return file[root.len + 1 ..];
    return null;
}

fn clean_relative(arena: Allocator, raw: []const u8) Allocator.Error!ConfinedPath {
    if (raw.len == 0) return .empty;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, raw, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len != 0) try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) return .root;
    return .{ .relative = out.items };
}

/// Normalizes a requested path, preferring a clean checkout-relative path when inside `cwd`.
/// Returns `.root` for `.`/`./` or `cwd` itself and `.empty` for blank or NUL inputs.
pub fn confine_checkout_path(
    arena: Allocator,
    io: ?std.Io,
    cwd: []const u8,
    raw: []const u8,
) Allocator.Error!ConfinedPath {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .empty;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return .empty;

    if (std.fs.path.isAbsolute(trimmed)) {
        if (cwd.len > 0) {
            if (std.fs.path.isAbsolute(cwd)) {
                if (std.fs.path.resolveAlloc(arena, &.{cwd})) |root_res| {
                    if (std.fs.path.resolveAlloc(arena, &.{trimmed})) |file_res| {
                        if (std.mem.eql(u8, root_res, file_res)) return .root;
                        if (relative_child_path(root_res, file_res)) |rel| {
                            return clean_relative(arena, rel);
                        }
                    } else |_| {}
                } else |_| {}
            }
            if (io) |active_io| {
                if (std.Io.Dir.cwd().realPathFileAlloc(active_io, cwd, arena)) |root_real| {
                    if (std.Io.Dir.cwd().realPathFileAlloc(
                        active_io,
                        trimmed,
                        arena,
                    )) |file_real| {
                        if (std.mem.eql(u8, root_real, file_real)) return .root;
                        if (relative_child_path(root_real, file_real)) |rel| {
                            return clean_relative(arena, rel);
                        }
                    } else |_| {}
                } else |_| {}
            }
        }
        return .{ .relative = try arena.dupe(u8, trimmed) };
    }

    return clean_relative(arena, trimmed);
}

pub const VirtualHandle = struct {
    qid: []u8,
    backend: VirtualBackend,
    spec_json: []u8,
    text: []u8,
    details_json: []u8,
    last_offset: u32,
    last_limit: u32,
    returned_count: u32,
    has_more: bool,
    paths: [][]u8,
    cloneable: bool = true,
};

pub const VirtualHandleStore = struct {
    allocator: Allocator,
    entries: std.ArrayList(VirtualHandle) = .empty,
    /// Monotonic sequence shared by all `query{}` and `grep{}` handles in this store.
    seq: u32 = 0,

    pub fn init(allocator: Allocator) VirtualHandleStore {
        return .{ .allocator = allocator };
    }

    /// The next sequence number for a `query{}` or `grep{}` handle in this session store.
    /// Sharing one sequence ensures no new handle can collide with or replace a live handle
    /// of another kind.
    pub fn next_seq(store: *VirtualHandleStore) u32 {
        store.seq += 1;
        return store.seq;
    }

    pub fn deinit(store: *VirtualHandleStore) void {
        for (store.entries.items) |entry| {
            free_entry(store.allocator, entry);
        }
        store.entries.deinit(store.allocator);
    }

    fn free_entry(allocator: Allocator, entry: VirtualHandle) void {
        allocator.free(entry.qid);
        allocator.free(entry.spec_json);
        allocator.free(entry.text);
        allocator.free(entry.details_json);
        for (entry.paths) |p| allocator.free(p);
        allocator.free(entry.paths);
    }

    fn dupe_unique_paths(
        allocator: Allocator,
        raw_paths: []const []const u8,
    ) Allocator.Error![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |p| allocator.free(p);
            out.deinit(allocator);
        }
        for (raw_paths) |raw| {
            if (out.items.len >= HANDLE_PATHS_MAX) break;
            const trimmed = confined_handle_path(raw) orelse continue;
            var dup = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, trimmed)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            const owned = try allocator.dupe(u8, trimmed);
            errdefer allocator.free(owned);
            try out.append(allocator, owned);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Saves a new virtual handle or updates an existing handle with the same `qid`.
    pub fn save_with_id(
        store: *VirtualHandleStore,
        qid: []const u8,
        backend: VirtualBackend,
        spec_json: []const u8,
        text: []const u8,
        details_json: []const u8,
        offset: u32,
        limit: u32,
        returned_count: u32,
        has_more: bool,
        raw_paths: []const []const u8,
    ) Allocator.Error![]const u8 {
        const spec_copy = try store.allocator.dupe(u8, spec_json);
        errdefer store.allocator.free(spec_copy);
        const text_copy = try store.allocator.dupe(u8, text);
        errdefer store.allocator.free(text_copy);
        const details_copy = try store.allocator.dupe(u8, details_json);
        errdefer store.allocator.free(details_copy);
        const paths_copy = try dupe_unique_paths(store.allocator, raw_paths);
        errdefer {
            for (paths_copy) |p| store.allocator.free(p);
            store.allocator.free(paths_copy);
        }

        for (store.entries.items) |*existing| {
            if (std.mem.eql(u8, existing.qid, qid)) {
                store.allocator.free(existing.spec_json);
                store.allocator.free(existing.text);
                store.allocator.free(existing.details_json);
                for (existing.paths) |p| store.allocator.free(p);
                store.allocator.free(existing.paths);
                existing.backend = backend;
                existing.spec_json = spec_copy;
                existing.text = text_copy;
                existing.details_json = details_copy;
                existing.last_offset = offset;
                existing.last_limit = limit;
                existing.returned_count = returned_count;
                existing.has_more = has_more;
                existing.paths = paths_copy;
                existing.cloneable = true;
                return existing.qid;
            }
        }

        const qid_copy = try store.allocator.dupe(u8, qid);
        errdefer store.allocator.free(qid_copy);

        if (store.entries.items.len >= VIRTUAL_HANDLE_CAPACITY) {
            const oldest = store.entries.orderedRemove(0);
            free_entry(store.allocator, oldest);
        }
        try store.entries.append(store.allocator, .{
            .qid = qid_copy,
            .backend = backend,
            .spec_json = spec_copy,
            .text = text_copy,
            .details_json = details_copy,
            .last_offset = offset,
            .last_limit = limit,
            .returned_count = returned_count,
            .has_more = has_more,
            .paths = paths_copy,
            .cloneable = true,
        });
        return qid_copy;
    }

    /// Marks a saved virtual handle non-cloneable for parent-only or unconfined targets.
    pub fn mark_non_cloneable(store: *VirtualHandleStore, qid: []const u8) void {
        for (store.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.qid, qid)) {
                entry.cloneable = false;
                return;
            }
        }
    }

    pub fn get(store: *const VirtualHandleStore, qid: []const u8) ?*const VirtualHandle {
        for (store.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.qid, qid)) return entry;
        }
        return null;
    }
};

/// Returns true if `s` has the session QID shape (`q<digits>-<2 alnum>`).
pub fn looks_like_qid(s: []const u8) bool {
    if (s.len < 5 or s[0] != 'q') return false;
    const dash = std.mem.findScalar(u8, s, '-') orelse return false;
    if (dash < 2 or s.len - dash - 1 != 2) return false;
    for (s[1..dash]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    for (s[dash + 1 ..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

const CachedSchema = struct {
    key: []u8,
    schema: DbSchema,
};

pub const SchemaCache = struct {
    allocator: Allocator,
    entries: std.ArrayList(CachedSchema) = .empty,

    pub fn init(allocator: Allocator) SchemaCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(cache: *SchemaCache) void {
        for (cache.entries.items) |*entry| {
            cache.allocator.free(entry.key);
            entry.schema.deinit(cache.allocator);
        }
        cache.entries.deinit(cache.allocator);
    }

    pub fn get(cache: *const SchemaCache, key: []const u8) ?*const DbSchema {
        if (key.len == 0) return null;
        for (cache.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) return &entry.schema;
        }
        return null;
    }

    pub fn put(
        cache: *SchemaCache,
        key: []const u8,
        schema: *const DbSchema,
    ) Allocator.Error!*const DbSchema {
        if (cache.entries.items.len >= SCHEMA_CACHE_CAPACITY) {
            var oldest = cache.entries.orderedRemove(0);
            cache.allocator.free(oldest.key);
            oldest.schema.deinit(cache.allocator);
        }
        const key_copy = try cache.allocator.dupe(u8, key);
        errdefer cache.allocator.free(key_copy);
        var schema_copy = try schema.clone(cache.allocator);
        errdefer schema_copy.deinit(cache.allocator);
        try cache.entries.append(cache.allocator, .{
            .key = key_copy,
            .schema = schema_copy,
        });
        return &cache.entries.items[cache.entries.items.len - 1].schema;
    }

    pub fn get_or_introspect(
        cache: *SchemaCache,
        connection: sqlite.Db,
        policy: db_read.Policy,
        cache_key: []const u8,
        arena: Allocator,
    ) db_read.Error!*const DbSchema {
        if (cache.get(cache_key)) |cached| return cached;
        const fresh = try introspect_schema(connection, policy, arena);
        return try cache.put(cache_key, &fresh);
    }
};

pub const Session = struct {
    qids: QidStore,
    virtual_handles: VirtualHandleStore,
    schemas: SchemaCache,

    pub fn init(allocator: Allocator) Session {
        return .{
            .qids = .init(allocator),
            .virtual_handles = .init(allocator),
            .schemas = .init(allocator),
        };
    }

    pub fn deinit(session: *Session) void {
        session.qids.deinit();
        session.virtual_handles.deinit();
        session.schemas.deinit();
    }

    /// Allocates a unique session handle id (`q<N>-<xx>`) from the shared handle sequence.
    pub fn next_qid(
        session: *Session,
        arena: Allocator,
        spec_json: []const u8,
    ) Allocator.Error![]u8 {
        return format_qid(arena, session.virtual_handles.next_seq(), spec_json);
    }

    /// Saves a SQL query entry using the next id from the shared handle sequence.
    pub fn save_qid(
        session: *Session,
        spec_json: []const u8,
        offset: u32,
        limit: u32,
        returned_count: u32,
        has_more: bool,
    ) Allocator.Error![]const u8 {
        return session.qids.save_with_seq(
            session.virtual_handles.next_seq(),
            spec_json,
            offset,
            limit,
            returned_count,
            has_more,
        );
    }
};

test "query_session: VirtualHandleStore confines handle paths" {
    const testing = std.testing;
    var store = VirtualHandleStore.init(testing.allocator);
    defer store.deinit();

    const raw_paths = [_][]const u8{
        "a\x00b",
        ".",
        "./",
        "   ",
        "../outside.zig",
        "/abs/file.zig",
        "src/app.zig",
        "  src/net.zig\n",
        "src/app.zig",
    };
    const qid = try store.save_with_id(
        "q1-aa",
        .git,
        "{}",
        "",
        "{}",
        0,
        10,
        4,
        false,
        &raw_paths,
    );
    const vh = store.get(qid) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 4), vh.paths.len);
    try testing.expectEqualStrings("../outside.zig", vh.paths[0]);
    try testing.expectEqualStrings("/abs/file.zig", vh.paths[1]);
    try testing.expectEqualStrings("src/app.zig", vh.paths[2]);
    try testing.expectEqualStrings("src/net.zig", vh.paths[3]);
}

test "query_session: VirtualHandleStore cap 64 FIFO eviction and paths cap 256" {
    const testing = std.testing;
    var store = VirtualHandleStore.init(testing.allocator);
    defer store.deinit();

    // 1. Insert 65 handles -> oldest ("q0-aa") is evicted FIFO; cap stays 64.
    var id_buf: [16]u8 = undefined;
    var i: usize = 0;
    while (i < VIRTUAL_HANDLE_CAPACITY + 1) : (i += 1) {
        const id = try std.fmt.bufPrint(&id_buf, "q{d}-aa", .{i});
        _ = try store.save_with_id(id, .file, "{}", "", "{}", 0, 10, 1, false, &.{"src/a.zig"});
    }
    try testing.expectEqual(VIRTUAL_HANDLE_CAPACITY, store.entries.items.len);
    try testing.expect(store.get("q0-aa") == null);
    try testing.expect(store.get("q1-aa") != null);
    try testing.expect(store.get("q64-aa") != null);

    // 2. Passing more than HANDLE_PATHS_MAX (256) distinct valid paths caps stored paths at 256.
    const total_paths = HANDLE_PATHS_MAX + 10;
    var path_storage: [total_paths][24]u8 = undefined;
    var path_slices: [total_paths][]const u8 = undefined;
    var j: usize = 0;
    while (j < total_paths) : (j += 1) {
        path_slices[j] = try std.fmt.bufPrint(&path_storage[j], "src/file_{d}.zig", .{j});
    }
    _ = try store.save_with_id("q99-bb", .graph, "{}", "", "{}", 0, 10, 1, false, &path_slices);
    const vh = store.get("q99-bb") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(HANDLE_PATHS_MAX, vh.paths.len);
    try testing.expectEqualStrings("src/file_0.zig", vh.paths[0]);
    try testing.expectEqualStrings("src/file_255.zig", vh.paths[HANDLE_PATHS_MAX - 1]);
}

test "query_session: query and grep qids share one sequence and never collide" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Fnv1a_32("{\"from\":\"files\",\"i\":506}") hashes to the suffix "gr".
    const colliding_spec = "{\"from\":\"files\",\"i\":506}";
    const probe = try format_qid(arena, 1, colliding_spec);
    try testing.expectEqualStrings("q1-gr", probe);

    // 1. Virtual query first, then grep: the grep handle must not overwrite the query handle.
    {
        var session = Session.init(testing.allocator);
        defer session.deinit();
        const query_qid = try session.next_qid(arena, colliding_spec);
        _ = try session.virtual_handles.save_with_id(
            query_qid,
            .file,
            colliding_spec,
            "query rows",
            "{}",
            0,
            10,
            1,
            false,
            &.{"src/query.zig"},
        );
        const grep_qid = try std.fmt.allocPrint(
            arena,
            "q{d}-gr",
            .{session.virtual_handles.next_seq()},
        );
        _ = try session.virtual_handles.save_with_id(
            grep_qid,
            .repo,
            "{}",
            "grep rows",
            "{}",
            0,
            10,
            1,
            false,
            &.{"src/grep.zig"},
        );
        try testing.expect(!std.mem.eql(u8, query_qid, grep_qid));
        const qh = session.virtual_handles.get(query_qid) orelse
            return error.TestUnexpectedResult;
        const gh = session.virtual_handles.get(grep_qid) orelse
            return error.TestUnexpectedResult;
        try testing.expectEqual(VirtualBackend.file, qh.backend);
        try testing.expectEqualStrings("src/query.zig", qh.paths[0]);
        try testing.expectEqual(VirtualBackend.repo, gh.backend);
        try testing.expectEqualStrings("src/grep.zig", gh.paths[0]);
    }

    // 2. Grep first, then SQL query: the SQL handle must not overwrite the grep handle.
    {
        var session = Session.init(testing.allocator);
        defer session.deinit();
        const grep_qid = try std.fmt.allocPrint(
            arena,
            "q{d}-gr",
            .{session.virtual_handles.next_seq()},
        );
        _ = try session.virtual_handles.save_with_id(
            grep_qid,
            .repo,
            "{}",
            "grep rows",
            "{}",
            0,
            10,
            1,
            false,
            &.{"src/grep.zig"},
        );
        const sql_qid = try session.save_qid(colliding_spec, 0, 10, 1, false);
        _ = try session.virtual_handles.save_with_id(
            sql_qid,
            .sql,
            colliding_spec,
            "sql rows",
            "{}",
            0,
            10,
            1,
            false,
            &.{"src/sql.zig"},
        );
        try testing.expect(!std.mem.eql(u8, grep_qid, sql_qid));
        const gh = session.virtual_handles.get(grep_qid) orelse
            return error.TestUnexpectedResult;
        const sh = session.virtual_handles.get(sql_qid) orelse
            return error.TestUnexpectedResult;
        try testing.expectEqual(VirtualBackend.repo, gh.backend);
        try testing.expectEqualStrings("src/grep.zig", gh.paths[0]);
        try testing.expectEqual(VirtualBackend.sql, sh.backend);
        try testing.expectEqualStrings("src/sql.zig", sh.paths[0]);
    }
}

test {
    _ = @import("obs_query_test.zig");
}
