//! Native Zig Module Dependency & Call Graph Virtual Tables (`imports`, `callers`).
//! Zero external processes: extracts cross-language imports and call sites via
//! `syntax/universal.zig` (Tree-sitter + `line_finder` fallback), enforces strict path
//! supports `where`/`select`/`group`/`agg`/`order`/`limit`
//! for reverse dependencies, fan-in, fan-out, and module edges, and renders TOON 4.4 / `fx2`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const universal = @import("../syntax/universal.zig");
const ts = @import("../syntax/ts.zig");
const Stop = @import("../search/stop.zig");
const code_ir = @import("../code_ir/root.zig");
const file_query = @import("file_query.zig");
const query_next = @import("query_next.zig");
const repo_query = @import("repo_query.zig");
const TestScope = @import("test_scope.zig");
const grammars = @import("../syntax/grammars.zig");
const Finder = @import("finder.zig");
const ModuleRoots = @import("ModuleRoots.zig");
const tree_module = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Highlighter = @import("../syntax/highlight.zig").Highlighter;
const import_config = @import("../syntax/import_config.zig");

pub const CellValue = file_query.CellValue;
pub const Row = file_query.Row;
pub const Bounds = file_query.Bounds;

/// The CodeIr buffers of a checkout for one call (the scout's store, design §7.6): a file
/// whose buffer it gives is read from the buffer, not parsed. Workers call it at the same
/// time, each with its own slot below `WORKERS_MAX`.
pub const IrSource = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// Read both: the parsed rows answer, and each file's differing CodeIr rows are noted.
    shadow: bool = false,

    pub const WORKERS_MAX: u32 = GRAPH_WORKERS_MAX;

    pub const VTable = struct {
        /// The buffer of `content` at `path`, in `arena`; null: parse the file. `stamp`: the
        /// file stamp of `content` when known, so a cache matches by it.
        buffer: *const fn (
            context: *anyopaque,
            worker: u32,
            arena: Allocator,
            path: []const u8,
            content: []const u8,
            stamp: ?tree_module.FileStamp,
            stop: ?Stop,
        ) ?[]align(8) const u8,
        /// `shadow`: one compared file and its differing rows.
        note_shadow: *const fn (context: *anyopaque, diffs: u32) void,
    };

    pub fn note_shadow(source: IrSource, diffs: u32) void {
        assert_shadow(source.shadow);
        source.vtable.note_shadow(source.context, diffs);
    }

    fn assert_shadow(shadow: bool) void {
        std.debug.assert(shadow);
    }

    pub fn buffer(
        source: IrSource,
        worker: u32,
        arena: Allocator,
        path: []const u8,
        content: []const u8,
        stamp: ?tree_module.FileStamp,
        stop: ?Stop,
    ) ?[]align(8) const u8 {
        std.debug.assert(worker < WORKERS_MAX);
        const vtable = source.vtable;
        return vtable.buffer(source.context, worker, arena, path, content, stamp, stop);
    }
};
pub const QueryResult = file_query.QueryResult;

/// Closed set of dependency/call graph virtual tables.
pub const GraphTable = enum {
    imports,
    callers,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(GraphTable).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};
/// Closed set of entities accepted by `symbols{into=...}`.
pub const IntoKind = enum {
    none,
    calls,
    callers,
    imports,
    refs,
};
/// Script-scoped cache for `symbols{into=...}` scans so multiple branches over the same
/// `into=` root (e.g. several `:agg(...)` / `:count()` calls in one script) scan once.
pub const IntoCache = struct {
    const ENTRIES_MAX: usize = 8;
    /// Missing symbols remembered per entry; the oldest drops first.
    pub const ZERO_HINTS_MAX: usize = 32;

    /// A symbol known to give zero rows over the cached scan, with its footer hint ("" = none).
    const ZeroHint = struct {
        sym: []const u8,
        hint: []const u8,
    };

    const Entry = struct {
        into: []const u8,
        into_kind: IntoKind,
        scope_hash: u64,
        name_filter_hash: u64,
        name_filter: []const []const u8,
        records: []const IntoRecord,
        files_scanned: usize,
        truncated: bool,
        note: []const u8,
        zero_hints: std.ArrayList(ZeroHint),

        fn zero_hint_for(self: *const Entry, sym: []const u8) ?[]const u8 {
            for (self.zero_hints.items) |z| {
                if (std.mem.eql(u8, z.sym, sym)) return z.hint;
            }
            return null;
        }
    };

    arena: std.heap.ArenaAllocator,
    entries: [ENTRIES_MAX]Entry = undefined,
    count: usize = 0,

    pub fn init(gpa: Allocator) IntoCache {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *IntoCache) void {
        self.arena.deinit();
        self.count = 0;
    }

    pub fn clear(self: *IntoCache) void {
        _ = self.arena.reset(.free_all);
        self.count = 0;
    }

    fn find_exact(
        self: *const IntoCache,
        into: []const u8,
        into_kind: IntoKind,
        scope_hash: u64,
        name_filter_hash: u64,
        name_filter: []const []const u8,
    ) ?usize {
        for (self.entries[0..self.count], 0..) |*entry, i| {
            if (entry.into_kind == into_kind and
                entry.scope_hash == scope_hash and
                entry.name_filter_hash == name_filter_hash and
                std.mem.eql(u8, entry.into, into) and
                string_slices_eql(entry.name_filter, name_filter))
            {
                return i;
            }
        }
        return null;
    }

    fn lookup(
        self: *const IntoCache,
        into: []const u8,
        into_kind: IntoKind,
        scope_hash: u64,
        name_filter_hash: u64,
        name_filter: []const []const u8,
    ) ?*const Entry {
        if (self.find_exact(into, into_kind, scope_hash, name_filter_hash, name_filter)) |i| {
            return &self.entries[i];
        }
        if (name_filter.len > 0) {
            for (self.entries[0..self.count]) |*entry| {
                if (entry.into_kind == into_kind and
                    entry.scope_hash == scope_hash and
                    entry.name_filter.len == 0 and
                    !entry.truncated and
                    std.mem.eql(u8, entry.into, into))
                {
                    return entry;
                }
            }
        }
        return null;
    }

    fn put(
        self: *IntoCache,
        into: []const u8,
        into_kind: IntoKind,
        scope_hash: u64,
        name_filter_hash: u64,
        name_filter: []const []const u8,
        records: []const IntoRecord,
        files_scanned: usize,
        truncated: bool,
        note: []const u8,
        zero_computed: bool,
        zero_sym: []const u8,
        zero_hint: []const u8,
    ) Allocator.Error!void {
        // Same key: the scan is the same, so only remember the new missing symbol. A duplicate
        // entry would hide behind the first match and evict warm entries.
        if (self.find_exact(into, into_kind, scope_hash, name_filter_hash, name_filter)) |i| {
            if (zero_computed) try self.add_zero_hint(&self.entries[i], zero_sym, zero_hint);
            return;
        }
        if (self.count >= ENTRIES_MAX) self.clear();
        const alloc = self.arena.allocator();
        const cloned_records = try clone_records(alloc, records);
        const cloned_filter = try alloc.alloc([]const u8, name_filter.len);
        for (name_filter, cloned_filter) |n, *slot| slot.* = try alloc.dupe(u8, n);
        var entry: Entry = .{
            .into = try alloc.dupe(u8, into),
            .into_kind = into_kind,
            .scope_hash = scope_hash,
            .name_filter_hash = name_filter_hash,
            .name_filter = cloned_filter,
            .records = cloned_records,
            .files_scanned = files_scanned,
            .truncated = truncated,
            .note = try alloc.dupe(u8, note),
            .zero_hints = .empty,
        };
        if (zero_computed) try self.add_zero_hint(&entry, zero_sym, zero_hint);
        self.entries[self.count] = entry;
        self.count += 1;
    }

    fn add_zero_hint(
        self: *IntoCache,
        entry: *Entry,
        sym: []const u8,
        hint: []const u8,
    ) Allocator.Error!void {
        if (entry.zero_hint_for(sym) != null) return;
        const alloc = self.arena.allocator();
        const item: ZeroHint = .{
            .sym = try alloc.dupe(u8, sym),
            .hint = try alloc.dupe(u8, hint),
        };
        if (entry.zero_hints.items.len >= ZERO_HINTS_MAX) _ = entry.zero_hints.orderedRemove(0);
        try entry.zero_hints.append(alloc, item);
    }
};

fn clone_cell(alloc: Allocator, val: CellValue) Allocator.Error!CellValue {
    return switch (val) {
        .null => .null,
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        .list => |items| blk: {
            const dup = try alloc.alloc(CellValue, items.len);
            for (items, dup) |item, *slot| slot.* = try clone_cell(alloc, item);
            break :blk .{ .list = dup };
        },
    };
}

fn clone_records(
    alloc: Allocator,
    records: []const IntoRecord,
) Allocator.Error![]const IntoRecord {
    const out = try alloc.alloc(IntoRecord, records.len);
    var source_path: []const u8 = "";
    var path: []const u8 = "";
    for (records, out) |src, *dst| {
        // The records of one file follow each other and hold one path.
        if (src.path.ptr != source_path.ptr or src.path.len != source_path.len) {
            source_path = src.path;
            path = try alloc.dupe(u8, src.path);
        }
        dst.* = src;
        dst.path = path;
        dst.target = if (src.target) |target| try alloc.dupe(u8, target) else null;
        dst.target_path = try alloc.dupe(u8, src.target_path);
        dst.name = try alloc.dupe(u8, src.name);
        dst.enclosing = try alloc.dupe(u8, src.enclosing);
        dst.enclosing_type = try alloc.dupe(u8, src.enclosing_type);
        dst.text = try alloc.dupe(u8, src.text);
        dst.resolved_callee = try alloc.dupe(u8, src.resolved_callee);
        dst.resolved_path = try alloc.dupe(u8, src.resolved_path);
    }
    return out;
}

fn compute_into_scope_hash(req: QueryRequest) u64 {
    var h = std.hash.Wyhash.init(0x796d_6972_696e_746f);
    h.update(&.{ @backingInt(req.table), @backingInt(req.into_kind), @backingInt(req.test_use) });
    h.update(&.{@intFromBool(req.full)});
    if (req.tree) |t| {
        h.update(t.checkout);
        h.update(&.{0});
    }
    h.update(req.path);
    h.update(&.{0});
    for (req.roots) |r| {
        h.update(r);
        h.update(&.{0});
    }
    h.update(&.{1});
    for (req.files) |f| {
        h.update(f);
        h.update(&.{0});
    }
    h.update(&.{2});
    h.update(req.glob);
    h.update(&.{0});
    h.update(req.lang);
    h.update(&.{0});
    h.update(req.callee);
    h.update(&.{0});
    for (req.callees) |c| {
        h.update(c);
        h.update(&.{0});
    }
    return h.final();
}

const CanonicalNameFilter = struct {
    names: []const []const u8 = &.{},
    hash: u64 = 0,
};

fn string_slices_eql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |sa, sb| {
        if (!std.mem.eql(u8, sa, sb)) return false;
    }
    return true;
}

fn str_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn canonicalize_name_filter(
    arena: Allocator,
    pf: CalleePrefilter,
) Allocator.Error!CanonicalNameFilter {
    if (!pf.exact_for_ast or pf.needles.len == 0) return .{};
    const sorted = try arena.dupe([]const u8, pf.needles);
    std.mem.sort([]const u8, sorted, {}, str_less_than);
    var unique_len: usize = 0;
    for (sorted) |item| {
        if (unique_len > 0 and std.mem.eql(u8, sorted[unique_len - 1], item)) continue;
        sorted[unique_len] = item;
        unique_len += 1;
    }
    const unique = sorted[0..unique_len];
    var h = std.hash.Wyhash.init(0x6e61_6d65_6669_6c74);
    h.update(std.mem.asBytes(&unique.len));
    for (unique) |n| {
        h.update(n);
        h.update(&.{0});
    }
    const digest = h.final();
    return .{
        .names = unique,
        .hash = if (digest == 0) 1 else digest,
    };
}

/// What proves that a call goes into the folder or file of `into`.
pub const Via = enum {
    /// The resolver gives a file under `into` for the callee: by an import, or its own file.
    import,
    /// The receiver has a declared type that resolves into `into`, and the type has the method.
    type,
    /// The head of the chain makes a type under `into` that has the method.
    chain,
    /// Only `into` defines the name in the repository.
    name,
    /// No syntax tree gave the call; not proved.
    text,
};

/// The columns of each graph table, for `where`, `select` and `schema=true`.
pub fn table_columns(table: GraphTable) []const []const u8 {
    return switch (table) {
        .imports => &.{
            "path",   "line",       "target", "alias",        "kind",        "resolved_path",
            "module", "test_block", "dir",    "resolved_dir", "is_external",
        },
        .callers => &.{
            "path",       "line",    "enclosing", "callee",
            "test_block", "snippet", "text",      "dir",
        },
    };
}

pub fn is_graph_table(name: []const u8) bool {
    return std.meta.stringToEnum(GraphTable, name) != null;
}

pub const QueryRequest = struct {
    table: GraphTable,
    path: []const u8 = ".",
    /// The folders, files or globs of a `path` list. When non-empty, `path` is not read.
    roots: []const []const u8 = &.{},
    /// Explicit repo-relative file list (e.g. from `qid` pipelining). When non-empty, skips walk.
    files: []const []const u8 = &.{},
    glob: []const u8 = "",
    lang: []const u8 = "",
    full: bool = false,
    /// Optional callee symbol filter for `callers` (matches exact or `.callee`/`::callee` suffix).
    callee: []const u8 = "",
    /// What the query does with `test_block`.
    test_use: TestScope.Use = .none,
    /// Optional multi-callee filter for `callers` (OR across exact or `.callee`/`::callee`).
    callees: []const []const u8 = &.{},
    /// The folder or file of `symbols{into=...}` and the kind of query.
    into: []const u8 = "",
    into_kind: IntoKind = .none,
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    text_limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
    stop: ?Stop = null,
    /// Holds the caller's read scope for `build.zig`; null: the project is `root_dir`, no scope.
    tree: ?tree_module.Tree = null,
    /// Optional script-scoped cache shared across branched `into=` queries.
    into_cache: ?*IntoCache = null,
    /// CodeIr buffers for this call; null: every file is parsed.
    ir: ?IrSource = null,
    /// Test hook: the counts of the second pass of a `refs` + `into` query.
    into_stats: ?*IntoStats = null,
};

/// Test hook: the outside files of a `refs` + `into` query in its second pass. A skipped file
/// leads into `into` by no import; a reused one reads its first-pass CodeIr buffer again.
pub const IntoStats = struct {
    outside_skipped: u32 = 0,
    outside_reread: u32 = 0,
    ir_reused: u32 = 0,
};

/// Executes a module dependency or call graph query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: ?tree_module.Tree,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    return execute_json_cached(io, arena, root_dir, tree, request, bounds, null);
}

pub fn execute_json_cached(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: ?tree_module.Tree,
    request: JsonValue,
    bounds: Bounds,
    into_cache: ?*IntoCache,
) Allocator.Error!QueryResult {
    return execute_json_ir(io, arena, root_dir, tree, request, bounds, into_cache, null);
}

/// As `execute_json_cached`, and reads the files that `ir` has buffers for from CodeIr.
pub fn execute_json_ir(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: ?tree_module.Tree,
    request: JsonValue,
    bounds: Bounds,
    into_cache: ?*IntoCache,
    ir: ?IrSource,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return file_query.fail_result(
            "Error: dep_graph: request must be a JSON object.\n" ++
                "Next step: symbols{kind=\"imports\", path=\".\"}",
        );
    }
    const obj = request.object;
    const into = if (obj.get("into")) |v| switch (v) {
        .string => |s| s,
        .null => "",
        else => return file_query.fail_result(
            "Error: symbols: into must be a string path.\n" ++
                "Next step: symbols{kind=\"calls\", into=\"<folder or file>\"}",
        ),
    } else "";
    var into_kind: IntoKind = .none;
    const table: GraphTable = blk: {
        if (obj.get("from")) |from_val| if (from_val == .string) {
            if (into.len > 0) {
                if (std.meta.stringToEnum(IntoKind, from_val.string)) |ik| switch (ik) {
                    .imports => {
                        into_kind = .imports;
                        break :blk .imports;
                    },
                    .calls, .callers, .refs => {
                        into_kind = ik;
                        break :blk .callers;
                    },
                    .none => {},
                };
                return file_query.fail_result(try arena.print(
                    "Error: symbols: into= is only valid with kind=\"calls\", kind=\"callers\", " ++
                        "kind=\"imports\", or kind=\"refs\" (got \"{s}\").\n" ++
                        "Next step: symbols{{kind=\"calls\", into=\"{s}\"}}",
                    .{ from_val.string, into },
                ));
            }
            if (std.meta.stringToEnum(GraphTable, from_val.string)) |known| break :blk known;
        };
        return file_query.fail_result(try query_next.unknown_source_error(
            arena,
            "dep_graph",
            obj,
            GraphTable.ALL_NAMES,
            "imports",
        ));
    };

    const path_spec = if (obj.get("path")) |v|
        (if (v == .string and v.string.len > 0) v.string else ".")
    else
        ".";
    const roots = if (obj.get("path")) |v|
        (if (v == .array) try file_query.parse_string_array(arena, v) else &.{})
    else
        &.{};
    var files = try file_query.parse_string_array(arena, obj.get("files"));
    if (files.len == 0) {
        files = try file_query.parse_string_array(arena, obj.get("paths"));
    }
    const glob_pat = if (obj.get("glob")) |v| (if (v == .string) v.string else "") else "";
    const lang_filter = if (obj.get("lang")) |v| (if (v == .string) v.string else "") else "";
    const full = if (obj.get("full")) |v| (v == .bool and v.bool) else false;
    var callee: []const u8 = "";
    var callees = try file_query.parse_string_array(arena, obj.get("callees"));
    if (obj.get("callee")) |v| {
        if (v == .string) {
            callee = v.string;
        } else if (v == .array and callees.len == 0) {
            callees = try file_query.parse_string_array(arena, v);
        }
    }
    const select = try file_query.parse_string_array(arena, obj.get("select"));
    const group = try file_query.parse_column_array(arena, obj.get("group"));
    const order = try file_query.parse_column_array(arena, obj.get("order"));
    const explicit_limit: ?u32 = if (obj.get("limit")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => null,
    } else null;
    const lua_rows_limit: ?u32 = if (explicit_limit == null) blk: {
        const rv = obj.get("_rows_limit") orelse break :blk null;
        if (rv == .integer and rv.integer > 0) {
            break :blk @intCast(@min(rv.integer, file_query.LUA_ROWS_MAX));
        }
        break :blk null;
    } else null;
    const text_limit: ?u32 = if (lua_rows_limit != null)
        @min(bounds.effective_default_limit(), bounds.max_limit)
    else
        null;
    const limit: ?u32 = if (lua_rows_limit) |lr|
        @max(lr, text_limit.?)
    else
        explicit_limit;
    const offset: u32 = if (obj.get("offset")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => 0,
    } else 0;
    const grouped_output: ?bool = if (obj.get("grouped")) |v|
        (if (v == .bool) v.bool else null)
    else
        null;

    return execute(io, arena, root_dir, .{
        .table = table,
        .path = path_spec,
        .roots = roots,
        .files = files,
        .glob = glob_pat,
        .lang = lang_filter,
        .full = full,
        .callee = callee,
        .callees = callees,
        .into = into,
        .into_kind = into_kind,
        .test_use = .of_query(obj),
        .where = obj.get("where"),
        .select = select,
        .group = group,
        .agg = obj.get("agg"),
        .order = order,
        .limit = limit,
        .text_limit = text_limit,
        .offset = offset,
        .grouped_output = grouped_output,
        .tree = tree,
        .into_cache = into_cache,
        .ir = ir,
    }, bounds);
}

/// Executes a typed module dependency or call graph query.
pub fn execute(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (req.glob.len > 0) {
        if (repo_query.glob_brace_error(req.glob)) |why| {
            return file_query.fail_result(why);
        }
    }
    const prefilter: CalleePrefilter = if (req.into.len > 0) .{} else switch (req.table) {
        .callers => try extract_callee_prefilters(arena, req.callee, req.callees, req.where),
        .imports => try extract_where_column_prefilter(arena, req.where, "target"),
    };
    const GRAPH_FULL_FILES_MAX: usize = 4096;
    const GRAPH_FULL_BYTES_MAX: usize = 64 * 1024 * 1024;
    const GRAPH_FULL_ROWS_MAX: usize = 50_000;
    const GRAPH_FULL_LIMIT_MAX: u32 = 2000;
    const default_bounds: Bounds = .{};
    var disc_bounds = bounds;
    if (bounds.files_max >= default_bounds.files_max) {
        disc_bounds.files_max = @max(disc_bounds.files_max, GRAPH_FULL_FILES_MAX);
    }
    if (bounds.total_bytes_max >= default_bounds.total_bytes_max) {
        disc_bounds.total_bytes_max = @max(disc_bounds.total_bytes_max, GRAPH_FULL_BYTES_MAX);
    }
    if (bounds.rows_max >= default_bounds.rows_max) {
        disc_bounds.rows_max = @max(disc_bounds.rows_max, GRAPH_FULL_ROWS_MAX);
    }
    if ((req.full or req.limit != null) and bounds.max_limit >= default_bounds.max_limit) {
        disc_bounds.max_limit = @max(disc_bounds.max_limit, GRAPH_FULL_LIMIT_MAX);
    }
    if (prefilter.needles.len == 1) {
        disc_bounds.contains_filter = prefilter.needles[0];
    } else if (prefilter.needles.len > 1) {
        disc_bounds.contains_any = prefilter.needles;
    }
    if (req.into.len > 0 and req.into_cache != null) switch (req.into_kind) {
        .calls, .callers, .refs => {
            const into = try into_path(io, arena, root_dir, req.into) orelse
                return into_path_error(arena, req.into);
            const name_pf: CalleePrefilter = if (req.into_kind == .refs)
                try extract_where_column_prefilter(arena, req.where, "name")
            else
                .{};
            const scope_hash = compute_into_scope_hash(req);
            const canon_name = try canonicalize_name_filter(arena, name_pf);
            if (req.into_cache.?.lookup(
                into,
                req.into_kind,
                scope_hash,
                canon_name.hash,
                canon_name.names,
            )) |cached| {
                const table: IntoTable = .of(req.into_kind);
                const result = try into_result(
                    arena,
                    cached.records,
                    table,
                    try .init(arena, table, req.where),
                    cached.files_scanned,
                    cached.truncated,
                    req,
                    disc_bounds,
                );
                const wanted_sym = wanted_into_symbol(req);
                const zero_hint: ?[]const u8 = if (wanted_sym) |sym|
                    cached.zero_hint_for(sym)
                else
                    null;
                const need_zero_scan = result.rows.len == 0 and
                    !cached.truncated and
                    wanted_sym != null and
                    zero_hint == null;
                if (!need_zero_scan) {
                    const note = if (result.rows.len == 0 and
                        !cached.truncated and
                        zero_hint != null and
                        zero_hint.?.len > 0)
                        try join_notes(arena, cached.note, zero_hint.?)
                    else
                        cached.note;
                    return append_notes(arena, result, 0, .none, note);
                }
            }
        },
        .imports, .none => {},
    };
    disc_bounds.code_only = req.into.len > 0;
    const discovered = if (req.files.len == 0 and req.roots.len > 0)
        try discover_roots(io, arena, root_dir, req, disc_bounds)
    else
        try discover_path(io, arena, root_dir, req, req.path, disc_bounds);
    if (discovered.error_text.len > 0) {
        return file_query.fail_result(discovered.error_text);
    }
    const filtered_files = discovered.files;
    var test_note: []const u8 = "";
    if (req.test_use != .none) {
        var scope: TestScope = .{};
        for (filtered_files) |file| scope.add(file.path);
        test_note = try scope.note(arena) orelse "";
    }
    if (req.into.len > 0) switch (req.into_kind) {
        .calls, .callers, .refs => return execute_into(
            io,
            arena,
            root_dir,
            req,
            disc_bounds,
            discovered,
            test_note,
        ),
        .imports, .none => {},
    };
    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = discovered.truncated;
    var fallback_files: usize = 0;
    var fallback_kind: FallbackKind = .none;

    switch (req.table) {
        .imports => {
            var disk: tree_module.DiskTree = .{ .io = io, .root = root_dir };
            const tree = req.tree orelse disk.tree();
            const import_cfg = try import_config.ImportConfig.load(io, arena, tree, null);
            var worker_arenas: [GRAPH_WORKERS_MAX]std.heap.ArenaAllocator = @splat(.init(std.heap.smp_allocator));
            defer for (&worker_arenas) |*a| a.deinit();
            const extracted = try extract_imports_parallel(
                io,
                arena,
                &worker_arenas,
                filtered_files,
                &import_cfg,
                req.stop,
                req.ir,
            );
            var modules: ?ModuleRoots = null;
            var resolver: ImportResolverState = .{
                .config = import_cfg,
                .zig_modules = &modules,
            };
            const into = if (req.into.len == 0)
                ""
            else
                try into_path(io, arena, root_dir, req.into) orelse
                    return into_path_error(arena, req.into);
            var into_counts: IntoCounts = .{};
            for (filtered_files, extracted) |file, imp_res| {
                if (raw_rows.items.len >= disc_bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                if (imp_res.used_fallback and imp_res.rows.len > 0) {
                    fallback_files += 1;
                    fallback_kind = fallback_kind.merge(
                        if (imp_res.parse_failed) .parse_failed else .no_grammar,
                    );
                }
                for (imp_res.rows) |imp| {
                    if (raw_rows.items.len >= disc_bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    const target_copy = try arena.dupe(u8, imp.target);
                    const alias_copy = try arena.dupe(u8, imp.alias);
                    const resolved = try resolve_import_target(
                        io,
                        arena,
                        root_dir,
                        tree,
                        file.path,
                        target_copy,
                        imp.kind,
                        &resolver,
                    );
                    if (into.len > 0) {
                        if (resolved.path.len == 0) {
                            if (!resolved.is_builtin) {
                                const language = universal.language_for_path(file.path).id;
                                try IntoCounts.add_named(
                                    arena,
                                    &into_counts.no_file,
                                    language,
                                    target_copy,
                                );
                            }
                            continue;
                        }
                        if (!repo_query.root_covers_path(into, resolved.path)) continue;
                    }
                    const module_name = if (resolved.path.len > 0) resolved.path else target_copy;
                    const resolved_dir = if (resolved.path.len == 0)
                        ""
                    else if (resolved.is_dir)
                        resolved.path
                    else
                        repo_query.file_dir(resolved.path);
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = file.path });
                    try row.put(arena, "line", .{ .int = @intCast(imp.line) });
                    try row.put(arena, "target", .{ .string = target_copy });
                    try row.put(arena, "alias", .{ .string = alias_copy });
                    try row.put(arena, "kind", .{ .string = @tagName(imp.kind) });
                    try row.put(arena, "resolved_path", .{ .string = resolved.path });
                    try row.put(arena, "module", .{ .string = module_name });
                    try row.put(arena, "test_block", repo_query.block_cell(imp.test_block));
                    try row.put(arena, "dir", .{ .string = repo_query.file_dir(file.path) });
                    try row.put(arena, "resolved_dir", .{ .string = resolved_dir });
                    try row.put(arena, "is_external", .{ .boolean = resolved.is_external });
                    if (file_query.matches_where_precheck(row, req.where)) {
                        try raw_rows.append(arena, row);
                    }
                }
            }

            const grouped_imports = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.imports),
                "imports",
                filtered_files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .text_limit = req.text_limit,
                    .offset = req.offset,
                    .grouped_output = grouped_imports,
                    .raw_tail_col = null,
                },
                disc_bounds,
            );
            const note = try join_notes(
                arena,
                try into_note(arena, into_counts, test_note),
                try import_cfg.fault_note(arena),
            );
            return append_notes(
                arena,
                result,
                fallback_files,
                fallback_kind,
                note,
            );
        },
        .callers => {
            const body_cap = disc_bounds.effective_body_bytes();
            var matched_files: usize = 0;
            const call_filter: universal.NameFilter = if (prefilter.exact_for_ast) .{
                .names = prefilter.needles,
                .suffix_match = true,
            } else .{};
            var worker_arenas: [GRAPH_WORKERS_MAX]std.heap.ArenaAllocator = @splat(.init(std.heap.smp_allocator));
            defer for (&worker_arenas) |*a| a.deinit();
            const extracted = try extract_calls_parallel(
                io,
                arena,
                &worker_arenas,
                filtered_files,
                .{ .substrings = prefilter.needles },
                call_filter,
                .{ .ir = req.ir },
                &.{},
                req.stop,
            );
            for (filtered_files, extracted) |file, calls_res| {
                if (raw_rows.items.len >= disc_bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                var added_from_file: usize = 0;
                for (calls_res.rows) |call| {
                    if (raw_rows.items.len >= disc_bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    if (!callee_matches_request(call.callee, req.callee, req.callees)) {
                        continue;
                    }
                    const enclosing_copy = try arena.dupe(u8, call.enclosing);
                    const callee_copy = try arena.dupe(u8, call.callee);
                    const snippet_copy = try arena.dupe(u8, cap_snippet(call.text, body_cap));
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = file.path });
                    try row.put(arena, "line", .{ .int = @intCast(call.line) });
                    try row.put(arena, "enclosing", .{ .string = enclosing_copy });
                    try row.put(arena, "callee", .{ .string = callee_copy });
                    try row.put(arena, "test_block", repo_query.block_cell(call.test_block));
                    try row.put(arena, "snippet", .{ .string = snippet_copy });
                    try row.put(arena, "text", .{ .string = snippet_copy });
                    try row.put(arena, "dir", .{ .string = @import("repo_query.zig").file_dir(file.path) });
                    if (file_query.matches_where_precheck(row, req.where)) {
                        try raw_rows.append(arena, row);
                        added_from_file += 1;
                    }
                }
                if (added_from_file > 0) {
                    matched_files += 1;
                    if (calls_res.used_fallback) {
                        fallback_files += 1;
                        fallback_kind = fallback_kind.merge(
                            if (calls_res.parse_failed) .parse_failed else .no_grammar,
                        );
                    }
                }
            }

            const grouped_out = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.callers),
                "callers",
                if (matched_files > 0) matched_files else filtered_files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .text_limit = req.text_limit,
                    .offset = req.offset,
                    .grouped_output = grouped_out,
                    .raw_tail_col = "snippet",
                },
                disc_bounds,
            );
            if (result.failed or !grouped_out or req.select.len > 0 or req.group.len > 0) {
                return append_notes(arena, result, fallback_files, fallback_kind, test_note);
            }
            // Re-render grouped callers with the exact fx2 header:
            // `"path"[n]{line,enclosing,snippet:raw}:` while preserving all 5 columns in `.rows`.
            const fx2_limit = req.text_limit orelse
                @min(req.limit orelse disc_bounds.effective_default_limit(), disc_bounds.max_limit);
            const fx2_rows = if (result.rows.len > fx2_limit)
                result.rows[0..fx2_limit]
            else
                result.rows;
            const fx2_res = try file_query.render_toon_bounded(
                arena,
                "callers",
                fx2_rows,
                &.{ "path", "line", "enclosing", "snippet" },
                result.total,
                fx2_limit,
                result.files_scanned,
                result.scan_truncated,
                true,
                "snippet",
                .{
                    .inline_bytes_max = bounds.effective_inline_bytes(),
                    .body_bytes_max = body_cap,
                },
            );
            var out = result;
            out.text = fx2_res.text;
            out.text_shown = fx2_rows.len;
            out.truncated = if (req.text_limit != null)
                result.truncated
            else
                result.truncated or fx2_res.trimmed;
            return append_notes(arena, out, fallback_files, fallback_kind, test_note);
        },
    }
}
/// A column of the rows of a call, caller or ref into a folder or file.
const IntoColumn = enum {
    path,
    line,
    target,
    via,
    callee,
    name,
    enclosing,
    enclosing_type,
    kind,
    text,
    leaf,
    receiver,
    resolved_callee,
    resolved_path,
    test_block,
    dir,
    is_external,
    target_path,
    target_kind,
    target_line,
};
const CALLS_INTO_COLUMNS = [_]IntoColumn{
    .path,            .line,           .target,      .via,  .callee,
    .enclosing,       .enclosing_type, .text,        .leaf, .receiver,
    .resolved_callee, .resolved_path,  .test_block,  .dir,  .is_external,
    .target_path,     .target_kind,    .target_line,
};
const CALLERS_INTO_COLUMNS = [_]IntoColumn{
    .path, .line, .enclosing,   .enclosing_type, .callee,      .target, .via, .test_block,
    .text, .dir,  .target_path, .target_kind,    .target_line,
};
const REFS_INTO_COLUMNS = [_]IntoColumn{
    .path, .line, .target,     .via, .name,        .enclosing,   .enclosing_type,
    .kind, .text, .test_block, .dir, .target_path, .target_kind, .target_line,
};

const CALLS_INTO_NAMES = column_names(&CALLS_INTO_COLUMNS);
const CALLERS_INTO_NAMES = column_names(&CALLERS_INTO_COLUMNS);
const REFS_INTO_NAMES = column_names(&REFS_INTO_COLUMNS);

fn column_names(comptime columns: []const IntoColumn) [columns.len][]const u8 {
    var names: [columns.len][]const u8 = undefined;
    for (columns, &names) |column, *name| name.* = @tagName(column);
    return names;
}
const INTO_ROWS_MAX: usize = 262_144;
const INTO_NAMES_SHOWN_MAX: usize = 3;

/// The calls that a language has no row for.
const Unproved = struct { count: usize = 0, names: std.ArrayList([]const u8) = .empty };

const IntoCounts = struct {
    const ByLanguage = std.array_hash_map.String(usize);
    const NamedByLanguage = std.array_hash_map.String(Unproved);

    /// The rows with `via="text"`.
    text: ByLanguage = .empty,
    /// Non-builtin imports that the resolver gives no file, with sample target names.
    no_file: NamedByLanguage = .empty,
    unproved: NamedByLanguage = .empty,

    fn add(arena: Allocator, counts: *ByLanguage, language: []const u8) Allocator.Error!void {
        const slot = try counts.getOrPutValue(arena, language, 0);
        slot.value_ptr.* += 1;
    }

    fn add_named(
        arena: Allocator,
        counts: *NamedByLanguage,
        language: []const u8,
        name: []const u8,
    ) Allocator.Error!void {
        const slot = try counts.getOrPutValue(arena, language, .{});
        slot.value_ptr.count += 1;
        const names = &slot.value_ptr.names;
        if (name.len == 0 or names.items.len >= INTO_NAMES_SHOWN_MAX) return;
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        try names.append(arena, try arena.dupe(u8, name));
    }
};

/// The records of one scan of `execute_into`. With a cache and a `where`, the scan keeps the
/// records that `where` keeps and also every record for the cache, until more than `rows_max`
/// stop the cache: one scan gives both, and a full set of records stays exact.
pub const IntoCollect = struct {
    arena: Allocator,
    table: IntoTable,
    filter: IntoFilter,
    where: ?JsonValue,
    /// A record must pass `filter` to be kept.
    prechecks: bool,
    /// Also keep every record, for the cache.
    keeps_all: bool,
    /// False when there is no cache, or when the records for it are more than `rows_max`.
    cacheable: bool,
    rows_max: usize = INTO_ROWS_MAX,
    records: std.ArrayList(IntoRecord) = .empty,
    all_records: std.ArrayList(IntoRecord) = .empty,
    /// The kept rows with `via="text"`, by language.
    text: IntoCounts.ByLanguage = .empty,
    /// All rows with `via="text"`, by language, while `all_records` grows.
    text_all: IntoCounts.ByLanguage = .empty,

    /// False when `rows_max` records are already kept: the scan stops, truncated.
    /// `text_language`: the language of a row with `via="text"`; else null.
    pub fn add(
        collect: *IntoCollect,
        record: IntoRecord,
        text_language: ?[]const u8,
    ) Allocator.Error!bool {
        if (collect.keeps_all and collect.cacheable) {
            if (collect.all_records.items.len >= collect.rows_max) {
                collect.cacheable = false;
            } else {
                try collect.all_records.append(collect.arena, record);
                if (text_language) |language| {
                    try IntoCounts.add(collect.arena, &collect.text_all, language);
                }
            }
        }
        if (collect.prechecks and
            !try collect.filter.keeps(collect.arena, collect.table, &record, collect.where))
        {
            return true;
        }
        if (collect.records.items.len >= collect.rows_max) return false;
        try collect.records.append(collect.arena, record);
        if (text_language) |language| try IntoCounts.add(collect.arena, &collect.text, language);
        return true;
    }

    /// The records that the cache keeps; only when `cacheable`.
    pub fn cache_records(collect: *const IntoCollect) []const IntoRecord {
        return if (collect.keeps_all) collect.all_records.items else collect.records.items;
    }

    /// The rows with `via="text"` of the records that the note tells about.
    fn text_counts(collect: *const IntoCollect) IntoCounts.ByLanguage {
        return if (collect.keeps_all and collect.cacheable) collect.text_all else collect.text;
    }
};

/// The path that `into` names in the project; null: there is no such folder or file.
fn into_path(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    into: []const u8,
) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, std.mem.trimEnd(u8, into, "/"), ".")) return ".";
    const path = try join_confined_rel(arena, "", into) orelse return null;
    root_dir.access(io, path, .{}) catch return null;
    return path;
}

fn into_path_error(arena: Allocator, into: []const u8) Allocator.Error!QueryResult {
    return file_query.fail_result(try arena.print(
        "Error: symbols: into=\"{s}\" is not a folder or file of the project.\n" ++
            "Next step: files{{path=\".\", depth=2}}",
        .{into},
    ));
}

/// The definitions of the repository, as `symbols{into=...}` needs them.
const IntoIndex = struct {
    const Place = struct {
        path: []const u8,
        owner: []const u8,
        name: []const u8,
        kind: Finder.DefKind,
        /// The first line of the definition.
        line: u32,
    };
    const ReexportEdge = struct {
        /// Exported symbol name in the barrel file; `""` is a wildcard (`export * from "..."`).
        name: []const u8,
        /// Target symbol name in `target`; `""` is a wildcard or namespace re-export.
        original: []const u8,
        target: ResolvedImport,
    };
    const REEXPORT_DEPTH_MAX: usize = 8;

    into: []const u8,
    /// The definitions under `into`, by name.
    inside: std.hash_map.String(std.ArrayList(Place)) = .empty,
    /// The names that a file outside `into` defines.
    outside: std.hash_map.String(void) = .empty,
    /// Proven AST re-export edges per file inside `into`.
    reexports: std.hash_map.String(std.ArrayList(ReexportEdge)) = .empty,
    /// Exported names of all proven re-export edges inside `into`.
    reexport_names: std.hash_map.String(void) = .empty,
    /// All code files of the repository are in the index; without it no name is a proof.
    is_complete: bool = false,
    /// True when any file indexed inside `into` hit an extraction cap.
    truncated: bool = false,

    fn covers(index: *const IntoIndex, path: []const u8) bool {
        return path.len > 0 and repo_query.root_covers_path(index.into, path);
    }

    fn add_reexport(
        index: *IntoIndex,
        arena: Allocator,
        path: []const u8,
        edge: ReexportEdge,
    ) Allocator.Error!void {
        if (!index.covers(edge.target.path)) return;
        const slot = try index.reexports.getOrPutValue(arena, path, .empty);
        for (slot.value_ptr.items) |existing| {
            if (existing.target.is_dir == edge.target.is_dir and
                std.mem.eql(u8, existing.name, edge.name) and
                std.mem.eql(u8, existing.original, edge.original) and
                std.mem.eql(u8, existing.target.path, edge.target.path))
            {
                return;
            }
        }
        try slot.value_ptr.append(arena, edge);
        if (edge.name.len > 0) try index.reexport_names.put(arena, edge.name, {});
    }

    fn resolve_alias_inside(
        index: *const IntoIndex,
        arena: Allocator,
        path: []const u8,
        alias: universal.FileAlias,
        bindings_map: *const std.hash_map.String(universal.Binding),
        aliases_map: *const std.hash_map.String(universal.FileAlias),
        imported: []const ResolvedImport,
        modules: *repo_query.LazyModules,
    ) Allocator.Error!?ReexportEdge {
        if (bindings_map.get(alias.name)) |binding| {
            const target = imported[binding.import];
            if (index.covers(target.path)) {
                return .{
                    .name = alias.name,
                    .original = if (alias.is_module) "" else binding.original,
                    .target = target,
                };
            }
        }
        const raw_expr = if (alias.raw.len > 0) alias.raw else alias.resolved;
        if (!alias.is_module and has_nested_member(raw_expr)) return null;
        const raw_parts = universal.split_callee_parts(raw_expr);
        var head = first_name(raw_expr);
        for (0..REEXPORT_DEPTH_MAX) |_| {
            if (head.len == 0) break;
            if (bindings_map.get(head)) |binding| {
                const target = imported[binding.import];
                if (index.covers(target.path)) {
                    const orig = if (alias.is_module)
                        ""
                    else if (raw_parts.receiver.len == 0)
                        binding.original
                    else
                        raw_parts.leaf;
                    return .{
                        .name = alias.name,
                        .original = orig,
                        .target = target,
                    };
                }
                return null;
            }
            const next_alias = aliases_map.get(head) orelse break;
            const next_raw = if (next_alias.raw.len > 0) next_alias.raw else next_alias.resolved;
            // Reject hopped aliases carrying a member path (`net = root.net; Opt = net.Opt`).
            if (universal.split_callee_parts(next_raw).receiver.len > 0) return null;
            const next_head = first_name(next_raw);
            if (std.mem.eql(u8, next_head, head)) break;
            head = next_head;
        }
        if (alias.resolved_path.len > 0) {
            const mod_path = try modules.file_of(arena, path, alias.resolved_path);
            if (index.covers(mod_path) and std.fs.path.extension(mod_path).len > 0) {
                const orig = if (alias.is_module)
                    ""
                else
                    universal.split_callee_parts(alias.resolved).leaf;
                return .{
                    .name = alias.name,
                    .original = orig,
                    .target = ResolvedImport.file(mod_path),
                };
            }
        }
        if (bindings_map.get(first_name(alias.resolved))) |binding| {
            const target = imported[binding.import];
            if (index.covers(target.path)) {
                const parts = universal.split_callee_parts(alias.resolved);
                const orig = if (alias.is_module)
                    ""
                else if (parts.receiver.len == 0)
                    binding.original
                else
                    parts.leaf;
                return .{
                    .name = alias.name,
                    .original = orig,
                    .target = target,
                };
            }
        }
        return null;
    }

    fn has_nested_member(expr: []const u8) bool {
        const parts = universal.split_callee_parts(expr);
        if (parts.receiver.len == 0) return false;
        const tail = if (std.mem.findScalarLast(u8, parts.receiver, '/')) |slash|
            parts.receiver[slash + 1 ..]
        else
            parts.receiver;
        return std.mem.findAny(u8, tail, ".:") != null;
    }

    fn add_inside(
        index: *IntoIndex,
        arena: Allocator,
        path: []const u8,
        extracted: CallsFallbackResult,
        imported: []const ResolvedImport,
        modules: *repo_query.LazyModules,
    ) Allocator.Error!void {
        var bindings_map: std.hash_map.String(universal.Binding) = .empty;
        for (extracted.facts.bindings) |binding| {
            if (binding.name.len > 0) {
                _ = try bindings_map.getOrPutValue(arena, binding.name, binding);
            }
            const target = imported[binding.import];
            if (!index.covers(target.path)) continue;
            const imp_row = extracted.facts.imports[binding.import];
            if (binding.name.len == 0) {
                if (imp_row.kind == .export_from) {
                    try index.add_reexport(arena, path, .{
                        .name = "",
                        .original = "",
                        .target = target,
                    });
                }
                continue;
            }
            if (imp_row.kind == .export_from or imp_row.kind == .use or imp_row.kind == .import) {
                const is_ns = imp_row.kind == .export_from and
                    imp_row.alias.len > 0 and
                    std.mem.eql(u8, binding.name, imp_row.alias) and
                    std.mem.eql(u8, binding.original, imp_row.alias);
                try index.add_reexport(arena, path, .{
                    .name = binding.name,
                    .original = if (is_ns) "" else binding.original,
                    .target = target,
                });
            }
        }

        var aliases_map: std.hash_map.String(universal.FileAlias) = .empty;
        for (extracted.facts.aliases) |alias| {
            _ = try aliases_map.getOrPutValue(arena, alias.name, alias);
        }
        for (extracted.facts.aliases) |alias| {
            if (try index.resolve_alias_inside(
                arena,
                path,
                alias,
                &bindings_map,
                &aliases_map,
                imported,
                modules,
            )) |edge| {
                if (!std.mem.eql(u8, edge.target.path, path)) {
                    try index.add_reexport(arena, path, edge);
                }
            }
        }

        var local_non_alias_defs: std.hash_map.String(void) = .empty;
        for (extracted.defs) |def| {
            if (def.name.len == 0 or def.parent.len > 0 or !is_target(def.kind)) continue;
            const name = universal.split_callee_parts(def.name).leaf;
            const is_var = def.kind == .variable or def.kind == .constant;
            if (!is_var or !aliases_map.contains(name)) {
                try local_non_alias_defs.put(arena, name, {});
            }
        }

        for (extracted.defs) |def| {
            if (def.name.len == 0 or !is_target(def.kind)) continue;
            // `function M.pack()` defines the name `M.pack`; a call ends in `pack`.
            const name = universal.split_callee_parts(def.name).leaf;
            if (def.parent.len == 0 and (def.kind == .variable or def.kind == .constant)) {
                if (aliases_map.get(name)) |alias| {
                    if (try index.resolve_alias_inside(
                        arena,
                        path,
                        alias,
                        &bindings_map,
                        &aliases_map,
                        imported,
                        modules,
                    )) |edge| {
                        if (!std.mem.eql(u8, edge.target.path, path)) continue;
                    } else if (!local_non_alias_defs.contains(first_name(alias.resolved))) {
                        continue;
                    }
                }
            }
            const slot = try index.inside.getOrPutValue(arena, name, .empty);
            try slot.value_ptr.append(arena, .{
                .path = path,
                .owner = def.parent,
                .name = name,
                .kind = def.kind,
                .line = def.first,
            });
        }
    }

    fn add(
        index: *IntoIndex,
        arena: Allocator,
        path: []const u8,
        extracted: CallsFallbackResult,
    ) Allocator.Error!void {
        const is_inside = index.covers(path);
        for (extracted.defs) |def| {
            if (def.name.len == 0 or !is_target(def.kind)) continue;
            // `function M.pack()` defines the name `M.pack`; a call ends in `pack`.
            const name = universal.split_callee_parts(def.name).leaf;
            if (!is_inside) {
                try index.outside.put(arena, name, {});
                continue;
            }
            const slot = try index.inside.getOrPutValue(arena, name, .empty);
            try slot.value_ptr.append(arena, .{
                .path = path,
                .owner = def.parent,
                .name = name,
                .kind = def.kind,
                .line = def.first,
            });
        }
    }

    fn add_files(
        index: *IntoIndex,
        io: Io,
        arena: Allocator,
        root_dir: Io.Dir,
        tree: tree_module.Tree,
        worker_arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
        files: []const file_query.DiscoveredFile,
        import_cfg: *const import_config.ImportConfig,
        modules: *repo_query.LazyModules,
        resolver: *ImportResolverState,
        stop: ?Stop,
        ir: ?IrSource,
    ) Allocator.Error!void {
        if (files.len == 0) return;
        const read = try extract_calls_parallel(io, arena, worker_arenas, files, .{}, .{}, .{
            .read = .defs,
            .facts = true,
            .import_cfg = import_cfg,
            .ir = ir,
        }, &.{}, stop);
        for (files, read) |file, one| {
            if (one.truncated) index.truncated = true;
            const imported = try arena.alloc(ResolvedImport, one.facts.imports.len);
            for (one.facts.imports, imported) |imp, *slot| slot.* = try resolve_import_target(
                io,
                arena,
                root_dir,
                tree,
                file.path,
                imp.target,
                imp.kind,
                resolver,
            );
            try index.add_inside(arena, file.path, one, imported, modules);
        }
    }

    fn is_visited(visited: []const []const u8, path: []const u8) bool {
        for (visited) |seen| {
            if (std.mem.eql(u8, seen, path)) return true;
        }
        return false;
    }

    fn has_named_reexport(index: *const IntoIndex, path: []const u8, name: []const u8) bool {
        const edges = index.reexports.getPtr(path) orelse return false;
        for (edges.items) |edge| {
            if (edge.name.len > 0 and std.mem.eql(u8, edge.name, name)) return true;
        }
        return false;
    }

    /// The definition of `name` declared in `target` (or in the type `owner` declared in `target`),
    /// following explicit AST-proven re-export edges inside `into`.
    /// Never falls back to an unrelated file under `into`.
    fn find(
        index: *const IntoIndex,
        name: []const u8,
        owner: []const u8,
        target: ResolvedImport,
    ) ?Place {
        var visited_buf: [REEXPORT_DEPTH_MAX][]const u8 = undefined;
        return index.find_depth(name, owner, target, &visited_buf, 0);
    }

    fn find_depth(
        index: *const IntoIndex,
        name: []const u8,
        owner: []const u8,
        target: ResolvedImport,
        visited_buf: *[REEXPORT_DEPTH_MAX][]const u8,
        depth: usize,
    ) ?Place {
        if (index.find_method_direct(name, owner, target)) |place| return place;
        if (index.inside.getPtr(name)) |places| {
            for (places.items) |place| {
                if (place.owner.len > 0) continue;
                if (matches_resolved_target(place.path, target)) return place;
            }
        }
        if (depth >= REEXPORT_DEPTH_MAX) return null;
        if (!target.is_dir) {
            if (is_visited(visited_buf[0..depth], target.path)) return null;
            if (index.reexports.getPtr(target.path)) |edges| {
                visited_buf[depth] = target.path;
                return index.follow_find_edges(edges.items, name, owner, visited_buf, depth + 1);
            }
            return null;
        }
        var it = index.reexports.iterator();
        while (it.next()) |entry| {
            const barrel_path = entry.key_ptr.*;
            if (!matches_resolved_target(barrel_path, target)) continue;
            if (is_visited(visited_buf[0..depth], barrel_path)) continue;
            visited_buf[depth] = barrel_path;
            if (index.follow_find_edges(
                entry.value_ptr.items,
                name,
                owner,
                visited_buf,
                depth + 1,
            )) |place| {
                return place;
            }
        }
        return null;
    }

    fn follow_find_edges(
        index: *const IntoIndex,
        edges: []const ReexportEdge,
        name: []const u8,
        owner: []const u8,
        visited_buf: *[REEXPORT_DEPTH_MAX][]const u8,
        next_depth: usize,
    ) ?Place {
        if (owner.len > 0) {
            for (edges) |edge| {
                if (std.mem.eql(u8, edge.name, owner)) {
                    if (edge.original.len == 0) {
                        const hit = index.find_depth(
                            name,
                            "",
                            edge.target,
                            visited_buf,
                            next_depth,
                        );
                        if (hit) |place| return place;
                    } else {
                        const hit = index.find_method_depth(
                            name,
                            edge.original,
                            edge.target,
                            visited_buf,
                            next_depth,
                        );
                        if (hit) |place| return place;
                    }
                }
            }
        }
        for (edges) |edge| {
            if (edge.name.len == 0) {
                if (index.find_depth(name, owner, edge.target, visited_buf, next_depth)) |place| {
                    return place;
                }
            } else if (std.mem.eql(u8, edge.name, name) and edge.original.len > 0) {
                const hit = index.find_depth(
                    edge.original,
                    "",
                    edge.target,
                    visited_buf,
                    next_depth,
                );
                if (hit) |place| return place;
            }
        }
        return null;
    }

    /// The method `name` of the type `owner` declared in `target`, whose stem may equal `owner`,
    /// following explicit AST-proven re-export edges inside `into`.
    /// Never falls back to an unrelated file under `into`.
    fn find_method(
        index: *const IntoIndex,
        name: []const u8,
        owner: []const u8,
        target: ResolvedImport,
    ) ?Place {
        var visited_buf: [REEXPORT_DEPTH_MAX][]const u8 = undefined;
        return index.find_method_depth(name, owner, target, &visited_buf, 0);
    }

    fn find_method_direct(
        index: *const IntoIndex,
        name: []const u8,
        owner: []const u8,
        target: ResolvedImport,
    ) ?Place {
        if (owner.len == 0) return null;
        const places = index.inside.getPtr(name) orelse return null;
        for (places.items) |place| {
            if (!matches_resolved_target(place.path, target)) continue;
            const type_name = if (place.owner.len > 0)
                place.owner
            else
                std.fs.path.stem(place.path);
            if (std.mem.eql(u8, type_name, owner)) return place;
        }
        return null;
    }

    fn find_method_depth(
        index: *const IntoIndex,
        name: []const u8,
        owner: []const u8,
        target: ResolvedImport,
        visited_buf: *[REEXPORT_DEPTH_MAX][]const u8,
        depth: usize,
    ) ?Place {
        if (owner.len == 0) return null;
        if (index.find_method_direct(name, owner, target)) |place| return place;
        if (depth >= REEXPORT_DEPTH_MAX) return null;
        if (!target.is_dir) {
            if (is_visited(visited_buf[0..depth], target.path)) return null;
            if (index.reexports.getPtr(target.path)) |edges| {
                visited_buf[depth] = target.path;
                return index.follow_method_edges(edges.items, name, owner, visited_buf, depth + 1);
            }
            return null;
        }
        var it = index.reexports.iterator();
        while (it.next()) |entry| {
            const barrel_path = entry.key_ptr.*;
            if (!matches_resolved_target(barrel_path, target)) continue;
            if (is_visited(visited_buf[0..depth], barrel_path)) continue;
            visited_buf[depth] = barrel_path;
            if (index.follow_method_edges(
                entry.value_ptr.items,
                name,
                owner,
                visited_buf,
                depth + 1,
            )) |place| {
                return place;
            }
        }
        return null;
    }

    fn follow_method_edges(
        index: *const IntoIndex,
        edges: []const ReexportEdge,
        name: []const u8,
        owner: []const u8,
        visited_buf: *[REEXPORT_DEPTH_MAX][]const u8,
        next_depth: usize,
    ) ?Place {
        for (edges) |edge| {
            if (edge.name.len == 0) {
                const hit = index.find_method_depth(
                    name,
                    owner,
                    edge.target,
                    visited_buf,
                    next_depth,
                );
                if (hit) |place| return place;
            } else if (std.mem.eql(u8, edge.name, owner)) {
                const next_owner = if (edge.original.len > 0) edge.original else owner;
                const hit = index.find_method_depth(
                    name,
                    next_owner,
                    edge.target,
                    visited_buf,
                    next_depth,
                );
                if (hit) |place| return place;
            }
        }
        return null;
    }
};

fn is_target(kind: Finder.DefKind) bool {
    return switch (kind) {
        .@"test", .heading, .section, .module => false,
        else => true,
    };
}

fn is_type(kind: Finder.DefKind) bool {
    return switch (kind) {
        .type, .class, .@"struct", .@"enum", .@"union", .interface => true,
        else => false,
    };
}

/// True when `name` is the file of `path` without its extension, or its folder.
fn is_module_name(path: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, std.fs.path.stem(path), name)) return true;
    return std.mem.eql(u8, std.fs.path.basename(dir_name(path)), name);
}

/// The definition that a row of `into=` reaches.
const IntoTarget = struct {
    /// The group key: `Type.name`, `folder/file.name` for a free definition, or a module path.
    key: []const u8,
    path: []const u8,
    kind: Finder.DefKind,
    line: u32,

    /// A module that a ref names as a whole: its file, not one definition in it.
    fn module(path: []const u8) IntoTarget {
        return .{ .key = path, .path = path, .kind = .module, .line = 0 };
    }
};

/// The target of a definition, with the group key `Type.name`, or `folder/file.name`.
fn target_of(
    arena: Allocator,
    place: IntoIndex.Place,
    name: []const u8,
) Allocator.Error!IntoTarget {
    const key = if (place.owner.len > 0)
        try arena.print("{s}.{s}", .{ place.owner, name })
    else key: {
        const extension = std.fs.path.extension(place.path);
        const stem = place.path[0 .. place.path.len - extension.len];
        break :key try arena.print("{s}.{s}", .{ stem, name });
    };
    return .{ .key = key, .path = place.path, .kind = place.kind, .line = place.line };
}

fn first_name(text: []const u8) []const u8 {
    const end = std.mem.findAny(u8, text, ".:-?") orelse return text;
    return text[0..end];
}

fn last_name(text: []const u8) []const u8 {
    const own = universal.split_callee_parts(text).leaf;
    const slash = std.mem.findScalarLast(u8, own, '/') orelse return own;
    return own[slash + 1 ..];
}

/// The offset of the last name of a call from its first byte.
fn receiver_end(source: []const u8, call: universal.CallRow, leaf: []const u8) usize {
    // A callee with no place in the source has no receiver bytes to read.
    if (!callee_in_source(source, call.callee)) return 0;
    const callee_start = @intFromPtr(call.callee.ptr) - @intFromPtr(source.ptr);
    return callee_start + call.callee.len - leaf.len -| call.start_byte;
}

/// The text before the last name of a call: `a.b(x)` of `a.b(x).c()`, "" for `new C()`.
fn receiver_text(source: []const u8, call: universal.CallRow, leaf: []const u8) []const u8 {
    const before = source[call.start_byte..][0..receiver_end(source, call, leaf)];
    const text = std.mem.trimEnd(u8, before, " \t\r\n");
    const receiver = std.mem.trimEnd(u8, text, ".:>-?! \t\r\n");
    return if (receiver.len == text.len) "" else receiver;
}

/// One file of the query with what its imports give.
const IntoFile = struct {
    path: []const u8,
    extracted: CallsFallbackResult,
    /// The file or folder of each import of `extracted.facts`; empty path: the resolver gives none.
    imported: []const ResolvedImport,
    /// Its first import of each name that imports bind.
    bindings: std.hash_map.String(universal.Binding) = .empty,
    /// Its first alias of each local name.
    aliases: std.hash_map.String(universal.FileAlias) = .empty,
    /// Its definitions by name; a type goes before a variable of the same name.
    defined: std.hash_map.String(Finder.DefKind) = .empty,
    /// The declarations with a type, by name.
    typed: std.hash_map.String(std.ArrayList(Typed)) = .empty,

    /// A declaration, visible up to the last line of its function.
    const Typed = struct { declared: universal.TypedName, last: u32 };

    fn init(
        arena: Allocator,
        path: []const u8,
        extracted: CallsFallbackResult,
        imported: []const ResolvedImport,
    ) Allocator.Error!IntoFile {
        var file: IntoFile = .{ .path = path, .extracted = extracted, .imported = imported };
        for (extracted.facts.bindings) |binding| {
            _ = try file.bindings.getOrPutValue(arena, binding.name, binding);
        }
        for (extracted.facts.aliases) |alias| {
            _ = try file.aliases.getOrPutValue(arena, alias.name, alias);
        }
        for (extracted.defs) |def| {
            if (!is_target(def.kind)) continue;
            const slot = try file.defined.getOrPutValue(arena, def.name, def.kind);
            if (is_type(def.kind)) slot.value_ptr.* = def.kind;
        }
        for (extracted.facts.typed) |typed| {
            var best_last: u32 = 0;
            var best_span: u32 = std.math.maxInt(u32);
            for (extracted.defs) |def| switch (def.kind) {
                .function, .method, .procedure, .@"test" => {
                    if (def.first <= typed.line and typed.line <= def.last) {
                        const span = def.last - def.first;
                        if (span < best_span or (span == best_span and def.last < best_last)) {
                            best_span = span;
                            best_last = def.last;
                        }
                    }
                },
                else => {},
            };
            const last = if (typed.scope_end_line > 0 and best_last > 0)
                @min(best_last, typed.scope_end_line)
            else if (typed.scope_end_line > 0)
                typed.scope_end_line
            else
                best_last;
            const slot = try file.typed.getOrPutValue(arena, typed.name, .empty);
            try slot.value_ptr.append(arena, .{ .declared = typed, .last = last });
        }
        return file;
    }
    /// The type that a declaration before the call, in the same innermost scope, gives `name`.
    fn type_of(file: *const IntoFile, name: []const u8, line: u32, byte: u32) ?universal.TypedName {
        const declarations = file.typed.getPtr(name) orelse return null;
        var found: ?universal.TypedName = null;
        var found_last: u32 = std.math.maxInt(u32);
        for (declarations.items) |typed| {
            if (typed.declared.line > line or line > typed.last) continue;
            if (typed.declared.scope_end_byte > 0 and
                (byte < typed.declared.start_byte or byte > typed.declared.scope_end_byte))
            {
                continue;
            }
            if (found == null or typed.last < found_last or
                (typed.last == found_last and typed.declared.line >= found.?.line))
            {
                found = typed.declared;
                found_last = typed.last;
            }
        }
        return found;
    }

    /// True when `receiver` names the type or the module of `place`: `Box.make`, `kit.helper`.
    fn names_place(file: *const IntoFile, receiver: []const u8, place: IntoIndex.Place) bool {
        const binding = file.bindings.get(receiver);
        const original = if (binding) |b| b.original else last_name(receiver);
        if (place.owner.len > 0) return std.mem.eql(u8, original, place.owner);
        if (is_module_name(place.path, original)) return true;
        const from = binding orelse return false;
        const target = file.extracted.facts.imports[from.import].target;
        return is_module_name(place.path, last_name(target));
    }

    /// False when no name of the call leads into `into`: neither its last name nor what an import
    /// or an alias of the file makes of it.
    fn may_hit(file: *const IntoFile, index: *const IntoIndex, call: universal.CallRow) bool {
        const leaf = universal.split_callee_parts(call.callee).leaf;
        if (index.inside.contains(leaf) or
            index.reexport_names.contains(leaf) or
            file.bindings.contains(leaf))
        {
            return true;
        }
        return index.inside.contains(universal.split_callee_parts(call.resolved_callee).leaf);
    }
    /// False when an import binds the first name of `text`, the resolver has no file for it, and
    /// its text does not name a folder or file of `path`: `std.mem.find`, `pkg.memo`.
    fn may_reach(file: *const IntoFile, text: []const u8, path: []const u8) bool {
        const binding = file.bindings.get(first_name(text)) orelse return true;
        if (file.imported[binding.import].path.len > 0) {
            return matches_resolved_target(path, file.imported[binding.import]);
        }
        const target = file.extracted.facts.imports[binding.import].target;
        var words = std.mem.tokenizeAny(u8, target, "/.:\\{}, ;\"'@");
        while (words.next()) |word| {
            var parts = std.mem.tokenizeScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (std.mem.eql(u8, std.fs.path.stem(part), word)) return true;
            }
        }
        return false;
    }
};

const Proof = struct { via: Via, place: IntoIndex.Place, name: []const u8 };
const RefProof = struct { target: IntoTarget, via: Via };

/// The join of `symbols{kind="calls", into=...}` for one call at a time.
const IntoJoin = struct {
    arena: Allocator,
    index: *const IntoIndex,
    modules: *repo_query.LazyModules,

    const Reached = struct { target: ResolvedImport, name: []const u8, owner: []const u8 };

    /// Where the import of the first name of `text` leads: a file or folder under `into`, or null.
    /// `resolved` and `resolved_path` are what the aliases of the file make of `text`.
    fn reach(
        join: IntoJoin,
        file: *const IntoFile,
        text: []const u8,
        resolved: []const u8,
        resolved_path: []const u8,
    ) Allocator.Error!?Reached {
        const parts = universal.split_callee_parts(text);
        if (file.bindings.get(first_name(text))) |binding| {
            const target = file.imported[binding.import];
            if (join.index.covers(target.path)) return .{
                .target = target,
                .name = if (parts.receiver.len == 0) binding.original else parts.leaf,
                .owner = if (std.mem.eql(u8, parts.receiver, binding.name))
                    binding.original
                else
                    last_name(parts.receiver),
            };
        }
        const path = try join.modules.file_of(join.arena, file.path, resolved_path);
        // A relative import that the resolver of `imports` reads has no extension here.
        if (!join.index.covers(path) or std.fs.path.extension(path).len == 0) return null;
        const own = universal.split_callee_parts(resolved);
        return .{
            .target = ResolvedImport.file(path),
            .name = own.leaf,
            .owner = last_name(own.receiver),
        };
    }

    /// The definition of `name` in a file whose names are all visible: `#include "kit.h"`.
    fn visible(join: IntoJoin, file: *const IntoFile, name: []const u8) ?IntoIndex.Place {
        for (file.extracted.facts.bindings) |binding| {
            const target = file.imported[binding.import];
            if (binding.name.len > 0 or !join.index.covers(target.path)) continue;
            if (file.extracted.facts.imports[binding.import].kind != .include) continue;
            const place = join.index.find(name, "", target) orelse continue;
            if (matches_resolved_target(place.path, target)) return place;
        }
        return null;
    }

    fn proof_of(
        join: IntoJoin,
        file: *const IntoFile,
        source: []const u8,
        at: usize,
    ) Allocator.Error!?Proof {
        const calls = file.extracted.rows;
        const call = calls[at];
        const leaf = universal.split_callee_parts(call.callee).leaf;
        const receiver = receiver_text(source, call, leaf);
        // `.init(x)`: the type that has the name is not in the call.
        if (receiver.len == 0 and call.callee[0] == '.') return null;
        if (std.mem.findAny(u8, receiver, "([{ \n") == null) {
            const end = receiver_end(source, call, leaf) + leaf.len;
            const text = if (receiver.len == 0) leaf else source[call.start_byte..][0..end];
            if (try join.simple_proof(file, call, text, receiver, leaf)) |proof| return proof;
        } else if (receiver[receiver.len - 1] == ')') {
            // The calls of one chain start at the same byte; the last row is its head.
            var head = at;
            while (head + 1 < calls.len and calls[head + 1].start_byte == call.start_byte) {
                head += 1;
            }
            if (head == at + 1) if (try join.proof_of(file, source, head)) |proof| switch (proof.via) {
                .import, .type => {
                    // `Box().pack()`, or `Box.make().pack()`. The type of another result, as of
                    // `box.items()`, is not known.
                    const from = universal.split_callee_parts(calls[head].callee).receiver;
                    const is_static = proof.place.owner.len > 0 and
                        file.names_place(from, proof.place);
                    if (!is_static and !is_type(proof.place.kind)) return null;
                    const owner = if (is_static) proof.place.owner else proof.name;
                    const file_target = ResolvedImport.file(proof.place.path);
                    const found = join.index.find_method(leaf, owner, file_target) orelse
                        return null;
                    if (found.owner.len == 0) return null;
                    return .{ .via = .chain, .place = found, .name = leaf };
                },
                .chain, .name, .text => {},
            };
        }
        return join.name_proof(file, call, receiver, leaf);
    }

    /// The proof of a call whose callee has only names: `f`, `kit.f`, `ctx.f`.
    fn simple_proof(
        join: IntoJoin,
        file: *const IntoFile,
        call: universal.CallRow,
        text: []const u8,
        receiver: []const u8,
        leaf: []const u8,
    ) Allocator.Error!?Proof {
        const index = join.index;
        // `const { f } = require("./kit")` is a definition and an import.
        const is_bound = file.bindings.contains(leaf);
        if (receiver.len == 0 and !is_bound and file.defined.contains(leaf)) {
            if (!index.covers(file.path)) return null;
            const place = index.find(leaf, "", ResolvedImport.file(file.path)) orelse return null;
            if (!std.mem.eql(u8, place.path, file.path) and
                !index.has_named_reexport(file.path, leaf))
            {
                return null;
            }
            return .{ .via = .import, .place = place, .name = place.name };
        }
        if (try join.reach(file, text, call.resolved_callee, call.resolved_path)) |to| {
            if (index.find(to.name, to.owner, to.target)) |place| {
                return .{ .via = .import, .place = place, .name = place.name };
            }
        }
        if (receiver.len == 0 and !is_bound) {
            const place = join.visible(file, leaf) orelse return null;
            return .{ .via = .import, .place = place, .name = place.name };
        }
        return join.typed_member_proof(file, receiver, leaf, call.line, call.start_byte);
    }

    /// Proves a member access `receiver.member` via a same-file type/object or a declared receiver
    /// type whose definition lives in `into`.
    fn typed_member_proof(
        join: IntoJoin,
        file: *const IntoFile,
        receiver: []const u8,
        member: []const u8,
        line: u32,
        start_byte: u32,
    ) Allocator.Error!?Proof {
        const index = join.index;
        const typed = file.type_of(receiver, line, start_byte);
        const type_name = if (typed) |t| t.type_name else receiver;
        if (index.covers(file.path)) if (file.defined.get(type_name)) |kind| {
            const own = index.find_method(member, type_name, ResolvedImport.file(file.path));
            if (own) |place| {
                // An object, `const kit = { pack() {} }`, or a name for the type of the file.
                const is_in_file = std.mem.eql(u8, place.path, file.path);
                const is_object = kind == .constant or typed != null;
                if (is_type(kind) or (is_in_file and is_object)) {
                    return .{ .via = .type, .place = place, .name = place.name };
                }
            } else if (is_type(kind)) return null;
        };
        const t = typed orelse return null;
        const place = if (try join.reach(file, t.type_name, t.resolved_type, t.resolved_path)) |to|
            index.find_method(member, to.name, to.target) orelse return null
        else blk: {
            if (file.bindings.contains(t.type_name)) return null;
            const seen = join.visible(file, t.type_name) orelse return null;
            const seen_target = ResolvedImport.file(seen.path);
            break :blk index.find_method(member, t.type_name, seen_target) orelse return null;
        };
        return .{ .via = .type, .place = place, .name = place.name };
    }
    /// The proof by the name: nothing outside `into` defines it, and no type or import of the call
    /// names another place. A method of the language or of a library can have the same name, so a
    /// receiver must have the type or name the type or the module, and `f()` is no method.
    fn name_proof(
        join: IntoJoin,
        file: *const IntoFile,
        call: universal.CallRow,
        receiver: []const u8,
        leaf: []const u8,
    ) ?Proof {
        const index = join.index;
        if (!index.is_complete or index.outside.contains(leaf)) return null;
        const places = index.inside.getPtr(leaf) orelse return null;
        var place = places.items[0];
        if (file.type_of(receiver, call.line, call.start_byte)) |typed| {
            const owner = universal.split_callee_parts(typed.type_name).leaf;
            var matched: ?IntoIndex.Place = null;
            for (places.items) |candidate| {
                const type_name = if (candidate.owner.len > 0)
                    candidate.owner
                else
                    std.fs.path.stem(candidate.path);
                if (!std.mem.eql(u8, type_name, owner)) continue;
                if (matched != null and
                    !std.mem.eql(u8, candidate.path, matched.?.path)) return null;
                matched = candidate;
            }
            place = matched orelse return null;
            if (!file.may_reach(typed.type_name, place.path)) return null;
        } else if (receiver.len == 0) {
            // A global of the language can have the name too: an import or the folder tells.
            const is_near = std.mem.eql(u8, dir_name(file.path), dir_name(place.path));
            if (place.owner.len > 0) return null;
            if (!is_near and !file.bindings.contains(leaf)) return null;
        } else if (!file.names_place(receiver, place)) return null;
        if (!file.may_reach(if (receiver.len > 0) receiver else leaf, place.path)) return null;
        for (places.items) |other| {
            const same = std.mem.eql(u8, other.owner, place.owner) and
                (place.owner.len > 0 or std.mem.eql(u8, other.path, place.path));
            if (!same) return null;
        }
        return .{ .via = .name, .place = place, .name = leaf };
    }

    fn ref_proof(
        join: IntoJoin,
        file: *const IntoFile,
        ref: universal.RefRow,
    ) Allocator.Error!?RefProof {
        if (!ref.is_member) return join.bare_ref_proof(file, ref);
        return join.qualified_ref_proof(file, ref.qualifier, ref);
    }

    /// False when no ref of `file` can have a proof: `into` does not cover the file, and no
    /// import of it and no path of its aliases leads into `into`. Each proof of `ref_proof` needs
    /// one of these (the declared types take their paths from the aliases).
    fn may_prove_refs(join: IntoJoin, file: *const IntoFile) Allocator.Error!bool {
        if (join.index.covers(file.path)) return true;
        for (file.imported) |imp| {
            if (join.index.covers(imp.path)) return true;
        }
        for (file.extracted.facts.aliases) |alias| {
            if (alias.resolved_path.len == 0) continue;
            const path = try join.modules.file_of(join.arena, file.path, alias.resolved_path);
            if (join.index.covers(path)) return true;
        }
        return false;
    }

    fn bare_ref_proof(
        join: IntoJoin,
        file: *const IntoFile,
        ref: universal.RefRow,
    ) Allocator.Error!?RefProof {
        const index = join.index;
        if (file.bindings.get(ref.name)) |binding| {
            const imp = file.imported[binding.import];
            if (!index.covers(imp.path)) return null;
            const is_mod = if (file.aliases.get(ref.name)) |a| a.is_module else false;
            if (!is_mod and binding.original.len > 0) {
                if (index.find(binding.original, "", imp)) |place| {
                    return .{
                        .target = try target_of(join.arena, place, place.name),
                        .via = .import,
                    };
                }
            }
            return .{ .target = .module(imp.path), .via = .import };
        }
        if (file.aliases.get(ref.name)) |alias| {
            const expr = if (alias.raw.len > 0 and file.bindings.contains(first_name(alias.raw)))
                alias.raw
            else
                alias.resolved;
            if (try join.reach(file, expr, alias.resolved, alias.resolved_path)) |to| {
                if (alias.is_module) {
                    return .{ .target = .module(to.target.path), .via = .import };
                }
                if (index.find(to.name, to.owner, to.target)) |place| {
                    return .{
                        .target = try target_of(join.arena, place, place.name),
                        .via = .import,
                    };
                }
            }
            if (file.bindings.get(first_name(expr))) |b| {
                if (!index.covers(file.imported[b.import].path)) return null;
            }
        }
        if (index.covers(file.path)) {
            const file_target = ResolvedImport.file(file.path);
            if (index.find(ref.name, ref.enclosing_type, file_target)) |place| {
                if (std.mem.eql(u8, place.path, file.path) or
                    index.has_named_reexport(file.path, ref.name))
                {
                    return .{
                        .target = try target_of(join.arena, place, place.name),
                        .via = .import,
                    };
                }
            }
        }
        if (!file.defined.contains(ref.name)) {
            if (join.visible(file, ref.name)) |place| {
                return .{
                    .target = try target_of(join.arena, place, place.name),
                    .via = .import,
                };
            }
        }
        return null;
    }

    fn qualified_ref_proof(
        join: IntoJoin,
        file: *const IntoFile,
        qualifier: []const u8,
        ref: universal.RefRow,
    ) Allocator.Error!?RefProof {
        if (qualifier.len == 0) return null;
        const index = join.index;
        const head = first_name(qualifier);
        const full_text = try join.arena.print("{s}.{s}", .{ qualifier, ref.name });
        var reach_text = full_text;
        var resolved_text = full_text;
        var resolved_path: []const u8 = "";
        if (file.aliases.get(head)) |alias| {
            const tail = qualifier[head.len..];
            resolved_text = try join.arena.print(
                "{s}{s}.{s}",
                .{ alias.resolved, tail, ref.name },
            );
            resolved_path = alias.resolved_path;
            if (!file.bindings.contains(head) and
                resolved_path.len == 0 and
                file.bindings.contains(first_name(resolved_text)))
            {
                reach_text = resolved_text;
            }
        }
        if (try join.reach(file, reach_text, resolved_text, resolved_path)) |to| {
            if (index.find(to.name, to.owner, to.target)) |place| {
                return .{
                    .target = try target_of(join.arena, place, place.name),
                    .via = .import,
                };
            }
        }
        const proof = try join.typed_member_proof(
            file,
            qualifier,
            ref.name,
            ref.line,
            ref.start_byte,
        ) orelse return null;
        return .{
            .target = try target_of(join.arena, proof.place, proof.name),
            .via = proof.via,
        };
    }
};

fn covers_whole_repo(req: QueryRequest) bool {
    if (req.files.len > 0 or req.glob.len > 0 or req.lang.len > 0) return false;
    if (req.roots.len > 0) {
        return req.roots.len == 1 and repo_query.root_covers_path(req.roots[0], ".");
    }
    return repo_query.root_covers_path(req.path, ".");
}

/// The calls or the refs of `found` into the folder or file `req.into`: a join of their rows with
/// the definitions under it and the imports that resolve to it.
fn execute_into(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
    found: file_query.DiscoveryResult,
    test_note: []const u8,
) Allocator.Error!QueryResult {
    const into = try into_path(io, arena, root_dir, req.into) orelse
        return into_path_error(arena, req.into);
    var worker_arenas: [GRAPH_WORKERS_MAX]std.heap.ArenaAllocator =
        @splat(.init(std.heap.smp_allocator));
    defer for (&worker_arenas) |*a| a.deinit();
    var highlighter: Highlighter = .{ .io = io, .arena = .init(std.heap.smp_allocator) };
    defer highlighter.deinit();
    var truncated = found.truncated;

    var disk: tree_module.DiskTree = .{ .io = io, .root = root_dir };
    const tree = req.tree orelse disk.tree();
    const import_cfg = try import_config.ImportConfig.load(io, arena, tree, null);
    var modules: repo_query.LazyModules = .{ .tree = tree };
    var resolver: ImportResolverState = .{
        .config = import_cfg,
        .zig_modules = &modules.roots,
    };

    var index: IntoIndex = .{ .into = into };
    if (covers_whole_repo(req) and !found.truncated) {
        index.is_complete = true;
        var inside: std.ArrayList(file_query.DiscoveredFile) = .empty;
        for (found.files) |file| {
            if (index.covers(file.path)) try inside.append(arena, file);
        }
        try index.add_files(
            io,
            arena,
            root_dir,
            tree,
            &worker_arenas,
            inside.items,
            &import_cfg,
            &modules,
            &resolver,
            req.stop,
            req.ir,
        );
    } else {
        const into_found = try discover_path(
            io,
            arena,
            root_dir,
            .{ .table = req.table, .tree = req.tree },
            into,
            bounds,
        );
        if (into_found.error_text.len > 0) {
            return file_query.fail_result(into_found.error_text);
        }
        truncated = truncated or into_found.truncated;
        try index.add_files(
            io,
            arena,
            root_dir,
            tree,
            &worker_arenas,
            into_found.files,
            &import_cfg,
            &modules,
            &resolver,
            req.stop,
            req.ir,
        );
    }
    truncated = truncated or index.truncated;
    const table: IntoTable = .of(req.into_kind);
    const filter: IntoFilter = try .init(arena, table, req.where);
    if (!truncated and index.inside.count() == 0 and index.reexport_names.count() == 0) {
        // No definition and no re-export under a complete `into`: no row can target it, so
        // the scan of the repository is skipped.
        const empty = try into_result(
            arena,
            &.{},
            table,
            filter,
            found.files.len,
            truncated,
            req,
            bounds,
        );
        const empty_note = try join_notes(
            arena,
            try join_notes(arena, try empty_into_note(arena, into, found.files), test_note),
            try import_cfg.fault_note(arena),
        );
        return append_notes(arena, empty, 0, .none, empty_note);
    }
    const name_pf: CalleePrefilter = if (req.into_kind == .refs)
        try extract_where_column_prefilter(arena, req.where, "name")
    else
        .{};
    var want_name_set: std.hash_map.String(void) = .empty;
    const has_exact_name_filter = req.into_kind == .refs and
        name_pf.exact_for_ast and
        name_pf.needles.len > 0;
    if (has_exact_name_filter) {
        for (name_pf.needles) |n| try want_name_set.put(arena, n, {});
    }
    var ref_names: std.hash_map.String(void) = .empty;
    if (req.into_kind == .refs) {
        var inside_it = index.inside.keyIterator();
        while (inside_it.next()) |k| {
            if (!has_exact_name_filter or want_name_set.contains(k.*)) {
                try ref_names.put(arena, k.*, {});
            }
        }
        var reexp_it = index.reexport_names.keyIterator();
        while (reexp_it.next()) |k| {
            if (!has_exact_name_filter or want_name_set.contains(k.*)) {
                try ref_names.put(arena, k.*, {});
            }
        }
    }
    const canon_name = try canonicalize_name_filter(arena, name_pf);
    const few_names = canon_name.names.len <= NEEDLES_SUBSTRING_MAX;
    const ref_needles: []const []const u8 = if (has_exact_name_filter and few_names)
        canon_name.names
    else
        &.{};
    // Many names: one pass over the words of a file instead of one substring scan per name.
    var needle_words: std.hash_map.String(void) = .empty;
    var word_len_max: usize = 0;
    if (has_exact_name_filter and !few_names and all_words(canon_name.names)) {
        for (canon_name.names) |n| {
            try needle_words.put(arena, n, {});
            word_len_max = @max(word_len_max, n.len);
        }
    }
    const files = found.files;
    const want: ExtractWant = .{
        .read = if (req.into_kind == .refs) .refs else .calls,
        .highlighter = &highlighter,
        .index = &index,
        .ref_names = if (req.into_kind == .refs) &ref_names else null,
        .name_filter = if (has_exact_name_filter) &want_name_set else null,
        .import_cfg = &import_cfg,
        .ir = req.ir,
    };
    // A file outside `into` gives its refs below, only when an import or an alias leads in.
    var first_want = want;
    first_want.outside_refs = req.into_kind != .refs;
    const extracted = try extract_calls_parallel(
        io,
        arena,
        &worker_arenas,
        files,
        .{
            .substrings = ref_needles,
            .words = if (needle_words.count() > 0) &needle_words else null,
            .word_len_max = word_len_max,
        },
        .{},
        first_want,
        &.{},
        req.stop,
    );
    for (files, extracted) |file, one| {
        if (!index.covers(file.path)) try index.add(arena, file.path, one);
    }
    const join: IntoJoin = .{ .arena = arena, .index = &index, .modules = &modules };
    const resolved_files = try arena.alloc(IntoFile, found.files.len);
    for (found.files, extracted, resolved_files) |source_file, one, *slot| {
        const imported = try resolve_imports(
            io,
            arena,
            root_dir,
            tree,
            source_file.path,
            one.facts.imports,
            &resolver,
        );
        slot.* = try .init(arena, source_file.path, one, imported);
    }
    if (!first_want.outside_refs) {
        var again: std.ArrayList(file_query.DiscoveredFile) = .empty;
        var again_at: std.ArrayList(usize) = .empty;
        var again_ir: std.ArrayList(?[]align(8) const u8) = .empty;
        var skipped: u32 = 0;
        for (found.files, resolved_files, 0..) |source_file, *file, at| {
            if (index.covers(file.path)) continue;
            if (!try join.may_prove_refs(file)) {
                skipped += 1;
                continue;
            }
            try again.append(arena, source_file);
            try again_at.append(arena, at);
            // The pass-one CodeIr buffer answers again: no second fetch or decode.
            try again_ir.append(arena, extracted[at].ir_buffer);
        }
        const reread = try extract_calls_parallel(
            io,
            arena,
            &worker_arenas,
            again.items,
            .{},
            .{},
            want,
            again_ir.items,
            req.stop,
        );
        if (req.into_stats) |stats| {
            stats.outside_skipped += skipped;
            stats.outside_reread += @intCast(reread.len);
            for (reread) |one| stats.ir_reused += @intFromBool(one.ir_reused);
        }
        for (again_at.items, reread) |at, one| {
            const path = found.files[at].path;
            const imported = try resolve_imports(
                io,
                arena,
                root_dir,
                tree,
                path,
                one.facts.imports,
                &resolver,
            );
            extracted[at] = one;
            resolved_files[at] = try .init(arena, path, one, imported);
        }
    }
    var collect: IntoCollect = .{
        .arena = arena,
        .table = table,
        .filter = filter,
        .where = req.where,
        .prechecks = req.into_cache == null or req.where != null,
        .keeps_all = req.into_cache != null and req.where != null,
        .cacheable = req.into_cache != null,
    };
    var counts: IntoCounts = .{};
    scan: for (found.files, resolved_files, extracted) |source_file, file, one| {
        truncated = truncated or one.truncated;
        const language = universal.language_for_path(file.path).id;
        for (file.imported, one.facts.imports) |imp, raw_imp| {
            if (imp.path.len == 0 and !imp.is_builtin) {
                try IntoCounts.add_named(arena, &counts.no_file, language, raw_imp.target);
            }
        }
        for (one.refs) |ref| {
            const proof = try join.ref_proof(&file, ref) orelse continue;
            if (!try collect.add(.of_ref(file.path, ref, proof), null)) {
                truncated = true;
                break :scan;
            }
        }
        for (one.rows, 0..) |call, at| {
            if (!file.may_hit(&index, call)) continue;
            const leaf = universal.split_callee_parts(call.callee).leaf;
            const places = index.inside.getPtr(leaf);
            var via: Via = .text;
            var target: ?IntoTarget = null;
            if (one.used_fallback) {
                const known = places orelse continue;
                if (index.is_complete and
                    known.items.len == 1 and
                    !index.outside.contains(leaf))
                {
                    target = try target_of(arena, known.items[0], leaf);
                }
            } else if (try join.proof_of(&file, source_file.content, at)) |proof| {
                via = proof.via;
                target = try target_of(arena, proof.place, proof.name);
            } else {
                if (places == null) continue;
                if (req.into_kind == .callers and
                    !callers_into_matches(call.callee, leaf, null, req.callee, req.callees))
                {
                    continue;
                }
                const receiver = receiver_text(source_file.content, call, leaf);
                // The file, or a module outside the repository, defines another one.
                const is_own = file.defined.contains(leaf) and !index.covers(file.path);
                if (receiver.len == 0 and is_own) continue;
                const head = if (receiver.len > 0) receiver else leaf;
                const resolved_inside = if (file.bindings.get(first_name(head))) |b|
                    index.covers(file.imported[b.import].path)
                else
                    false;
                if (!resolved_inside and
                    !file.may_reach(head, places.?.items[0].path))
                {
                    continue;
                }
                try IntoCounts.add_named(arena, &counts.unproved, language, leaf);
                continue;
            }
            if (req.into_kind == .callers and
                !callers_into_matches(
                    call.callee,
                    leaf,
                    if (target) |proved| proved.key else null,
                    req.callee,
                    req.callees,
                ))
            {
                continue;
            }
            const record: IntoRecord = try .of_call(join, file.path, call, target, via);
            if (!try collect.add(record, if (via == .text) language else null)) {
                truncated = true;
                break :scan;
            }
        }
    }
    counts.text = collect.text_counts();
    const result = try into_result(
        arena,
        collect.records.items,
        table,
        filter,
        found.files.len,
        truncated,
        req,
        bounds,
    );
    const zero_hint = if (result.rows.len == 0 and !truncated) blk: {
        if (wanted_into_symbol(req)) |sym| {
            if (!index.inside.contains(sym) and
                !index.reexport_names.contains(sym) and
                index.outside.contains(sym))
            {
                break :blk try arena.print(
                    "note: no definitions of \"{s}\" under \"{s}\"; " ++
                        "definitions exist outside \"{s}\"",
                    .{ sym, into, into },
                );
            }
        }
        break :blk "";
    } else "";
    const base_note = try join_notes(
        arena,
        try into_note(arena, counts, test_note),
        try import_cfg.fault_note(arena),
    );
    const wanted_sym = wanted_into_symbol(req);
    const zero_computed = result.rows.len == 0 and !truncated and wanted_sym != null;
    if (req.into_cache) |cache| {
        if (collect.cacheable and (!truncated or canon_name.hash != 0)) {
            try cache.put(
                into,
                req.into_kind,
                compute_into_scope_hash(req),
                canon_name.hash,
                canon_name.names,
                collect.cache_records(),
                found.files.len,
                truncated,
                base_note,
                zero_computed,
                if (zero_computed) wanted_sym.? else "",
                zero_hint,
            );
        }
    }
    const note = try join_notes(arena, base_note, zero_hint);
    return append_notes(arena, result, 0, .none, note);
}

fn callers_into_matches(
    callee: []const u8,
    leaf: []const u8,
    target: ?[]const u8,
    wanted: []const u8,
    wanted_list: []const []const u8,
) bool {
    if (wanted.len == 0 and wanted_list.len == 0) return true;
    if (callee_matches_request(callee, wanted, wanted_list)) return true;
    if (callee_matches_request(leaf, wanted, wanted_list)) return true;
    if (target) |t| {
        if (callee_matches_request(t, wanted, wanted_list)) return true;
    }
    return false;
}

fn wanted_into_symbol(req: QueryRequest) ?[]const u8 {
    if (req.callee.len > 0) return universal.split_callee_parts(req.callee).leaf;
    if (req.callees.len == 1 and req.callees[0].len > 0) {
        return universal.split_callee_parts(req.callees[0]).leaf;
    }
    const w = req.where orelse return null;
    if (w != .object) return null;
    const cols = [_][]const u8{ "name", "leaf", "callee" };
    for (cols) |col| {
        const cv = w.object.get(col) orelse continue;
        if (cv == .string and cv.string.len > 0) {
            return universal.split_callee_parts(cv.string).leaf;
        }
        if (cv == .object) {
            if (cv.object.get("eq")) |eqv| {
                if (eqv == .string and eqv.string.len > 0) {
                    return universal.split_callee_parts(eqv.string).leaf;
                }
            }
        }
    }
    return null;
}

fn join_notes(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error![]const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return arena.print("{s}\n{s}", .{ a, b });
}

/// The columns of an `into` table and the name of its rows.
pub const IntoTable = struct {
    label: []const u8,
    columns: []const IntoColumn,
    /// The names of `columns`, in the same order.
    names: []const []const u8,

    pub fn of(kind: IntoKind) IntoTable {
        return switch (kind) {
            .refs => .{
                .label = "refs",
                .columns = &REFS_INTO_COLUMNS,
                .names = &REFS_INTO_NAMES,
            },
            .callers => .{
                .label = "callers",
                .columns = &CALLERS_INTO_COLUMNS,
                .names = &CALLERS_INTO_NAMES,
            },
            .none, .calls, .imports => .{
                .label = "calls",
                .columns = &CALLS_INTO_COLUMNS,
                .names = &CALLS_INTO_NAMES,
            },
        };
    }

    fn column(table: IntoTable, name: []const u8) ?IntoColumn {
        const found = std.meta.stringToEnum(IntoColumn, name) orelse return null;
        return if (std.mem.findScalar(IntoColumn, table.columns, found) == null) null else found;
    }
};

/// One call or ref into `into`. A `where` and most aggregations read it as it is; only a row
/// that the query returns becomes a `Row`.
pub const IntoRecord = struct {
    path: []const u8,
    line: u32,
    target: ?[]const u8,
    /// The file, kind and line of the definition that `target` names; `""` and 0 for none.
    target_path: []const u8 = "",
    target_kind: ?Finder.DefKind = null,
    target_line: u32 = 0,
    via: Via,
    /// The name of a ref; the callee of a call.
    name: []const u8,
    enclosing: []const u8,
    enclosing_type: []const u8,
    text: []const u8,
    test_block: ?bool,
    /// Null for a call.
    kind: ?universal.RefKind = null,
    resolved_callee: []const u8 = "",
    resolved_path: []const u8 = "",

    fn of_ref(path: []const u8, ref: universal.RefRow, proof: RefProof) IntoRecord {
        return .{
            .path = path,
            .line = ref.line,
            .target = proof.target.key,
            .target_path = proof.target.path,
            .target_kind = proof.target.kind,
            .target_line = proof.target.line,
            .via = proof.via,
            .name = ref.name,
            .enclosing = ref.enclosing,
            .enclosing_type = ref.enclosing_type,
            .text = ref.text,
            .test_block = ref.test_block,
            .kind = ref.kind,
        };
    }

    fn of_call(
        join: IntoJoin,
        path: []const u8,
        call: universal.CallRow,
        target: ?IntoTarget,
        via: Via,
    ) Allocator.Error!IntoRecord {
        return .{
            .path = path,
            .line = call.line,
            .target = if (target) |found| found.key else null,
            .target_path = if (target) |found| found.path else "",
            .target_kind = if (target) |found| found.kind else null,
            .target_line = if (target) |found| found.line else 0,
            .via = via,
            .name = call.callee,
            .enclosing = call.enclosing,
            .enclosing_type = call.enclosing_type,
            .text = call.text,
            .test_block = call.test_block,
            .resolved_callee = if (call.resolved_callee.len > 0)
                call.resolved_callee
            else
                call.callee,
            .resolved_path = try join.modules.file_of(join.arena, path, call.resolved_path),
        };
    }

    /// The cell of `column`; its text is the text of the record.
    fn cell(record: *const IntoRecord, column: IntoColumn) CellValue {
        return switch (column) {
            .path => .{ .string = record.path },
            .line => .{ .int = record.line },
            .target => if (record.target) |target| .{ .string = target } else .null,
            .via => .{ .string = @tagName(record.via) },
            .name, .callee => .{ .string = record.name },
            .enclosing => .{ .string = record.enclosing },
            .enclosing_type => .{ .string = record.enclosing_type },
            .kind => if (record.kind) |kind| .{ .string = @tagName(kind) } else .null,
            .text => .{ .string = record.text },
            .leaf => .{ .string = universal.split_callee_parts(record.name).leaf },
            .receiver => .{ .string = universal.split_callee_parts(record.name).receiver },
            .resolved_callee => .{ .string = record.resolved_callee },
            .resolved_path => .{ .string = record.resolved_path },
            .test_block => repo_query.block_cell(record.test_block),
            .dir => .{ .string = repo_query.file_dir(record.path) },
            .is_external => .{
                .boolean = repo_query.is_external_callee(record.resolved_callee),
            },
            .target_path => .{ .string = record.target_path },
            .target_kind => .{
                .string = if (record.target_kind) |kind| @tagName(kind) else "",
            },
            .target_line => .{ .int = record.target_line },
        };
    }

    /// The row of the record. Its cells outlive the scan, whose workers own the text.
    pub fn to_row(
        record: *const IntoRecord,
        arena: Allocator,
        table: IntoTable,
    ) Allocator.Error!Row {
        var row: Row = .empty;
        try row.ensureTotalCapacity(arena, table.columns.len);
        for (table.columns, table.names) |column, name| {
            const value = record.cell(column);
            row.putAssumeCapacity(name, switch (column) {
                .path, .dir, .target, .via, .kind, .line, .test_block, .is_external => value,
                .target_kind, .target_line => value,
                else => try clone_cell(arena, value),
            });
        }
        return row;
    }
};

/// What a cell must be. A null cell passes no test.
const CellTest = union(enum) {
    flag: bool,
    equal: []const u8,
    one_of: std.hash_map.String(void),
    contains: []const []const u8,
    prefix: []const []const u8,
    suffix: []const []const u8,

    fn passes(expected: *const CellTest, cell: CellValue) bool {
        const text = switch (cell) {
            .string => |text| text,
            .boolean => |value| return expected.* == .flag and expected.flag == value,
            .null, .int, .float, .list => return false,
        };
        switch (expected.*) {
            .flag => return false,
            .equal => |want| return std.mem.eql(u8, text, want),
            .one_of => |*set| return set.contains(text),
            .contains => |needles| for (needles) |needle| {
                if (std.mem.find(u8, text, needle) != null) return true;
            },
            .prefix => |needles| for (needles) |needle| {
                if (std.mem.startsWith(u8, text, needle)) return true;
            },
            .suffix => |needles| for (needles) |needle| {
                if (std.mem.endsWith(u8, text, needle)) return true;
            },
        }
        return false;
    }
};

/// The clauses of a `where` that a record answers without a `Row`. Each one gives what
/// `file_query.run_pipeline` gives for it.
pub const IntoFilter = struct {
    const Clause = struct { column: IntoColumn, is_negated: bool, expected: CellTest };

    clauses: []const Clause = &.{},
    /// A clause is not in `clauses`, so the general pipeline must read the `where` too.
    has_rest: bool = false,

    pub fn init(
        arena: Allocator,
        table: IntoTable,
        where: ?JsonValue,
    ) Allocator.Error!IntoFilter {
        const wanted = where orelse return .{};
        if (wanted != .object) return .{ .has_rest = true };
        var clauses: std.ArrayList(Clause) = .empty;
        var has_rest = false;
        var it = wanted.object.iterator();
        while (it.next()) |entry| {
            const column = table.column(entry.key_ptr.*) orelse {
                has_rest = true;
                continue;
            };
            const value = entry.value_ptr.*;
            if (value != .object) {
                const op: file_query.WhereOp = if (value == .array) .one_of else .eq;
                const clause = try clause_of(arena, column, op, value);
                if (clause) |one| try clauses.append(arena, one) else has_rest = true;
                continue;
            }
            var ops = value.object.iterator();
            while (ops.next()) |op_entry| {
                const op = std.meta.stringToEnum(file_query.WhereOp, op_entry.key_ptr.*);
                const clause = if (op) |known|
                    try clause_of(arena, column, known, op_entry.value_ptr.*)
                else
                    null;
                if (clause) |one| try clauses.append(arena, one) else has_rest = true;
            }
        }
        return .{ .clauses = clauses.items, .has_rest = has_rest };
    }

    fn clause_of(
        arena: Allocator,
        column: IntoColumn,
        op: file_query.WhereOp,
        value: JsonValue,
    ) Allocator.Error!?Clause {
        const is_negated = switch (op) {
            .ne, .not_in, .not_contains => true,
            .not_prefix, .not_starts_with, .not_suffix, .not_ends_with => true,
            else => false,
        };
        const expected: CellTest = switch (column) {
            .line, .target_line => return null,
            .test_block, .is_external => switch (op) {
                .eq, .ne => if (value == .bool) .{ .flag = value.bool } else return null,
                else => return null,
            },
            else => switch (op) {
                .eq, .ne, .in, .one_of, .any_of, .not_in => switch (value) {
                    .string => |text| .{ .equal = text },
                    .array => |list| blk: {
                        if (op == .eq or op == .ne) return null;
                        var set: std.hash_map.String(void) = .empty;
                        for (list.items) |item| {
                            if (item != .string) return null;
                            try set.put(arena, item.string, {});
                        }
                        break :blk .{ .one_of = set };
                    },
                    else => return null,
                },
                .contains, .not_contains => .{
                    .contains = try needles_of(arena, value) orelse return null,
                },
                .prefix, .starts_with, .not_prefix, .not_starts_with => .{
                    .prefix = try needles_of(arena, value) orelse return null,
                },
                .suffix, .ends_with, .not_suffix, .not_ends_with => .{
                    .suffix = try needles_of(arena, value) orelse return null,
                },
                else => return null,
            },
        };
        return .{ .column = column, .is_negated = is_negated, .expected = expected };
    }

    /// One text, or the texts of a list; an empty text in a list matches nothing.
    fn needles_of(arena: Allocator, value: JsonValue) Allocator.Error!?[]const []const u8 {
        var needles: std.ArrayList([]const u8) = .empty;
        switch (value) {
            .string => |text| try needles.append(arena, text),
            .array => |list| for (list.items) |item| {
                if (item == .string and item.string.len > 0) try needles.append(arena, item.string);
            },
            else => return null,
        }
        return needles.items;
    }

    fn admits(filter: IntoFilter, record: *const IntoRecord) bool {
        for (filter.clauses) |*clause| {
            const passes = clause.expected.passes(record.cell(clause.column));
            if (passes == clause.is_negated) return false;
        }
        return true;
    }

    /// As `admits`, and reads the clauses that are not in `clauses` from the row of the record.
    fn keeps(
        filter: IntoFilter,
        arena: Allocator,
        table: IntoTable,
        record: *const IntoRecord,
        where: ?JsonValue,
    ) Allocator.Error!bool {
        if (!filter.admits(record)) return false;
        if (!filter.has_rest) return true;
        return file_query.matches_where_precheck(try record.to_row(arena, table), where);
    }
};

/// The groups of an `agg` over records, counted without their rows. Each value is what
/// `file_query.run_pipeline` gives for the same records.
const IntoTally = struct {
    const Op = enum { count, count_if, count_distinct, sum, min, max };
    /// The argument of `count(*)`.
    const AllRows = enum { @"*" };
    const Spec = struct {
        name: []const u8,
        op: Op,
        /// Null counts every record.
        column: ?IntoColumn,
        pred: repo_query.CountIfPred = .truthy,
    };
    const Sum = struct { total: f64 = 0, int_total: i64 = 0, is_int: bool = true };
    const State = union(enum) {
        count: i64,
        distinct: std.hash_map.String(void),
        sum: Sum,
        best: CellValue,
    };
    const Group = struct { cells: []const CellValue, states: []State };

    arena: Allocator,
    group: []const IntoColumn,
    specs: []const Spec,
    groups: std.array_hash_map.String(Group) = .empty,
    key: std.ArrayList(u8) = .empty,
    files: std.hash_map.String(void) = .empty,
    count: usize = 0,

    /// Null when a column or an aggregation needs the rows, or is not valid.
    fn init(
        arena: Allocator,
        table: IntoTable,
        group: []const []const u8,
        agg: ?JsonValue,
    ) Allocator.Error!?IntoTally {
        const columns = try arena.alloc(IntoColumn, group.len);
        for (group, columns) |name, *column| column.* = table.column(name) orelse return null;
        var specs: std.ArrayList(Spec) = .empty;
        if (agg) |wanted| {
            if (wanted != .object or wanted.object.count() == 0) return null;
            var it = wanted.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .string) return null;
                const spec = parse_spec(table, entry.key_ptr.*, entry.value_ptr.string);
                try specs.append(arena, spec orelse return null);
            }
        } else {
            try specs.append(arena, .{ .name = "count", .op = .count, .column = null });
        }
        return .{ .arena = arena, .group = columns, .specs = specs.items };
    }

    /// `count`, `count(*)`, or an operator with a column of the table.
    fn parse_spec(table: IntoTable, name: []const u8, raw: []const u8) ?Spec {
        const text = std.mem.trim(u8, raw, " \t");
        if (std.meta.stringToEnum(Op, text) == .count) {
            return .{ .name = name, .op = .count, .column = null };
        }
        const open = std.mem.findScalar(u8, text, '(') orelse return null;
        if (text[text.len - 1] != ')') return null;
        const op = std.meta.stringToEnum(Op, std.mem.trim(u8, text[0..open], " \t")) orelse
            return null;
        const field = std.mem.trim(u8, text[open + 1 .. text.len - 1], " \t");
        switch (op) {
            .count => if (field.len == 0 or std.meta.stringToEnum(AllRows, field) != null) {
                return .{ .name = name, .op = op, .column = null };
            },
            .count_if => {
                const parsed = repo_query.parse_count_if_expr(field) orelse return null;
                return .{
                    .name = name,
                    .op = op,
                    .column = table.column(parsed.field) orelse return null,
                    .pred = parsed.pred,
                };
            },
            .count_distinct, .sum, .min, .max => {},
        }
        return .{ .name = name, .op = op, .column = table.column(field) orelse return null };
    }

    fn add(tally: *IntoTally, record: *const IntoRecord) Allocator.Error!void {
        const arena = tally.arena;
        tally.count += 1;
        if (record.path.len > 0) try tally.files.put(arena, record.path, {});
        tally.key.clearRetainingCapacity();
        for (tally.group, 0..) |column, index| {
            if (index > 0) try tally.key.append(arena, 0x1f);
            try tally.key.appendSlice(arena, try record.cell(column).format_text(arena));
        }
        const slot = try tally.groups.getOrPut(arena, tally.key.items);
        if (!slot.found_existing) {
            slot.key_ptr.* = try arena.dupe(u8, tally.key.items);
            const cells = try arena.alloc(CellValue, tally.group.len);
            for (tally.group, cells) |column, *cell| cell.* = record.cell(column);
            slot.value_ptr.* = .{ .cells = cells, .states = try tally.start() };
        }
        for (tally.specs, slot.value_ptr.states) |spec, *state| {
            const column = spec.column orelse {
                state.count += 1;
                continue;
            };
            try update(arena, spec, state, record.cell(column));
        }
    }

    fn start(tally: *const IntoTally) Allocator.Error![]State {
        const states = try tally.arena.alloc(State, tally.specs.len);
        for (tally.specs, states) |spec, *state| state.* = switch (spec.op) {
            .count, .count_if => .{ .count = 0 },
            .count_distinct => .{ .distinct = .empty },
            .sum => .{ .sum = .{} },
            .min, .max => .{ .best = .null },
        };
        return states;
    }

    fn update(
        arena: Allocator,
        spec: Spec,
        state: *State,
        cell: CellValue,
    ) Allocator.Error!void {
        switch (spec.op) {
            .count => state.count += @intFromBool(cell != .null),
            .count_if => {
                state.count += @intFromBool(repo_query.eval_count_if_cell(cell, spec.pred));
            },
            .count_distinct => if (cell != .null) {
                try state.distinct.put(arena, try cell.format_text(arena), {});
            },
            .sum => {
                const number = cell.as_number() orelse return;
                state.sum.total += number;
                if (cell != .int) {
                    state.sum.is_int = false;
                } else if (state.sum.is_int) {
                    const sum, const overflow = @addWithOverflow(state.sum.int_total, cell.int);
                    if (overflow != 0) state.sum.is_int = false else state.sum.int_total = sum;
                }
            },
            .min, .max => {
                if (cell == .null) return;
                const order = repo_query.compare_cells(cell, state.best);
                const is_better = order == if (spec.op == .min) std.math.Order.lt else .gt;
                if (state.best == .null or is_better) state.best = cell;
            },
        }
    }

    /// One row for each group, in the order of the first record of each.
    fn rows(tally: *IntoTally, group: []const []const u8) Allocator.Error![]Row {
        const arena = tally.arena;
        if (tally.groups.count() == 0 and group.len == 0) {
            try tally.groups.put(arena, "", .{ .cells = &.{}, .states = try tally.start() });
        }
        const out = try arena.alloc(Row, tally.groups.count());
        for (tally.groups.values(), out) |one, *row| {
            row.* = .empty;
            for (group, one.cells) |name, cell| {
                try row.put(arena, name, try clone_cell(arena, cell));
            }
            for (tally.specs, one.states) |spec, state| {
                try row.put(arena, spec.name, switch (state) {
                    .count => |n| .{ .int = n },
                    .distinct => |set| .{ .int = set.count() },
                    .sum => |sum| if (sum.is_int)
                        .{ .int = sum.int_total }
                    else
                        .{ .float = sum.total },
                    .best => |cell| try clone_cell(arena, cell),
                });
            }
        }
        return out;
    }
};

/// The result of the query of `req` over `records`: the records that `filter` admits are counted
/// as they are when the aggregation can be, else they go to the general pipeline as rows.
pub fn into_result(
    arena: Allocator,
    records: []const IntoRecord,
    table: IntoTable,
    filter: IntoFilter,
    files_scanned: usize,
    truncated: bool,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const pipe: file_query.PipelineSpec = .{
        .where = req.where,
        .select = req.select,
        .group = req.group,
        .agg = req.agg,
        .order = req.order,
        .limit = req.limit,
        .text_limit = req.text_limit,
        .offset = req.offset,
        .grouped_output = req.grouped_output orelse (req.group.len == 0),
        .raw_tail_col = null,
    };
    const has_groups = req.group.len > 0 or req.agg != null;
    const tally_or_null: ?IntoTally = if (has_groups and !filter.has_rest)
        try .init(arena, table, req.group, req.agg)
    else
        null;
    var tally = tally_or_null orelse {
        var rows: std.ArrayList(Row) = .empty;
        for (records) |*record| {
            if (filter.admits(record)) try rows.append(arena, try record.to_row(arena, table));
        }
        return file_query.run_pipeline(
            arena,
            rows.items,
            table.names,
            table.label,
            files_scanned,
            truncated,
            pipe,
            bounds,
        );
    };
    // The pipeline checks the columns and the operators of the query, also with no rows.
    const checked = try file_query.run_pipeline(
        arena,
        &.{},
        table.names,
        table.label,
        files_scanned,
        truncated,
        pipe,
        bounds,
    );
    if (checked.failed) return checked;
    for (records) |*record| {
        if (filter.admits(record)) try tally.add(record);
    }
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, req.group);
    for (tally.specs) |spec| try names.append(arena, spec.name);
    var result = try file_query.run_pipeline(
        arena,
        try tally.rows(req.group),
        names.items,
        table.label,
        files_scanned,
        truncated,
        .{
            .select = pipe.select,
            .order = pipe.order,
            .limit = pipe.limit,
            .text_limit = pipe.text_limit,
            .offset = pipe.offset,
            .grouped_output = pipe.grouped_output and req.group.len == 0,
            // `order` may name a column of the table that the groups do not have.
            .optional_columns = table.names,
        },
        bounds,
    );
    result.totals_rows = tally.count;
    result.totals_files = tally.files.count();
    return result;
}

/// `test_note` and what the rows of an `into` result do not prove or do not hold.
fn into_note(
    arena: Allocator,
    counts: IntoCounts,
    test_note: []const u8,
) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, test_note);
    if (counts.text.count() > 0) {
        try text.print(arena, "{s}into: rows via=\"text\", not proved, no grammar:", .{
            if (text.items.len > 0) "\n" else "",
        });
        for (counts.text.keys(), counts.text.values(), 0..) |language, count, i| {
            try text.print(arena, "{s} {s} {d}", .{
                if (i > 0) "," else "",
                language,
                count,
            });
        }
    }
    const named_lines = [_]struct { IntoCounts.NamedByLanguage, []const u8 }{
        .{
            counts.no_file,
            "into: imports with no file (a library, or a form that does not " ++
                "resolve to a file yet), so uses can be missing here:",
        },
        .{
            counts.unproved,
            "into: calls with no row, their name is defined there but not proved:",
        },
    };
    for (named_lines) |entry| {
        const by_language, const label = entry;
        if (by_language.count() == 0) continue;
        try text.print(arena, "{s}{s}", .{ if (text.items.len > 0) "\n" else "", label });
        for (by_language.keys(), by_language.values(), 0..) |language, item, i| {
            const sep = if (i > 0) "," else "";
            if (item.names.items.len > 0) {
                const names = try std.mem.join(arena, ", ", item.names.items);
                try text.print(arena, "{s} {s} {d} ({s})", .{ sep, language, item.count, names });
            } else {
                try text.print(arena, "{s} {s} {d}", .{ sep, language, item.count });
            }
        }
    }
    return text.items;
}

const FallbackKind = enum {
    none,
    no_grammar,
    parse_failed,
    mixed,

    fn merge(self: FallbackKind, other: FallbackKind) FallbackKind {
        if (self == .none) return other;
        if (other == .none or self == other) return self;
        return .mixed;
    }

    fn detail(self: FallbackKind) []const u8 {
        return switch (self) {
            .none, .no_grammar => "no tree-sitter grammar; approximate",
            .parse_failed => "tree-sitter parse failed; approximate",
            .mixed => "no tree-sitter grammar or parse failed; approximate",
        };
    }
};

fn append_notes(
    arena: Allocator,
    result: QueryResult,
    fallback_files: usize,
    fallback_kind: FallbackKind,
    test_note: []const u8,
) Allocator.Error!QueryResult {
    if (result.failed) return result;
    var out = result;
    out.test_note = test_note;
    if (test_note.len > 0) {
        const base = std.mem.trimEnd(u8, out.text, "\n");
        out.text = try arena.print("{s}\n{s}\n", .{ base, test_note });
    }
    if (fallback_files == 0) return out;
    const base = std.mem.trimEnd(u8, out.text, "\n");
    out.text = try arena.print(
        "{s}\nfallback: {d} {s} used line/text fallback ({s}); {s}\n",
        .{
            base,
            fallback_files,
            if (fallback_files == 1) "file" else "files",
            fallback_kind.detail(),
            if (fallback_kind == .no_grammar) TestScope.NO_GRAMMAR else TestScope.NOT_KNOWN,
        },
    );
    return out;
}

const CallsFallbackResult = struct {
    rows: []const universal.CallRow,
    used_fallback: bool,
    parse_failed: bool = false,
    defs: []const Finder.Def = &.{},
    /// Only with `into`.
    facts: universal.IntoFacts = .{},
    refs: []const universal.RefRow = &.{},
    /// A limit of one file stopped the walk.
    truncated: bool = false,
    /// The CodeIr buffer that answered, in a graph arena; a later pass reads it again.
    ir_buffer: ?[]align(8) const u8 = null,
    /// The rows came from the buffer of an earlier pass, with no fetch.
    ir_reused: bool = false,
};

/// What `extract_calls_parallel` reads of each file; `into` needs more than the calls.
const ExtractWant = struct {
    read: enum { defs, calls, refs } = .calls,
    /// When `.read == .defs`, also extract imports, bindings, and aliases (without types).
    facts: bool = false,
    /// Set: also the imports, the names that they bind and the declared types.
    highlighter: ?*Highlighter = null,
    /// The declared types are read only in a file with a call to a name in it.
    index: ?*const IntoIndex = null,
    /// Precomputed candidate ref names from `index` when `.read == .refs`.
    ref_names: ?*const std.hash_map.String(void) = null,
    /// Optional exact `where.name` filter set for `.refs` so local bindings/aliases narrow too.
    name_filter: ?*const std.hash_map.String(void) = null,
    /// Preloaded import config for runtime-overridable alias extraction.
    import_cfg: ?*const import_config.ImportConfig = null,
    /// CodeIr buffers that answer instead of a parse; null: every file is parsed.
    ir: ?IrSource = null,
    /// False: a file that `index` does not cover gives its facts but no refs.
    outside_refs: bool = true,
    /// The facts but no refs; `for_file` sets it.
    no_refs: bool = false,

    /// What to read of the file `path`.
    fn for_file(want: ExtractWant, path: []const u8) ExtractWant {
        if (want.outside_refs) return want;
        const index = want.index orelse return want;
        var own = want;
        own.no_refs = !index.covers(path);
        return own;
    }
    fn needs_types(want: ExtractWant, calls: []const universal.CallRow) bool {
        const index = want.index orelse return false;
        if (want.read == .refs) return false;
        for (calls) |call| {
            const parts = universal.split_callee_parts(call.callee);
            if (parts.receiver.len > 0 and index.inside.contains(parts.leaf)) return true;
        }
        return false;
    }
};

/// True for a file of a language that `calls` reads, with a grammar or without one.
pub fn is_code_path(path: []const u8) bool {
    return !is_non_code_data_ext(path) and universal.language_for_path(path).id.len > 0;
}
fn is_non_code_data_ext(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    const non_code = [_][]const u8{
        "txt",  "md",  "markdown", "rst", "json", "jsonl", "yaml", "yml",
        "toml", "csv", "tsv",      "svg", "xml",  "lock",  "log",  "patch",
        "diff",
    };
    for (non_code) |item| {
        if (std.ascii.eqlIgnoreCase(ext, item)) return true;
    }
    return false;
}
const GRAPH_WORKERS_MAX: usize = 8;

fn graph_worker_count(file_count: usize) usize {
    if (file_count < 4) return 1;
    const cpus: usize = std.Thread.getCpuCount() catch 4;
    return @max(1, @min(@min(cpus, GRAPH_WORKERS_MAX), file_count / 2));
}

/// The import rows of one file: from its CodeIr buffer when `ir` has one, else parsed.
fn file_imports(
    arena: Allocator,
    parser: *universal.ReusedParser,
    file: file_query.DiscoveredFile,
    config: ?*const import_config.ImportConfig,
    stop: ?Stop,
    ir: ?IrSource,
    worker: u32,
) Allocator.Error!universal.ImportsFallbackResult {
    if (ir) |source| {
        if (source.buffer(worker, arena, file.path, file.content, file.stamp, stop)) |buffer| {
            const view: code_ir.CodeIr.View = .init(buffer);
            const source_view: code_ir.materialize.SourceView = .{
                .path = file.path,
                .content = file.content,
            };
            const rows = code_ir.materialize.imports(arena, view, source_view) catch |err|
                switch (err) {
                    error.OutOfMemory => |oom| return oom,
                    error.SourceMismatch => null,
                };
            if (rows) |found| {
                if (!source.shadow) {
                    return .{ .rows = found, .used_fallback = false, .parse_failed = false };
                }
                const parsed = try universal.extract_imports_with_parser(
                    arena,
                    parser,
                    file.path,
                    file.content,
                    config,
                    stop,
                );
                const ImportRows = []const universal.ImportRow;
                const diffs = repo_query.rows_diffs(ImportRows, parsed.rows, found);
                source.note_shadow(diffs);
                return parsed;
            }
        }
    }
    return universal.extract_imports_with_parser(
        arena,
        parser,
        file.path,
        file.content,
        config,
        stop,
    );
}

fn extract_imports_parallel(
    io: Io,
    arena: Allocator,
    worker_arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
    files: []const file_query.DiscoveredFile,
    config: ?*const import_config.ImportConfig,
    stop: ?Stop,
    ir: ?IrSource,
) Allocator.Error![]universal.ImportsFallbackResult {
    const results = try arena.alloc(universal.ImportsFallbackResult, files.len);
    for (results) |*r| r.* = .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    const workers = graph_worker_count(files.len);
    if (workers <= 1) {
        var parser: universal.ReusedParser = .{};
        defer parser.deinit();
        for (files, 0..) |file, idx| {
            results[idx] = try file_imports(arena, &parser, file, config, stop, ir, 0);
        }
        return results;
    }
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        files: []const file_query.DiscoveredFile,
        results: []universal.ImportsFallbackResult,
        arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
        next: *std.atomic.Value(usize),
        config: ?*const import_config.ImportConfig,
        stop: ?Stop,
        ir: ?IrSource,

        fn work(ctx: *@This(), worker: usize) void {
            var parser: universal.ReusedParser = .{};
            defer parser.deinit();
            const w_arena = ctx.arenas[worker].allocator();
            while (true) {
                const idx = ctx.next.fetchAdd(1, .monotonic);
                if (idx >= ctx.files.len) return;
                const f = ctx.files[idx];
                const slot: u32 = @intCast(worker);
                ctx.results[idx] = file_imports(
                    w_arena,
                    &parser,
                    f,
                    ctx.config,
                    ctx.stop,
                    ctx.ir,
                    slot,
                ) catch continue;
            }
        }
    };
    var ctx: Ctx = .{
        .files = files,
        .results = results,
        .arenas = worker_arenas,
        .next = &next,
        .config = config,
        .stop = stop,
        .ir = ir,
    };
    var group: std.Io.Group = .init;
    for (0..workers) |w| {
        group.async(io, Ctx.work, .{ &ctx, w });
    }
    group.await(io) catch {};
    return results;
}

fn extract_calls_parallel(
    io: Io,
    arena: Allocator,
    worker_arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
    files: []const file_query.DiscoveredFile,
    needles: Needles,
    call_filter: universal.NameFilter,
    want: ExtractWant,
    /// Per file, a CodeIr buffer of an earlier pass to read again; empty: none.
    reuse: []const ?[]align(8) const u8,
    stop: ?Stop,
) Allocator.Error![]CallsFallbackResult {
    std.debug.assert(reuse.len == 0 or reuse.len == files.len);
    const results = try arena.alloc(CallsFallbackResult, files.len);
    for (results) |*r| r.* = .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    var tree_finder: TreeFinder = .{ .io = io };
    defer tree_finder.deinit();
    const finder = tree_finder.finder();
    const workers = graph_worker_count(files.len);
    if (workers <= 1) {
        var parser: universal.ReusedParser = .{};
        defer parser.deinit();
        for (files, 0..) |file, idx| {
            if (!needles.admits(file.content)) continue;
            results[idx] = try extract_calls_with_parser(
                arena,
                finder,
                &parser,
                file.path,
                file.content,
                file.stamp,
                call_filter,
                want,
                reuse_of(reuse, idx),
                stop,
                0,
            );
        }
        return results;
    }
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        finder: Finder,
        files: []const file_query.DiscoveredFile,
        results: []CallsFallbackResult,
        arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
        next: *std.atomic.Value(usize),
        needles: Needles,
        call_filter: universal.NameFilter,
        want: ExtractWant,
        reuse: []const ?[]align(8) const u8,
        stop: ?Stop,

        fn work(ctx: *@This(), worker: usize) void {
            var parser: universal.ReusedParser = .{};
            defer parser.deinit();
            const w_arena = ctx.arenas[worker].allocator();
            while (true) {
                const idx = ctx.next.fetchAdd(1, .monotonic);
                if (idx >= ctx.files.len) return;
                const f = ctx.files[idx];
                if (!ctx.needles.admits(f.content)) continue;
                ctx.results[idx] = extract_calls_with_parser(
                    w_arena,
                    ctx.finder,
                    &parser,
                    f.path,
                    f.content,
                    f.stamp,
                    ctx.call_filter,
                    ctx.want,
                    reuse_of(ctx.reuse, idx),
                    ctx.stop,
                    @intCast(worker),
                ) catch continue;
            }
        }
    };
    var ctx: Ctx = .{
        .finder = finder,
        .files = files,
        .results = results,
        .arenas = worker_arenas,
        .next = &next,
        .needles = needles,
        .call_filter = call_filter,
        .want = want,
        .reuse = reuse,
        .stop = stop,
    };
    var group: std.Io.Group = .init;
    for (0..workers) |w| {
        group.async(io, Ctx.work, .{ &ctx, w });
    }
    group.await(io) catch {};
    return results;
}

fn reuse_of(reuse: []const ?[]align(8) const u8, idx: usize) ?[]align(8) const u8 {
    return if (reuse.len == 0) null else reuse[idx];
}

/// The rows of one file: from its CodeIr buffer when `want.ir` has one that can give them,
/// else parsed. `worker` is the caller's slot below `IrSource.WORKERS_MAX`.
fn extract_calls_with_parser(
    arena: Allocator,
    finder: Finder,
    parser: *universal.ReusedParser,
    path: []const u8,
    source: []const u8,
    stamp: ?tree_module.FileStamp,
    filter: universal.NameFilter,
    want_all: ExtractWant,
    /// A CodeIr buffer of an earlier pass that answers with no fetch.
    reused: ?[]align(8) const u8,
    stop: ?Stop,
    worker: u32,
) Allocator.Error!CallsFallbackResult {
    const want = want_all.for_file(path);
    if (is_non_code_data_ext(path)) {
        return .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    }
    const ir_source = want.ir orelse
        return extract_calls_parsed(arena, finder, parser, path, source, filter, want, stop);
    if (source.len > universal.SOURCE_BYTES_MAX) {
        return extract_calls_parsed(arena, finder, parser, path, source, filter, want, stop);
    }
    const buffer = reused orelse ir_source.buffer(worker, arena, path, source, stamp, stop) orelse
        return extract_calls_parsed(arena, finder, parser, path, source, filter, want, stop);
    var from_ir = (try ir_calls_result(arena, buffer, path, source, filter, want)) orelse
        return extract_calls_parsed(arena, finder, parser, path, source, filter, want, stop);
    if (!ir_source.shadow) {
        from_ir.ir_buffer = buffer;
        from_ir.ir_reused = reused != null;
        return from_ir;
    }
    const parsed =
        try extract_calls_parsed(arena, finder, parser, path, source, filter, want, stop);
    const place_diffs = callee_place_diffs(source, parsed.rows, from_ir.rows);
    ir_source.note_shadow(calls_result_diffs(parsed, from_ir) +| place_diffs);
    return parsed;
}

/// The rows of `extract_calls_parsed` read from a CodeIr buffer; null: the buffer cannot give
/// them (its rows are truncated, it has no `into=` facts, or it is of other content).
fn ir_calls_result(
    arena: Allocator,
    buffer: []align(8) const u8,
    path: []const u8,
    content: []const u8,
    filter: universal.NameFilter,
    want: ExtractWant,
) Allocator.Error!?CallsFallbackResult {
    const view: code_ir.CodeIr.View = .init(buffer);
    const source: code_ir.materialize.SourceView = .{ .path = path, .content = content };
    return ir_calls_rows(arena, view, source, filter, want) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.SourceMismatch => null,
    };
}

fn ir_calls_rows(
    arena: Allocator,
    view: code_ir.CodeIr.View,
    source: code_ir.materialize.SourceView,
    filter: universal.NameFilter,
    want: ExtractWant,
) code_ir.materialize.Error!?CallsFallbackResult {
    const materialize = code_ir.materialize;
    const flags = view.header_flags();
    var result: CallsFallbackResult = .{
        .rows = &.{},
        .used_fallback = false,
        .defs = try materialize.defs(arena, view, source),
    };
    // The parse reads the declared types only when a row needs them; the same rows hold here.
    var typed_all: []const universal.TypedName = &.{};
    if ((want.read == .defs and want.facts) or want.highlighter != null) {
        result.facts = (try materialize.into_facts(arena, view, source)) orelse return null;
        typed_all = result.facts.typed;
        result.facts.typed = &.{};
    }
    switch (want.read) {
        // The facts above are read only with `want.facts`; the parse gives any other form.
        .defs => return if (want.facts) result else null,
        .calls => {
            if (flags.calls_truncated) return null;
            const all = try materialize.calls(arena, view, source);
            const kept = if (filter.active()) try calls_matching(arena, all, filter) else all;
            // `receiver_end` reads each callee in place: a callee that the source does not
            // hold (a made-up name) is the parse's to give.
            for (kept) |row| if (!callee_in_source(source.content, row.callee)) return null;
            result.rows = kept;
            if (want.highlighter != null and want.needs_types(result.rows)) {
                result.facts.typed = typed_all;
            }
            return result;
        },
        .refs => {
            if (want.no_refs) return result;
            const extra_names = try ref_extra_names(arena, result.facts, want);
            const base_count: u32 = if (want.ref_names) |names| names.count() else 0;
            if (base_count == 0 and extra_names.count() == 0) return result;
            if (flags.refs_truncated) return null;
            const all = try materialize.refs(arena, view, source);
            result.refs = try refs_named(arena, all, want.ref_names, &extra_names);
            const need_types = refs_need_types(result.refs, result.facts, want.index);
            if (want.highlighter != null and need_types) {
                result.facts.typed = typed_all;
            }
            return result;
        },
    }
}

/// True when `callee` is a slice of `content` (`receiver_end` reads where it starts).
fn callee_in_source(content: []const u8, callee: []const u8) bool {
    const base = @intFromPtr(content.ptr);
    const at = @intFromPtr(callee.ptr);
    return at >= base and at - base <= content.len and content.len - (at - base) >= callee.len;
}

/// The callees that start at another byte of `content` (`receiver_end` reads the start).
fn callee_place_diffs(
    content: []const u8,
    parsed: []const universal.CallRow,
    ir: []const universal.CallRow,
) u32 {
    var diffs: u32 = 0;
    const base = @intFromPtr(content.ptr);
    for (parsed[0..@min(parsed.len, ir.len)], ir[0..@min(parsed.len, ir.len)]) |a, b| {
        if (@intFromPtr(a.callee.ptr) -% base != @intFromPtr(b.callee.ptr) -% base) diffs +|= 1;
    }
    return diffs;
}

fn calls_matching(
    arena: Allocator,
    all: []const universal.CallRow,
    filter: universal.NameFilter,
) Allocator.Error![]const universal.CallRow {
    var kept: std.ArrayList(universal.CallRow) = try .initCapacity(arena, all.len);
    for (all) |row| {
        if (filter.matches(row.callee)) kept.appendAssumeCapacity(row);
    }
    return kept.items;
}

fn refs_named(
    arena: Allocator,
    all: []const universal.RefRow,
    base_names: ?*const std.hash_map.String(void),
    extra_names: *const std.hash_map.String(void),
) Allocator.Error![]const universal.RefRow {
    var kept: std.ArrayList(universal.RefRow) = try .initCapacity(arena, all.len);
    for (all) |row| {
        const in_base = if (base_names) |names| names.contains(row.name) else false;
        if (in_base or extra_names.contains(row.name)) kept.appendAssumeCapacity(row);
    }
    return kept.items;
}

/// The bound and alias names of a file that a refs read adds to `want.ref_names`.
fn ref_extra_names(
    arena: Allocator,
    facts: universal.IntoFacts,
    want: ExtractWant,
) Allocator.Error!std.hash_map.String(void) {
    const base_names = want.ref_names;
    const name_filter = want.name_filter;
    var extra_names: std.hash_map.String(void) = .empty;
    for (facts.bindings) |b| {
        if (b.name.len > 0 and
            (name_filter == null or name_filter.?.contains(b.name)) and
            (base_names == null or !base_names.?.contains(b.name)))
        {
            try extra_names.put(arena, b.name, {});
        }
    }
    for (facts.aliases) |a| {
        if (a.name.len > 0 and
            (name_filter == null or name_filter.?.contains(a.name)) and
            (base_names == null or !base_names.?.contains(a.name)))
        {
            try extra_names.put(arena, a.name, {});
        }
    }
    return extra_names;
}

/// `.shadow`: the parsed rows that the CodeIr rows of the same file do not repeat.
fn calls_result_diffs(parsed: CallsFallbackResult, ir: CallsFallbackResult) u32 {
    var diffs: u32 = 0;
    if (parsed.used_fallback != ir.used_fallback) diffs +|= 1;
    if (parsed.truncated != ir.truncated) diffs +|= 1;
    diffs +|= defs_diffs(parsed.defs, ir.defs);
    diffs +|= repo_query.rows_diffs([]const universal.CallRow, parsed.rows, ir.rows);
    diffs +|= repo_query.rows_diffs([]const universal.RefRow, parsed.refs, ir.refs);
    const a = parsed.facts;
    const b = ir.facts;
    diffs +|= repo_query.rows_diffs([]const universal.ImportRow, a.imports, b.imports);
    diffs +|= repo_query.rows_diffs([]const universal.Binding, a.bindings, b.bindings);
    diffs +|= repo_query.rows_diffs([]const universal.TypedName, a.typed, b.typed);
    diffs +|= repo_query.rows_diffs([]const universal.FileAlias, a.aliases, b.aliases);
    return diffs;
}

/// The defs that differ in the fields that `into=` reads.
fn defs_diffs(parsed: []const Finder.Def, ir: []const Finder.Def) u32 {
    const shared = @min(parsed.len, ir.len);
    var diffs: u32 = std.math.cast(u32, @max(parsed.len, ir.len) - shared) orelse
        std.math.maxInt(u32);
    for (parsed[0..shared], ir[0..shared]) |a, b| {
        const same = a.kind == b.kind and a.first == b.first and a.last == b.last and
            std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.parent, b.parent);
        if (!same) diffs +|= 1;
    }
    return diffs;
}

fn extract_calls_parsed(
    arena: Allocator,
    finder: Finder,
    parser: *universal.ReusedParser,
    path: []const u8,
    source: []const u8,
    filter: universal.NameFilter,
    want: ExtractWant,
    stop: ?Stop,
) Allocator.Error!CallsFallbackResult {
    const bounded = if (source.len > universal.SOURCE_BYTES_MAX)
        source[0..universal.SOURCE_BYTES_MAX]
    else
        source;
    const info = universal.language_for_path(path);
    var parse_failed = false;
    if (info.builtin) |builtin| {
        if (parser.parse(builtin, bounded, stop)) |tree| {
            defer ts.ts_tree_delete(tree);
            // The definitions that calls{} uses, so both give a call the same `enclosing`.
            const defs = (try TreeFinder.defs_from_tree(
                finder,
                arena,
                path,
                bounded,
                tree,
                grammars.builtin_grammar(builtin).language,
            )) orelse &.{};
            var result: CallsFallbackResult = .{
                .rows = &.{},
                .used_fallback = false,
                .defs = defs,
            };
            if (want.read == .defs) {
                if (want.facts) {
                    result.facts = try universal.extract_into_facts(
                        arena,
                        path,
                        bounded,
                        tree,
                        builtin,
                        &.{},
                        want.import_cfg,
                    );
                }
                return result;
            }
            // One walk gives the imports, bindings and aliases; the calls reuse its aliases.
            var walk: ?universal.IntoWalk = null;
            if (want.highlighter != null) {
                walk = try universal.walk_into_facts(
                    arena,
                    path,
                    bounded,
                    tree,
                    builtin,
                    want.import_cfg,
                );
            }
            if (want.read == .calls) {
                const calls = if (walk) |*w| try universal.extract_calls_with_aliases(
                    arena,
                    path,
                    bounded,
                    tree,
                    defs,
                    filter,
                    &w.aliases,
                ) else try universal.extract_calls_with_config(
                    arena,
                    path,
                    bounded,
                    tree,
                    defs,
                    filter,
                    want.import_cfg,
                );
                result.rows = calls.rows;
                result.truncated = calls.truncated;
            }
            if (want.highlighter) |highlighter| {
                if (walk) |*w| {
                    const type_nodes = if (want.needs_types(result.rows))
                        try highlighter.type_nodes(
                            arena,
                            grammars.builtin_grammar(builtin),
                            bounded,
                            tree,
                        )
                    else
                        &.{};
                    result.facts = try universal.finish_into_facts(arena, bounded, w, type_nodes);
                }
            }
            if (want.read == .refs) {
                if (want.no_refs) return result;
                const base_names = want.ref_names;
                var extra_names = try ref_extra_names(arena, result.facts, want);
                const base_count: u32 = if (base_names) |bn| bn.count() else 0;
                if (base_count == 0 and extra_names.count() == 0) return result;
                const refs = try universal.extract_refs_filtered_status_with_config(
                    arena,
                    path,
                    bounded,
                    tree,
                    defs,
                    .{
                        .names = &.{""},
                        .name_set = if (base_count > 0) base_names else null,
                        .extra_name_set = if (extra_names.count() > 0) &extra_names else null,
                    },
                    want.import_cfg,
                );
                result.refs = refs.rows;
                result.truncated = refs.truncated;
                if (want.highlighter) |highlighter| {
                    if (refs_need_types(result.refs, result.facts, want.index)) {
                        const type_nodes = try highlighter.type_nodes(
                            arena,
                            grammars.builtin_grammar(builtin),
                            bounded,
                            tree,
                        );
                        result.facts.typed = try universal.extract_declared_types(
                            arena,
                            bounded,
                            type_nodes,
                            result.facts.aliases,
                        );
                    }
                }
            }
            return result;
        }
        parse_failed = true;
    }
    var defs: std.ArrayList(Finder.Def) = .empty;
    if (want.read == .defs or want.highlighter != null) {
        for (try universal.fallback_extract_symbols(arena, path, bounded)) |def| {
            try defs.append(arena, .{
                .name = def.name,
                .kind = def.kind,
                .first = def.line,
                .last = def.end_line,
                .parent = def.enclosing,
            });
        }
    }
    return .{
        .rows = if (want.read == .calls)
            try universal.fallback_extract_calls_filtered(arena, path, bounded, filter)
        else
            &.{},
        .defs = defs.items,
        .used_fallback = true,
        .parse_failed = parse_failed,
    };
}
fn refs_need_types(
    refs: []const universal.RefRow,
    facts: universal.IntoFacts,
    index: ?*const IntoIndex,
) bool {
    const idx = index orelse return false;
    if (idx.inside.count() == 0) return false;
    for (refs) |ref| {
        if (!ref.is_member or ref.qualifier.len == 0) continue;
        const places = idx.inside.getPtr(ref.name) orelse continue;
        const head = first_name(ref.qualifier);
        var bound_import = false;
        for (facts.bindings) |b| {
            if (std.mem.eql(u8, b.name, head)) {
                bound_import = true;
                break;
            }
        }
        if (!bound_import) return true;
        for (places.items) |place| {
            if (place.owner.len > 0) return true;
        }
    }
    return false;
}

/// Names a file is prefiltered for with one substring scan each; more go to `Needles.words`.
const NEEDLES_SUBSTRING_MAX: usize = 32;
/// Folders an empty `into` note names at most.
const INTO_HINT_DIRS_MAX: usize = 3;
/// Folder levels `code_dir_named` climbs at most.
const PATH_DEPTH_MAX: usize = 64;

/// The text a file must hold for a name filter to match in it.
pub const Needles = struct {
    /// Any one of these as a substring.
    substrings: []const []const u8 = &.{},
    /// Any one of these as a whole word (`all_words` holds for each).
    words: ?*const std.hash_map.String(void) = null,
    /// No name of `words` is longer.
    word_len_max: usize = std.math.maxInt(usize),

    pub fn admits(needles: Needles, content: []const u8) bool {
        if (needles.substrings.len > 0 and !content_has_any(content, needles.substrings)) {
            return false;
        }
        const words = needles.words orelse return true;
        return content_has_any_word(content, words, needles.word_len_max);
    }
};

fn is_ascii_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// True when every name is one ASCII word that starts with a letter or `_`, so a file that
/// holds it holds it as a word. A non-ASCII or digit-led name turns the word prefilter off.
pub fn all_words(names: []const []const u8) bool {
    for (names) |name| {
        if (name.len == 0) return false;
        if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
        for (name) |byte| {
            if (!is_ascii_word_byte(byte)) return false;
        }
    }
    return true;
}

fn content_has_any_word(
    content: []const u8,
    words: *const std.hash_map.String(void),
    word_len_max: usize,
) bool {
    var at: usize = 0;
    while (at < content.len) {
        if (!is_ascii_word_byte(content[at])) {
            at += 1;
            continue;
        }
        const start = at;
        while (at < content.len and is_ascii_word_byte(content[at])) at += 1;
        if (words.contains(content[start..at])) return true;
        if (!std.ascii.isDigit(content[start])) continue;
        // A digit-led run (`2x`, `10_ms`, `1e3x`) may end in a name in a language where a
        // number and a name touch: check each end of it that starts as a name does. An end
        // longer than every name is none of them, which bounds the work on a long number.
        for (@max(start + 1, at -| word_len_max)..at) |tail| {
            if (std.ascii.isDigit(content[tail])) continue;
            if (words.contains(content[tail..at])) return true;
        }
    }
    return false;
}

/// The closest folder above `path` whose name is `base`.
fn code_dir_named(path: []const u8, base: []const u8) ?[]const u8 {
    var dir = std.fs.path.dirname(path) orelse return null;
    for (0..PATH_DEPTH_MAX) |_| {
        if (std.mem.eql(u8, std.fs.path.basename(dir), base)) return dir;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
    return null;
}

/// The note of an `into` with no definitions: it names up to `INTO_HINT_DIRS_MAX` code folders
/// with the name of `into` (a prose folder that mirrors a source folder).
fn empty_into_note(
    arena: Allocator,
    into: []const u8,
    files: []const file_query.DiscoveredFile,
) Allocator.Error![]const u8 {
    const base = std.fs.path.basename(into);
    var dirs: std.ArrayList([]const u8) = .empty;
    // `basename` gives no "." for a folder, so `into = "."` names no folder.
    if (base.len > 0) {
        for (files) |file| {
            if (dirs.items.len >= INTO_HINT_DIRS_MAX) break;
            if (universal.language_for_path(file.path).builtin == null) continue;
            const dir = code_dir_named(file.path, base) orelse continue;
            if (repo_query.root_covers_path(into, dir)) continue;
            for (dirs.items) |seen| {
                if (std.mem.eql(u8, seen, dir)) break;
            } else try dirs.append(arena, dir);
        }
    }
    const head = try arena.print(
        "note: no definitions under \"{s}\", so no row can target it",
        .{into},
    );
    if (dirs.items.len == 0) return head;
    const list = try std.mem.join(arena, "\", \"", dirs.items);
    return arena.print("{s}; code folders named \"{s}\": \"{s}\"", .{ head, base, list });
}

fn content_has_any(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (needle.len > 0 and std.mem.find(u8, haystack, needle) != null) return true;
    }
    return false;
}

const CalleePrefilter = struct {
    needles: []const []const u8 = &.{},
    /// True when `needles` represent exact/suffix callee names (safe for AST pushdown).
    /// False for substring filters like `where={callee={contains=...}}`.
    exact_for_ast: bool = false,
};

/// The files of one path spec that pass the glob and the language of the request.
fn discover_path(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    path_spec: []const u8,
    bounds: Bounds,
) Allocator.Error!file_query.DiscoveryResult {
    // A glob on a file filters it; it does not name files below it.
    const has_files = req.files.len > 0 or
        (req.glob.len > 0 and is_regular_file(io, root_dir, path_spec));
    const has_own_glob = std.mem.findAny(u8, path_spec, "*?[") != null;
    const names_files = has_files or has_own_glob;
    var found = try file_query.discover_files(
        io,
        arena,
        root_dir,
        path_spec,
        req.files,
        null,
        if (names_files) "" else try repo_query.scope_glob(arena, &.{path_spec}, req.glob),
        bounds,
    );
    if (found.error_text.len > 0) return found;
    const glob_pat = if (names_files) req.glob else "";
    found.files = try filter_discovered_files(arena, found.files, glob_pat, req.lang);
    return found;
}

/// The files of every root of the request, each file once. The roots share the bounds.
fn discover_roots(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!file_query.DiscoveryResult {
    var files: std.ArrayList(file_query.DiscoveredFile) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    var left = bounds;
    var truncated = false;
    for (req.roots) |root| {
        if (left.files_max == 0 or left.total_bytes_max == 0) {
            truncated = true;
            break;
        }
        const found = try discover_path(io, arena, root_dir, req, root, left);
        if (found.error_text.len > 0) return found;
        truncated = truncated or found.truncated;
        for (found.files) |file| {
            if ((try seen.getOrPut(arena, file.path)).found_existing) continue;
            try files.append(arena, file);
            left.files_max -|= 1;
            left.total_bytes_max -|= file.content.len;
        }
    }
    return .{ .files = files.items, .truncated = truncated };
}

fn matches_lang_filter(path: []const u8, lang_filter: []const u8) bool {
    if (lang_filter.len == 0) return true;
    const info = universal.language_for_path(path);
    if (info.id.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(info.id, lang_filter)) return true;
    if (universal.builtin_for_lang_name(lang_filter)) |b| {
        if (info.builtin == b) return true;
    }
    if (universal.fallback_lang_for_name(lang_filter)) |fb| {
        if (std.ascii.eqlIgnoreCase(info.id, fb)) return true;
    }
    return false;
}

fn filter_discovered_files(
    arena: Allocator,
    files: []const file_query.DiscoveredFile,
    glob_pat: []const u8,
    lang_filter: []const u8,
) Allocator.Error![]const file_query.DiscoveredFile {
    if (glob_pat.len == 0 and lang_filter.len == 0) return files;
    var out: std.ArrayList(file_query.DiscoveredFile) = .empty;
    for (files) |file| {
        if (glob_pat.len > 0 and !repo_query.glob_match(glob_pat, file.path)) continue;
        if (!matches_lang_filter(file.path, lang_filter)) continue;
        try out.append(arena, file);
    }
    return out.items;
}

fn extract_callee_prefilters(
    arena: Allocator,
    callee: []const u8,
    callees: []const []const u8,
    where_val: ?JsonValue,
) Allocator.Error!CalleePrefilter {
    if (callee.len > 0 or callees.len > 0) {
        var list: std.ArrayList([]const u8) = .empty;
        if (callee.len > 0) try list.append(arena, callee);
        for (callees) |c| {
            if (c.len > 0) try list.append(arena, c);
        }
        return .{ .needles = list.items, .exact_for_ast = true };
    }
    return extract_where_column_prefilter(arena, where_val, "callee");
}

fn extract_where_column_prefilter(
    arena: Allocator,
    where_val: ?JsonValue,
    col: []const u8,
) Allocator.Error!CalleePrefilter {
    const w = where_val orelse return .{};
    if (w != .object) return .{};
    const cv = w.object.get(col) orelse return .{};
    if (cv == .string and cv.string.len > 0) {
        const out = try arena.alloc([]const u8, 1);
        out[0] = cv.string;
        return .{ .needles = out, .exact_for_ast = true };
    }
    if (cv == .object) {
        if (cv.object.get("eq")) |eqv| {
            if (eqv == .string and eqv.string.len > 0) {
                const out = try arena.alloc([]const u8, 1);
                out[0] = eqv.string;
                return .{ .needles = out, .exact_for_ast = true };
            }
        }
        const substr_ops = [_][]const u8{
            "contains", "prefix", "starts_with", "suffix", "ends_with",
        };
        for (substr_ops) |op| {
            if (cv.object.get(op)) |sv| {
                if (sv == .string and sv.string.len > 0) {
                    const out = try arena.alloc([]const u8, 1);
                    out[0] = sv.string;
                    return .{ .needles = out, .exact_for_ast = false };
                }
                if (sv == .array and sv.array.items.len > 0) {
                    var list: std.ArrayList([]const u8) = .empty;
                    for (sv.array.items) |item| {
                        if (item != .string or item.string.len == 0) return .{};
                        try list.append(arena, item.string);
                    }
                    return .{ .needles = list.items, .exact_for_ast = false };
                }
            }
        }
        if (cv.object.get("one_of") orelse
            cv.object.get("in") orelse
            cv.object.get("any_of")) |lv|
        {
            if (lv == .array and lv.array.items.len > 0) {
                var list: std.ArrayList([]const u8) = .empty;
                for (lv.array.items) |item| {
                    if (item != .string or item.string.len == 0) return .{};
                    try list.append(arena, item.string);
                }
                return .{ .needles = list.items, .exact_for_ast = true };
            }
        }
    }
    return .{};
}

fn callee_matches_request(
    actual: []const u8,
    callee: []const u8,
    callees: []const []const u8,
) bool {
    if (callee.len == 0 and callees.len == 0) return true;
    if (callee.len > 0 and callee_matches(actual, callee)) return true;
    for (callees) |wanted| {
        if (wanted.len > 0 and callee_matches(actual, wanted)) return true;
    }
    return false;
}

fn callee_matches(actual: []const u8, wanted: []const u8) bool {
    if (std.mem.eql(u8, actual, wanted)) return true;
    // Match qualified calls like `obj.foo` or `ns::foo` when searching for `foo`.
    if (std.mem.findAny(u8, wanted, ".:") == null and actual.len > wanted.len) {
        if (std.mem.endsWith(u8, actual, wanted)) {
            const before = actual[0 .. actual.len - wanted.len];
            const sep = before[before.len - 1];
            if (sep == '.' or sep == ':' or std.mem.endsWith(u8, before, "->")) return true;
        }
    }
    return false;
}

fn cap_snippet(s: []const u8, max_bytes: usize) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return file_query.cap_text(trimmed, max_bytes);
}

// ============================================================================
// Confined Repo-Relative Import Target Resolution
// ============================================================================

const MANIFEST_BYTES_MAX: u32 = 256 * 1024;
const WORKSPACE_MEMBERS_MAX: usize = 32;

const ResolvedImport = struct {
    path: []const u8 = "",
    is_dir: bool = false,
    is_external: bool = true,
    is_builtin: bool = false,

    fn file(path: []const u8) ResolvedImport {
        return .{ .path = path, .is_dir = false, .is_external = false };
    }
};

fn is_generic_relative_target(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "./") or std.mem.startsWith(u8, target, "../");
}

fn matches_resolved_target(place_path: []const u8, target: ResolvedImport) bool {
    if (target.path.len == 0) return false;
    if (!target.is_dir) return std.mem.eql(u8, place_path, target.path);
    return std.mem.eql(u8, dir_name(place_path), target.path);
}

const PathMapping = struct {
    pattern: []const u8,
    targets: []const []const u8,
};

const CrateRoot = struct {
    name: []const u8,
    root_dir: []const u8,
    src_dir: []const u8,
};

const ImportResolverState = struct {
    config: ?import_config.ImportConfig = null,
    cache: std.hash_map.String(ResolvedImport) = .empty,
    zig_modules: *?ModuleRoots,

    go_mod_loaded: bool = false,
    go_module_prefix: []const u8 = "",

    tsconfig_loaded: bool = false,
    ts_base_url: ?[]const u8 = null,
    ts_paths: []const PathMapping = &.{},

    pkg_json_loaded: bool = false,
    pkg_mappings: []const PathMapping = &.{},

    cargo_loaded: bool = false,
    cargo_crates: []const CrateRoot = &.{},
    cargo_dir_cache: std.hash_map.String(?[]const u8) = .empty,

    composer_loaded: bool = false,
    composer_psr4: []const PathMapping = &.{},
};

fn resolve_import_target(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    importer_path: []const u8,
    target: []const u8,
    kind: universal.ImportKind,
    state: *ImportResolverState,
) Allocator.Error!ResolvedImport {
    if (target.len == 0) return .{};
    if (state.config == null) {
        state.config = try import_config.ImportConfig.load(io, arena, tree, null);
    }
    const lang_id = universal.language_for_path(importer_path).id;
    const rule = state.config.?.get(lang_id) orelse {
        return .{ .is_external = !is_generic_relative_target(target) };
    };
    const is_rel = rule.is_relative_target(target);
    if (rule.styles.len == 0) return .{ .is_external = !is_rel };

    const base_dir = dir_name(importer_path);
    const importer_base = std.fs.path.basename(importer_path);
    const is_index = rule.is_index_file(importer_base);
    const needs_stem = (rule.self_prefixes.len > 0 or rule.parent_prefixes.len > 0) and !is_index;
    const cache_key = try std.fmt.allocPrint(arena, "{s}\x1f{s}\x1f{s}\x1f{s}\x1f{s}\x1f{d}", .{
        lang_id,
        base_dir,
        if (needs_stem) std.fs.path.stem(importer_base) else "",
        target,
        @tagName(kind),
        @intFromBool(is_index),
    });
    if (state.cache.get(cache_key)) |cached| return cached;

    const resolved = try resolve_import_uncached(
        io,
        arena,
        root_dir,
        tree,
        importer_path,
        base_dir,
        target,
        &rule,
        is_rel,
        state,
    );
    try state.cache.put(arena, cache_key, resolved);
    return resolved;
}

/// The file or folder of each of `imports` of the file `path`.
fn resolve_imports(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    path: []const u8,
    imports: []const universal.ImportRow,
    state: *ImportResolverState,
) Allocator.Error![]ResolvedImport {
    const imported = try arena.alloc(ResolvedImport, imports.len);
    for (imports, imported) |import, *slot| {
        slot.* = try resolve_import_target(
            io,
            arena,
            root_dir,
            tree,
            path,
            import.target,
            import.kind,
            state,
        );
    }
    return imported;
}

fn resolve_import_uncached(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    importer_path: []const u8,
    base_dir: []const u8,
    raw_target: []const u8,
    rule: *const import_config.LangRule,
    is_rel: bool,
    state: *ImportResolverState,
) Allocator.Error!ResolvedImport {
    const target = strip_configured_prefixes(raw_target, rule.strip_prefixes);
    if (target.len == 0) {
        return .{ .is_external = !is_rel };
    }
    if (rule.is_builtin(target)) {
        return .{ .is_external = true, .is_builtin = true };
    }

    for (rule.styles) |style| {
        if (is_rel and !style.is_relative()) continue;
        const hit: ?ResolvedImport = switch (style) {
            .relative_path => if (is_rel)
                try probe_target(io, arena, root_dir, rule, base_dir, target)
            else
                null,
            .base_dir_path => try probe_target(io, arena, root_dir, rule, base_dir, target),
            .leading_dots => try resolve_leading_dots(io, arena, root_dir, rule, base_dir, target),
            .rooted_path => try resolve_rooted_path(io, arena, root_dir, rule, target),
            .prefixed_module => try resolve_prefixed_module(
                io,
                arena,
                root_dir,
                tree,
                importer_path,
                base_dir,
                target,
                rule,
                state,
            ),
            .manifest => try resolve_via_manifests(io, arena, root_dir, tree, target, rule, state),
        };
        if (hit) |found| return found;
    }

    return .{ .is_external = !is_rel };
}

fn strip_configured_prefixes(target: []const u8, prefixes: []const []const u8) []const u8 {
    var cur = std.mem.trim(u8, target, " \t\r\n");
    for (prefixes) |prefix| {
        if (prefix.len > 0 and std.mem.startsWith(u8, cur, prefix)) {
            cur = std.mem.trimStart(u8, cur[prefix.len..], " \t");
            break;
        }
    }
    return cur;
}

fn resolve_leading_dots(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rule: *const import_config.LangRule,
    base_dir: []const u8,
    target: []const u8,
) Allocator.Error!?ResolvedImport {
    var dots: usize = 0;
    while (dots < target.len and target[dots] == '.') dots += 1;
    if (dots == 0) return null;

    var stack: std.ArrayList([]const u8) = .empty;
    if (base_dir.len > 0) {
        var it = std.mem.splitScalar(u8, base_dir, '/');
        while (it.next()) |part| {
            if (part.len > 0) try stack.append(arena, part);
        }
    }
    var ups = dots - 1;
    while (ups > 0) : (ups -= 1) {
        if (stack.items.len == 0) return null;
        _ = stack.pop();
    }
    const anchor = try std.mem.join(arena, "/", stack.items);
    const rest = target[dots..];
    if (rest.len == 0) {
        if (anchor.len == 0) return null;
        return probe_target(io, arena, root_dir, rule, "", anchor);
    }
    return probe_segments(io, arena, root_dir, rule, anchor, rest);
}

fn resolve_rooted_path(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rule: *const import_config.LangRule,
    target: []const u8,
) Allocator.Error!?ResolvedImport {
    const roots = if (rule.search_roots.len > 0) rule.search_roots else &[_][]const u8{""};
    for (roots) |root| {
        if (try probe_segments(io, arena, root_dir, rule, root, target)) |found| return found;
    }
    return null;
}

fn resolve_prefixed_module(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    importer_path: []const u8,
    base_dir: []const u8,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    for (rule.root_prefixes) |prefix| {
        if (prefix.len > 0 and std.mem.startsWith(u8, target, prefix)) {
            const rest = target[prefix.len..];
            if (has_manifest(rule, .cargo_toml)) {
                const src_dir = try nearest_cargo_src_dir(arena, tree, base_dir, state) orelse
                    return null;
                return probe_segments(io, arena, root_dir, rule, src_dir, rest);
            }
            return resolve_rooted_path(io, arena, root_dir, rule, rest);
        }
    }

    const base_name = std.fs.path.basename(importer_path);
    const is_index = rule.is_index_file(base_name);
    const stem = std.fs.path.stem(base_name);

    for (rule.self_prefixes) |prefix| {
        if (prefix.len > 0 and std.mem.startsWith(u8, target, prefix)) {
            const rest = target[prefix.len..];
            if (!is_index and stem.len > 0) {
                const sub_dir = if (base_dir.len > 0)
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ base_dir, stem })
                else
                    stem;
                if (try probe_segments(io, arena, root_dir, rule, sub_dir, rest)) |found| {
                    return found;
                }
            }
            return probe_segments(io, arena, root_dir, rule, base_dir, rest);
        }
    }

    var rest = target;
    var pops: usize = 0;
    while (true) {
        var matched = false;
        for (rule.parent_prefixes) |prefix| {
            if (prefix.len > 0 and std.mem.startsWith(u8, rest, prefix)) {
                rest = rest[prefix.len..];
                pops += 1;
                matched = true;
                break;
            }
        }
        if (!matched) break;
    }
    if (pops > 0) {
        var stack: std.ArrayList([]const u8) = .empty;
        if (base_dir.len > 0) {
            var it = std.mem.splitScalar(u8, base_dir, '/');
            while (it.next()) |part| {
                if (part.len > 0) try stack.append(arena, part);
            }
        }
        if (!is_index and stem.len > 0) {
            try stack.append(arena, stem);
        }
        var up = pops;
        while (up > 0) : (up -= 1) {
            if (stack.items.len == 0) return null;
            _ = stack.pop();
        }
        const anchor = try std.mem.join(arena, "/", stack.items);
        return probe_segments(io, arena, root_dir, rule, anchor, rest);
    }

    return null;
}

fn has_manifest(rule: *const import_config.LangRule, kind: import_config.ManifestKind) bool {
    for (rule.manifests) |m| {
        if (m == kind) return true;
    }
    return false;
}

const CARGO_DIR_DEPTH_MAX: u32 = 64;

fn nearest_cargo_src_dir(
    arena: Allocator,
    tree: tree_module.Tree,
    base_dir: []const u8,
    state: *ImportResolverState,
) Allocator.Error!?[]const u8 {
    if (state.cargo_dir_cache.get(base_dir)) |cached| return cached;

    var cur = base_dir;
    var depth: u32 = 0;
    var found: ?[]const u8 = null;
    while (depth < CARGO_DIR_DEPTH_MAX) : (depth += 1) {
        const toml_path = if (cur.len > 0)
            try std.fmt.allocPrint(arena, "{s}/Cargo.toml", .{cur})
        else
            "Cargo.toml";
        const read = try tree.read_text(arena, toml_path, MANIFEST_BYTES_MAX);
        const ok = !read.missing and !read.refused and !read.too_big and
            !read.binary and read.data.len > 0;
        if (ok) {
            var dummy: std.ArrayList([]const u8) = .empty;
            if (try parse_cargo_toml(arena, read.data, cur, &dummy)) |crate| {
                found = crate.src_dir;
                break;
            }
        }
        if (cur.len == 0) break;
        cur = dir_name(cur);
    }
    const key = try arena.dupe(u8, base_dir);
    try state.cargo_dir_cache.put(arena, key, found);
    return found;
}

fn resolve_via_manifests(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    for (rule.manifests) |kind| {
        const hit: ?ResolvedImport = switch (kind) {
            .zig_build => try resolve_zig_build(io, arena, root_dir, tree, target, state),
            .go_mod => try resolve_go_mod(io, arena, root_dir, tree, target, rule, state),
            .tsconfig => try resolve_tsconfig(io, arena, root_dir, tree, target, rule, state),
            .package_json => try resolve_package_json(
                io,
                arena,
                root_dir,
                tree,
                target,
                rule,
                state,
            ),
            .cargo_toml => try resolve_cargo_toml(io, arena, root_dir, tree, target, rule, state),
            .composer_json => try resolve_composer_json(
                io,
                arena,
                root_dir,
                tree,
                target,
                rule,
                state,
            ),
        };
        if (hit) |found| return found;
    }
    return null;
}

fn resolve_zig_build(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    if (std.mem.findScalar(u8, target, '/') != null) return null;
    if (state.zig_modules.* == null) state.zig_modules.* = try .load(arena, tree);
    const root = state.zig_modules.*.?.root_of(target);
    if (root.len > 0 and is_regular_file(io, root_dir, root)) {
        return ResolvedImport.file(root);
    }
    return null;
}

fn resolve_go_mod(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    if (!state.go_mod_loaded) {
        state.go_mod_loaded = true;
        const read = try tree.read_text(arena, "go.mod", MANIFEST_BYTES_MAX);
        if (!read.missing and !read.refused and !read.too_big and !read.binary) {
            state.go_module_prefix = parse_go_mod_module(read.data);
        }
    }
    const prefix = state.go_module_prefix;
    if (prefix.len == 0) return null;
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    if (target.len == prefix.len) return null;
    if (target[prefix.len] != '/') return null;
    const rel = target[prefix.len + 1 ..];
    if (rel.len == 0) return null;
    return probe_target(io, arena, root_dir, rule, "", rel);
}

fn parse_go_mod_module(source: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const no_comment = if (std.mem.find(u8, raw, "//")) |idx| raw[0..idx] else raw;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (!std.mem.startsWith(u8, line, "module")) continue;
        if (line.len <= 6 or (line[6] != ' ' and line[6] != '\t')) continue;
        const rest = std.mem.trim(u8, line[6..], " \t\"'");
        if (rest.len > 0) return rest;
    }
    return "";
}

fn resolve_tsconfig(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    if (!state.tsconfig_loaded) {
        state.tsconfig_loaded = true;
        const names = [_][]const u8{ "tsconfig.json", "jsconfig.json" };
        for (names) |name| {
            const read = try tree.read_text(arena, name, MANIFEST_BYTES_MAX);
            const unreadable = read.missing or read.refused or read.too_big or
                read.binary or read.data.len == 0;
            if (unreadable) continue;
            try parse_tsconfig_json(arena, read.data, &state.ts_base_url, &state.ts_paths);
            break;
        }
    }
    const base = state.ts_base_url orelse "";
    if (try apply_path_mappings(io, arena, root_dir, rule, base, state.ts_paths, target)) |found| {
        return found;
    }
    if (state.ts_base_url) |base_url| {
        if (try probe_target(io, arena, root_dir, rule, base_url, target)) |found| return found;
    }
    return null;
}

fn resolve_package_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    if (!state.pkg_json_loaded) {
        state.pkg_json_loaded = true;
        const read = try tree.read_text(arena, "package.json", MANIFEST_BYTES_MAX);
        const ok = !read.missing and !read.refused and !read.too_big and
            !read.binary and read.data.len > 0;
        if (ok) {
            try parse_package_json(arena, read.data, &state.pkg_mappings);
        }
    }
    return apply_path_mappings(io, arena, root_dir, rule, "", state.pkg_mappings, target);
}

fn ensure_cargo_loaded(
    arena: Allocator,
    tree: tree_module.Tree,
    state: *ImportResolverState,
) Allocator.Error!void {
    if (state.cargo_loaded) return;
    state.cargo_loaded = true;
    const read = try tree.read_text(arena, "Cargo.toml", MANIFEST_BYTES_MAX);
    if (read.missing or read.refused or read.too_big or read.binary or read.data.len == 0) return;

    var crates: std.ArrayList(CrateRoot) = .empty;
    var members: std.ArrayList([]const u8) = .empty;
    if (try parse_cargo_toml(arena, read.data, "", &members)) |root_crate| {
        try crates.append(arena, root_crate);
    }
    for (members.items[0..@min(members.items.len, WORKSPACE_MEMBERS_MAX)]) |member| {
        if (std.mem.findScalar(u8, member, '*') != null) continue;
        const clean_member = try join_confined_rel(arena, "", member) orelse continue;
        const member_toml = try std.fmt.allocPrint(arena, "{s}/Cargo.toml", .{clean_member});
        const mread = try tree.read_text(arena, member_toml, MANIFEST_BYTES_MAX);
        const unreadable = mread.missing or mread.refused or mread.too_big or
            mread.binary or mread.data.len == 0;
        if (unreadable) continue;
        var dummy: std.ArrayList([]const u8) = .empty;
        if (try parse_cargo_toml(arena, mread.data, clean_member, &dummy)) |mcrate| {
            try crates.append(arena, mcrate);
        }
    }
    state.cargo_crates = crates.items;
}

fn resolve_cargo_toml(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    try ensure_cargo_loaded(arena, tree, state);
    const sep = if (rule.separator.len > 0) rule.separator else "::";
    for (state.cargo_crates) |crate| {
        if (crate.name.len == 0) continue;
        if (std.mem.eql(u8, target, crate.name)) {
            if (try probe_target(io, arena, root_dir, rule, "", crate.src_dir)) |found| {
                return found;
            }
        } else if (std.mem.startsWith(u8, target, crate.name) and
            std.mem.startsWith(u8, target[crate.name.len..], sep))
        {
            const rest = target[crate.name.len + sep.len ..];
            if (try probe_segments(io, arena, root_dir, rule, crate.src_dir, rest)) |found| {
                return found;
            }
        }
    }
    return null;
}

fn parse_cargo_toml(
    arena: Allocator,
    source: []const u8,
    root_dir: []const u8,
    members: *std.ArrayList([]const u8),
) Allocator.Error!?CrateRoot {
    var section: []const u8 = "";
    var pkg_name: []const u8 = "";
    var lib_path: []const u8 = "";
    var in_members = false;

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const no_comment = strip_toml_comment(raw);
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            in_members = false;
            continue;
        }
        if (in_members) {
            try collect_quoted_strings(arena, line, members);
            if (std.mem.findScalar(u8, line, ']') != null) in_members = false;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, section, "package") and std.mem.eql(u8, key, "name")) {
            const raw_name = unquote_toml_string(val);
            if (raw_name.len > 0) {
                const norm = try arena.dupe(u8, raw_name);
                for (norm) |*c| {
                    if (c.* == '-') c.* = '_';
                }
                pkg_name = norm;
            }
        } else if (std.mem.eql(u8, section, "lib") and std.mem.eql(u8, key, "path")) {
            lib_path = unquote_toml_string(val);
        } else if (std.mem.eql(u8, section, "workspace") and std.mem.eql(u8, key, "members")) {
            try collect_quoted_strings(arena, val, members);
            if (std.mem.findScalar(u8, val, ']') == null) in_members = true;
        }
    }
    if (pkg_name.len == 0) return null;
    const src_rel = if (lib_path.len > 0) dir_name(lib_path) else "src";
    const src_dir = if (root_dir.len == 0)
        src_rel
    else if (src_rel.len == 0)
        root_dir
    else
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_dir, src_rel });
    return .{ .name = pkg_name, .root_dir = root_dir, .src_dir = src_dir };
}

fn strip_toml_comment(line: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\' and in_double and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (c == '"' and !in_single) in_double = !in_double;
        if (c == '\'' and !in_double) in_single = !in_single;
        if (c == '#' and !in_double and !in_single) return line[0..i];
    }
    return line;
}

fn unquote_toml_string(val: []const u8) []const u8 {
    if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or
        (val[0] == '\'' and val[val.len - 1] == '\'')))
    {
        return val[1 .. val.len - 1];
    }
    return "";
}

fn collect_quoted_strings(
    arena: Allocator,
    text: []const u8,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '"' and text[i] != '\'') continue;
        const quote = text[i];
        const start = i + 1;
        i += 1;
        while (i < text.len and text[i] != quote) : (i += 1) {}
        if (i < text.len and i > start) {
            try out.append(arena, text[start..i]);
        }
    }
}

fn resolve_composer_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    target: []const u8,
    rule: *const import_config.LangRule,
    state: *ImportResolverState,
) Allocator.Error!?ResolvedImport {
    if (!state.composer_loaded) {
        state.composer_loaded = true;
        const read = try tree.read_text(arena, "composer.json", MANIFEST_BYTES_MAX);
        const ok = !read.missing and !read.refused and !read.too_big and
            !read.binary and read.data.len > 0;
        if (ok) {
            try parse_composer_json(arena, read.data, &state.composer_psr4);
        }
    }
    var best_len: usize = 0;
    var best_map: ?PathMapping = null;
    for (state.composer_psr4) |mapping| {
        if (mapping.pattern.len > best_len and std.mem.startsWith(u8, target, mapping.pattern)) {
            best_len = mapping.pattern.len;
            best_map = mapping;
        }
    }
    const matched = best_map orelse return null;
    const rest = target[matched.pattern.len..];
    for (matched.targets) |base| {
        if (try probe_segments(io, arena, root_dir, rule, base, rest)) |found| return found;
    }
    return null;
}

fn parse_tsconfig_json(
    arena: Allocator,
    source: []const u8,
    base_url_out: *?[]const u8,
    paths_out: *[]const PathMapping,
) Allocator.Error!void {
    const clean = try strip_json_comments(arena, source);
    const val = std.json.parseFromSliceLeaky(JsonValue, arena, clean, .{}) catch return;
    if (val != .object) return;
    const co = val.object.get("compilerOptions") orelse return;
    if (co != .object) return;
    if (co.object.get("baseUrl")) |bu| {
        if (bu == .string) {
            base_url_out.* = if (std.mem.eql(u8, bu.string, ".")) "" else bu.string;
        }
    }
    const paths_val = co.object.get("paths") orelse return;
    if (paths_val != .object) return;
    var list: std.ArrayList(PathMapping) = .empty;
    var it = paths_val.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .array) continue;
        var targets: std.ArrayList([]const u8) = .empty;
        for (entry.value_ptr.array.items) |item| {
            if (item == .string and item.string.len > 0) {
                try targets.append(arena, item.string);
            }
        }
        if (targets.items.len > 0) {
            try list.append(arena, .{ .pattern = entry.key_ptr.*, .targets = targets.items });
        }
    }
    paths_out.* = list.items;
}

fn parse_package_json(
    arena: Allocator,
    source: []const u8,
    mappings_out: *[]const PathMapping,
) Allocator.Error!void {
    const val = std.json.parseFromSliceLeaky(JsonValue, arena, source, .{}) catch return;
    if (val != .object) return;
    var list: std.ArrayList(PathMapping) = .empty;
    if (val.object.get("imports")) |imp_val| {
        if (imp_val == .object) {
            var it = imp_val.object.iterator();
            while (it.next()) |entry| {
                var targets: std.ArrayList([]const u8) = .empty;
                try collect_json_targets(arena, entry.value_ptr.*, &targets, 0);
                if (targets.items.len > 0) {
                    try list.append(arena, .{
                        .pattern = entry.key_ptr.*,
                        .targets = targets.items,
                    });
                }
            }
        }
    }
    if (val.object.get("name")) |name_val| {
        if (name_val == .string and name_val.string.len > 0) {
            var targets: std.ArrayList([]const u8) = .empty;
            if (val.object.get("exports")) |exp_val| {
                if (exp_val == .object) {
                    if (exp_val.object.get(".")) |dot_val| {
                        try collect_json_targets(arena, dot_val, &targets, 0);
                    }
                } else {
                    try collect_json_targets(arena, exp_val, &targets, 0);
                }
            }
            for ([_][]const u8{ "module", "main" }) |field| {
                if (val.object.get(field)) |fv| {
                    if (fv == .string and fv.string.len > 0) try targets.append(arena, fv.string);
                }
            }
            if (targets.items.len > 0) {
                try list.append(arena, .{ .pattern = name_val.string, .targets = targets.items });
            }
        }
    }
    mappings_out.* = list.items;
}

fn parse_composer_json(
    arena: Allocator,
    source: []const u8,
    mappings_out: *[]const PathMapping,
) Allocator.Error!void {
    const val = std.json.parseFromSliceLeaky(JsonValue, arena, source, .{}) catch return;
    if (val != .object) return;
    var list: std.ArrayList(PathMapping) = .empty;
    for ([_][]const u8{ "autoload", "autoload-dev" }) |section| {
        const sec_val = val.object.get(section) orelse continue;
        if (sec_val != .object) continue;
        const psr4 = sec_val.object.get("psr-4") orelse continue;
        if (psr4 != .object) continue;
        var it = psr4.object.iterator();
        while (it.next()) |entry| {
            var targets: std.ArrayList([]const u8) = .empty;
            try collect_json_targets(arena, entry.value_ptr.*, &targets, 0);
            if (targets.items.len > 0) {
                try list.append(arena, .{ .pattern = entry.key_ptr.*, .targets = targets.items });
            }
        }
    }
    mappings_out.* = list.items;
}

fn collect_json_targets(
    arena: Allocator,
    val: JsonValue,
    out: *std.ArrayList([]const u8),
    depth: u8,
) Allocator.Error!void {
    if (depth >= 16) return;
    switch (val) {
        .string => |s| if (s.len > 0) try out.append(arena, s),
        .array => |arr| for (arr.items) |item| {
            if (item == .string and item.string.len > 0) try out.append(arena, item.string);
        },
        .object => |obj| {
            for ([_][]const u8{ "types", "import", "default", "require" }) |k| {
                if (obj.get(k)) |v| try collect_json_targets(arena, v, out, depth + 1);
            }
        },
        else => {},
    }
}

fn strip_json_comments(arena: Allocator, source: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_str = false;
    while (i < source.len) {
        const c = source[i];
        if (in_str) {
            try out.append(arena, c);
            if (c == '\\' and i + 1 < source.len) {
                i += 1;
                try out.append(arena, source[i]);
            } else if (c == '"') {
                in_str = false;
            }
            i += 1;
            continue;
        }
        if (c == '"') {
            in_str = true;
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i += 2;
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
            i += 2;
            while (i + 1 < source.len and
                !(source[i] == '*' and source[i + 1] == '/')) : (i += 1)
            {}
            if (i + 1 < source.len) i += 2;
            continue;
        }
        try out.append(arena, c);
        i += 1;
    }
    return out.items;
}

fn apply_path_mappings(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rule: *const import_config.LangRule,
    base_url: []const u8,
    mappings: []const PathMapping,
    target: []const u8,
) Allocator.Error!?ResolvedImport {
    for (mappings) |mapping| {
        if (std.mem.findScalar(u8, mapping.pattern, '*')) |star| {
            const pre = mapping.pattern[0..star];
            const suf = mapping.pattern[star + 1 ..];
            if (target.len < pre.len + suf.len) continue;
            const match_ends = std.mem.startsWith(u8, target, pre) and
                std.mem.endsWith(u8, target, suf);
            if (!match_ends) continue;
            const mid = target[pre.len .. target.len - suf.len];
            for (mapping.targets) |tpl| {
                const expanded = if (std.mem.findScalar(u8, tpl, '*')) |tstar|
                    try std.fmt.allocPrint(
                        arena,
                        "{s}{s}{s}",
                        .{ tpl[0..tstar], mid, tpl[tstar + 1 ..] },
                    )
                else
                    tpl;
                if (try probe_target(io, arena, root_dir, rule, base_url, expanded)) |found| {
                    return found;
                }
            }
        } else if (std.mem.eql(u8, target, mapping.pattern)) {
            for (mapping.targets) |tpl| {
                if (try probe_target(io, arena, root_dir, rule, base_url, tpl)) |found| {
                    return found;
                }
            }
        }
    }
    return null;
}

fn probe_segments(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rule: *const import_config.LangRule,
    base_dir: []const u8,
    raw_target: []const u8,
) Allocator.Error!?ResolvedImport {
    var clean = std.mem.trim(u8, raw_target, " \t\r\n");
    const sep = if (rule.separator.len > 0) rule.separator else "/";
    if (rule.strip_trailing_group) {
        if (std.mem.findScalar(u8, clean, '{')) |brace| {
            clean = std.mem.trimEnd(u8, clean[0..brace], " \t");
            while (std.mem.endsWith(u8, clean, sep)) {
                clean = clean[0 .. clean.len - sep.len];
            }
        }
        if (std.mem.endsWith(u8, clean, "*")) {
            clean = std.mem.trimEnd(u8, clean[0 .. clean.len - 1], " \t");
            while (std.mem.endsWith(u8, clean, sep)) {
                clean = clean[0 .. clean.len - sep.len];
            }
        }
    }
    if (clean.len == 0) {
        if (base_dir.len == 0) return null;
        return probe_target(io, arena, root_dir, rule, "", base_dir);
    }

    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, clean, sep);
    while (it.next()) |chunk| {
        if (chunk.len == 0) continue;
        if (rule.alt_separator.len > 0) {
            var sub_it = std.mem.splitSequence(u8, chunk, rule.alt_separator);
            while (sub_it.next()) |part| {
                if (part.len > 0) try segments.append(arena, part);
            }
        } else {
            try segments.append(arena, chunk);
        }
    }
    if (segments.items.len == 0) return null;

    const full_rel = try std.mem.join(arena, "/", segments.items);
    if (try probe_target(io, arena, root_dir, rule, base_dir, full_rel)) |found| return found;

    if (rule.drop_last_segment) {
        if (segments.items.len > 1) {
            const parent_segs = segments.items[0 .. segments.items.len - 1];
            const parent_rel = try std.mem.join(arena, "/", parent_segs);
            if (try probe_target(io, arena, root_dir, rule, base_dir, parent_rel)) |found| {
                return found;
            }
        } else if (base_dir.len > 0) {
            if (try probe_target(io, arena, root_dir, rule, "", base_dir)) |found| return found;
        }
    }
    return null;
}

fn probe_target(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rule: *const import_config.LangRule,
    base_dir: []const u8,
    rel_target: []const u8,
) Allocator.Error!?ResolvedImport {
    const cand = try join_confined_rel(arena, base_dir, rel_target) orelse return null;
    const cand_kind = stat_kind(io, root_dir, cand);
    if (cand_kind == .file) return ResolvedImport.file(cand);
    for (rule.extensions) |ext| {
        if (!import_config.is_safe_path_token(ext)) continue;
        const raw_ext = try std.fmt.allocPrint(arena, "{s}{s}", .{ cand, ext });
        const with_ext = try join_confined_rel(arena, "", raw_ext) orelse continue;
        if (is_regular_file(io, root_dir, with_ext)) {
            return ResolvedImport.file(with_ext);
        }
    }
    for (rule.extensions) |old_ext| {
        if (!import_config.is_safe_path_token(old_ext)) continue;
        if (std.mem.endsWith(u8, cand, old_ext)) {
            const stem = cand[0 .. cand.len - old_ext.len];
            for (rule.extensions) |new_ext| {
                if (!import_config.is_safe_path_token(new_ext)) continue;
                if (std.mem.eql(u8, old_ext, new_ext)) continue;
                const raw_swapped = try std.fmt.allocPrint(arena, "{s}{s}", .{ stem, new_ext });
                const swapped = try join_confined_rel(arena, "", raw_swapped) orelse continue;
                if (is_regular_file(io, root_dir, swapped)) {
                    return ResolvedImport.file(swapped);
                }
            }
            break;
        }
    }
    if (cand_kind == .directory) {
        for (rule.index_files) |idx| {
            if (!import_config.is_safe_path_token(idx)) continue;
            const idx_path = try join_confined_rel(arena, cand, idx) orelse continue;
            if (is_regular_file(io, root_dir, idx_path)) {
                return ResolvedImport.file(idx_path);
            }
        }
        if (rule.allow_dir) {
            return .{ .path = cand, .is_dir = true, .is_external = false };
        }
    }
    return null;
}

fn stat_kind(io: Io, root_dir: Io.Dir, rel_path: []const u8) ?Io.File.Kind {
    const st = root_dir.statFile(io, rel_path, .{}) catch return null;
    return st.kind;
}

fn dir_name(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..slash];
}

/// Joins `base_dir` and `rel_target` cleanly, collapsing `.` and `..`, returning null if the
/// resulting path would escape above repository root or contains invalid characters.
pub fn join_confined_rel(
    arena: Allocator,
    base_dir: []const u8,
    rel_target: []const u8,
) Allocator.Error!?[]const u8 {
    if (rel_target.len == 0 or rel_target[0] == '/' or rel_target[0] == '\\') return null;
    if (std.mem.findScalar(u8, rel_target, 0) != null) return null;

    var stack: std.ArrayList([]const u8) = .empty;
    if (base_dir.len > 0) {
        var bit = std.mem.splitAny(u8, base_dir, "/\\");
        while (bit.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (stack.items.len == 0) return null;
                _ = stack.pop();
            } else {
                try stack.append(arena, part);
            }
        }
    }

    var tit = std.mem.splitAny(u8, rel_target, "/\\");
    while (tit.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (stack.items.len == 0) return null;
            _ = stack.pop();
        } else {
            try stack.append(arena, part);
        }
    }

    if (stack.items.len == 0) return null;
    return try std.mem.join(arena, "/", stack.items);
}

fn is_regular_file(io: Io, root_dir: Io.Dir, rel_path: []const u8) bool {
    const st = root_dir.statFile(io, rel_path, .{}) catch return false;
    return st.kind == .file;
}
