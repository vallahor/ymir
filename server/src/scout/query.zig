//! Scout queries: one call reads the files under at most four roots once, then runs up to eight
//! queries over them in order (orient, files, symbols, body, occurrences, references,
//! definition). A query may take the rows of an earlier one (`from`). Every query shares the
//! same entry, source and parse bounds, and the queries split the packet's byte budget, so a
//! later query is not starved by an earlier one. A bound that stops a scan marks the query
//! partial and names the bound: a missing row then does not prove absence.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const packet_module = @import("packet.zig");
const tree_module = @import("tree.zig");
const confine = @import("../search/confine.zig");
const Finder = @import("finder.zig");
const line_finder = @import("line_finder.zig");
const Store = @import("store.zig");
const Ignore = @import("../search/ignore.zig");
const context_budget = @import("../codemode/context_budget.zig");
const missing_hint = @import("missing_hint.zig");

const Op = packet_module.Op;
const Packet = packet_module.Packet;
const QueryResult = packet_module.QueryResult;
const Group = packet_module.Group;
const Symbol = packet_module.Symbol;
const Range = packet_module.Range;
const Rest = packet_module.Rest;
const Unsearched = packet_module.Unsearched;
const Tree = tree_module.Tree;
const Def = Finder.Def;

pub const QUERIES_MAX: u32 = 8;
pub const ROOTS_MAX: u32 = 4;
/// Cap on explicit file lists passed via `paths` or `qid` pipelining in repo queries.
pub const FILE_PATHS_MAX: u32 = 512;
/// Cap on rows returned by a single composed scout query.
pub const ROWS_MAX: u32 = 128;
/// The default page of an occurrences or references query.
const HITS_DEFAULT: u32 = 8;
/// A hit line in the compact view is cut after this many bytes.
const LINE_BYTES_MAX: u32 = 100;
/// The enclosing name of a hit row is cut after this many bytes.
const DEF_BYTES_MAX: u32 = 48;
/// Per-file counts listed after a page of hits, and test files listed.
const REST_MAX: u32 = 8;
/// Unread parts of a scope listed by size; the rest are summed in one "…" entry.
const UNSEARCHED_MAX: u32 = 8;
/// An orient excerpt: the first lines of a declaration file, cut after a line past the bytes.
const HEAD_LINES_MAX: u32 = 160;
const EXCERPT_BYTES_MAX: u32 = 480;
/// A file with a zero byte in its first bytes is binary: listed, never searched.
const BINARY_PROBE_BYTES = tree_module.BINARY_PROBE_BYTES;
/// The rendered bytes of one packet at most.
pub const PACKET_BYTES_MAX: u32 = 24 * 1024;
/// Default per-file syntax parse cap for unscaled directory scans (scales via `ContextBudget`).
pub const FILE_BYTES_MAX: u32 = 256 * 1024;
/// Default per-file syntax parse cap when a query explicitly targets a single file path.
pub const EXPLICIT_FILE_BYTES_MAX: u32 = 1024 * 1024;
/// Default byte budget for scanning size-skipped files during occurrences queries.
pub const SCAN_BYTES_MAX: u32 = 64 * 1024 * 1024;

pub const Bounds = struct {
    /// Directory entries a call lists at most.
    entries_max: u32 = 20_000,
    /// Source bytes a call loads at most.
    source_bytes_max: u32 = 16 * 1024 * 1024,
    /// A larger file is listed; syntax queries skip it, occurrences scans under `scan_bytes_max`.
    file_bytes_max: u32 = FILE_BYTES_MAX,
    /// Per-file syntax cap for explicit single-file targets (`0` = auto: `EXPLICIT_FILE_BYTES_MAX`
    /// unless file/scan bounds were explicitly tightened below defaults).
    explicit_file_bytes_max: u32 = 0,
    /// Bytes an occurrences query scans across size-skipped files at most.
    scan_bytes_max: u32 = SCAN_BYTES_MAX,
    /// Files a call parses for definitions at most.
    parses_max: u32 = 64,
    packet_bytes_max: u32 = PACKET_BYTES_MAX,

    /// Builds context-window-scaled scout bounds from `budget`.
    pub fn for_budget(budget: context_budget.ContextBudget) Bounds {
        return .{
            .source_bytes_max = budget.scout_source_bytes_max,
            .file_bytes_max = budget.scout_file_bytes_max,
            .explicit_file_bytes_max = budget.scout_explicit_file_bytes_max,
            .packet_bytes_max = budget.scout_packet_bytes_max,
        };
    }

    /// Builds context-window-scaled scout bounds for `context_window` tokens.
    pub fn for_window(context_window: u64) Bounds {
        return for_budget(context_budget.ContextBudget.for_window(context_window));
    }

    /// Effective per-file read/parse cap for either a directory scan or an explicit file target.
    pub fn file_limit(self: Bounds, explicit_file: bool) u32 {
        if (!explicit_file) return self.file_bytes_max;
        if (self.explicit_file_bytes_max > 0) {
            return @max(self.file_bytes_max, self.explicit_file_bytes_max);
        }
        if (self.file_bytes_max < FILE_BYTES_MAX or self.scan_bytes_max < SCAN_BYTES_MAX) {
            return self.file_bytes_max;
        }
        return @max(self.file_bytes_max, EXPLICIT_FILE_BYTES_MAX);
    }
};

/// The semantic seam of scout: the definition or the references resolved for
/// one definition. Without one, a references query is unavailable and a definition
/// query keeps its syntax rows.
pub const Semantic = struct {
    context: *anyopaque,
    /// The relation of `name`, defined at `path`:`line` (1-based): the rows from `offset`, at
    /// most `limit`, and the status and detail of the answer.
    relations: *const fn (
        context: *anyopaque,
        arena: Allocator,
        question: SemanticQuestion,
    ) Allocator.Error!SemanticAnswer,
};

pub const Relation = enum { definition, references };

pub const SemanticQuestion = struct {
    relation: Relation,
    /// The scan root that supplied the seed, or its directory for a file scope.
    root: []const u8,
    path: []const u8,
    /// 1-based: the line of the name, not of its doc comment.
    line: u32,
    name: []const u8,
    offset: u32,
    limit: u32,
    /// The scan was cancelled: the seam does no IO.
    cancelled: bool = false,
    /// The time left before the scan's deadline; null: the scan has no deadline.
    deadline_ns: ?u64 = null,
};

pub const SemanticRow = struct {
    /// Relative to the project root, as scout paths are; a row outside the scan is left out.
    path: []const u8,
    /// 1-based.
    first: u32,
    last: u32,
};

pub const SemanticAnswer = struct {
    /// One of confirmed, recovery, empty, unavailable, startup, error, timeout, cancelled,
    /// blocked and busy.
    status: packet_module.Status,
    /// The query's coverage text.
    detail: []const u8,
    rows: []const SemanticRow = &.{},
    partial: bool = false,
    more: bool = false,
    next: u32 = 0,
};

/// Semantic questions one scout call asks at most; past it, a query's semantic budget
/// is spent.
const SEMANTIC_FILES_MAX: u32 = 2;
/// The wait of one scout semantic question.
pub const SEMANTIC_WAIT_NS: u64 = std.time.ns_per_s;

pub const View = enum { compact, full };

pub const Target = struct {
    path: []const u8 = "",
    name: []const u8 = "",
    first: u32 = 0,
};

pub const Query = struct {
    id: []const u8,
    op: Op,
    path: []const u8 = "",
    symbol: []const u8 = "",
    pattern: []const u8 = "",
    from: []const u8 = "",
    target: Target = .{},
    offset: u32 = 0,
    limit: u32 = ROWS_MAX,
};

pub const Request = struct {
    roots: []const []const u8,
    queries: []const Query,
    view: View = .compact,
    /// The text is the JSON details, not the rows.
    json: bool = false,
};

pub const Parsed = union(enum) {
    request: Request,
    failure: []const u8,
};

/// The request's own fields.
pub const Control = enum { path, paths, queries, view, watch, json };
const Field =
    enum { id, op, path, symbol, pattern, text, query, from, offset, limit, target, glob };
const TargetField = enum { path, name, first };

const OPS = std.StaticStringMap(Op).initComptime(.{
    .{ "orient", .orient },
    .{ "files", .files },
    .{ "symbols", .symbols },
    .{ "body", .body },
    .{ "occurrences", .occurrences },
    .{ "search", .occurrences },
    .{ "grep", .occurrences },
    .{ "text", .occurrences },
    .{ "references", .references },
    .{ "definition", .definition },
});

pub const VIEWS = std.StaticStringMap(View).initComptime(.{
    .{ "compact", .compact },
    .{ "summary", .compact },
    .{ "paths", .compact },
    .{ "full", .full },
});

pub fn get(v: JsonValue, name: []const u8) ?JsonValue {
    return switch (v) {
        .object => |o| o.get(name),
        else => null,
    };
}

pub fn string_of(v: ?JsonValue) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

/// A path relative to the project with `/` between parts and no `.` or `..` part; "." is the
/// root. Null: the path leaves the project.
pub fn clean_path(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len > 0 and (raw[0] == '/' or raw[0] == '\\')) return null;
    if (raw.len > 1 and raw[1] == ':') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return null;
        try parts.append(arena, part);
    }
    if (parts.items.len == 0) return ".";
    return try std.mem.join(arena, "/", parts.items);
}

/// Use relative paths inside the checkout and canonical absolute paths outside it.
fn clean_at(arena: Allocator, checkout: []const u8, raw: []const u8) Allocator.Error!?[]const u8 {
    if (checkout.len == 0 and !std.fs.path.isAbsolute(raw)) return clean_path(arena, raw);
    const native = try tree_module.canonical(arena, checkout, raw);
    const full = try tree_module.slash_path(arena, native);
    if (checkout.len == 0) return full;
    const base = try tree_module.slash_path(arena, checkout);
    const tail = tree_module.relative(base, full) orelse return full;
    return if (tail.len == 0) "." else tail;
}

/// `path` is `scope` or inside it, in the same path namespace.
pub fn under(path: []const u8, scope: []const u8) bool {
    if (std.mem.eql(u8, scope, ".")) return !std.fs.path.isAbsolute(path);
    return tree_module.relative(scope, path) != null;
}

pub fn inside(path: []const u8, roots: []const []const u8) bool {
    for (roots) |root| {
        if (under(path, root)) return true;
    }
    return false;
}

fn join(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return arena.dupe(u8, name);
    return arena.print("{s}/{s}", .{ dir, name });
}

/// The request of a scout call, checked: every error is a message a model can act on.
pub fn parse(arena: Allocator, v: JsonValue) Allocator.Error!Parsed {
    return parse_request(arena, v, null);
}

pub fn parse_request(arena: Allocator, v: JsonValue, checkout: ?[]const u8) Allocator.Error!Parsed {
    if (v != .object) return .{ .failure = "scout arguments must be an object" };
    var request: Request = .{ .roots = &.{}, .queries = &.{} };
    var it = v.object.iterator();
    while (it.next()) |entry| {
        const control = std.meta.stringToEnum(Control, entry.key_ptr.*) orelse
            return .{
                .failure = try arena.print("unknown scout control: {s}", .{entry.key_ptr.*}),
            };
        const x = entry.value_ptr.*;
        switch (control) {
            .path, .paths, .queries => {},
            .view => request.view = VIEWS.get(string_of(x) orelse "") orelse
                return .{
                    .failure = "view must be \"compact\" (identities; \"summary\" and \"paths\" " ++
                        "are aliases) or \"full\" (bodies); narrow the listing with path or paths",
                },
            .watch, .json => {
                if (x != .bool) return .{ .failure = "watch/json must be boolean" };
                if (control == .watch and x.bool) return .{
                    .failure = "composed scout watch=true is unsupported",
                };
                if (control == .json) request.json = x.bool;
            },
        }
    }
    const roots = switch (try parse_roots(arena, v, checkout)) {
        .request => |r| r.roots,
        .failure => |f| return .{ .failure = f },
    };
    request.roots = roots;
    const all = get(v, "queries") orelse return .{ .failure = "queries must contain 1..8 objects" };
    if (all != .array or all.array.items.len == 0 or all.array.items.len > QUERIES_MAX) return .{
        .failure = "queries must contain 1..8 objects",
    };
    const queries = try arena.alloc(Query, all.array.items.len);
    for (all.array.items, queries, 0..) |x, *q, index| {
        var diagnostics: QueryDiagnostics = .{};
        parse_query(arena, x, queries[0..index], roots, checkout, q, &diagnostics) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |refusal| return .{
                .failure = try describe_query(arena, refusal, diagnostics),
            },
        };
    }
    request.queries = queries;
    return .{ .request = request };
}

pub fn parse_roots(
    arena: Allocator,
    v: JsonValue,
    checkout: ?[]const u8,
) Allocator.Error!Parsed {
    return parse_roots_with_max(arena, v, checkout, ROOTS_MAX);
}

pub fn parse_roots_with_max(
    arena: Allocator,
    v: JsonValue,
    checkout: ?[]const u8,
    max_roots: u32,
) Allocator.Error!Parsed {
    const one = get(v, "path");
    const many = get(v, "paths");
    if (one == null and many == null) return .{
        .failure = "composed scout requires explicit path or paths",
    };
    if (one != null and many != null) return .{
        .failure = "path and paths are mutually exclusive",
    };
    var raw: std.ArrayList([]const u8) = .empty;
    const list_opt: ?JsonValue = if (one) |p| blk: {
        if (p == .array) break :blk p;
        const s = string_of(p) orelse return .{ .failure = "path must be a string" };
        if (std.mem.findScalar(u8, s, ',') != null) {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |seg| {
                const trimmed = std.mem.trim(u8, seg, " \t");
                if (trimmed.len == 0) continue;
                try raw.append(arena, trimmed);
            }
            if (raw.items.len == 0 or raw.items.len > max_roots) {
                return .{ .failure = "paths must contain 1..4 roots" };
            }
            break :blk null;
        }
        try raw.append(arena, s);
        break :blk null;
    } else many;
    if (list_opt) |list| {
        if (list != .array or list.array.items.len == 0 or
            list.array.items.len > max_roots)
        {
            const got_zero = list == .array and list.array.items.len == 0;
            const msg = if (max_roots == ROOTS_MAX)
                if (got_zero)
                    "paths must contain 1..4 roots (got 0; check if an earlier filter returned " ++
                        "empty)"
                else
                    "paths must contain 1..4 roots"
            else if (got_zero)
                try std.fmt.allocPrint(
                    arena,
                    "paths must contain 1..{d} paths (got 0; check if an earlier filter " ++
                        "returned empty)",
                    .{max_roots},
                )
            else if (list == .array)
                try std.fmt.allocPrint(
                    arena,
                    "paths must contain 1..{d} paths (got {d})",
                    .{ max_roots, list.array.items.len },
                )
            else
                try std.fmt.allocPrint(
                    arena,
                    "paths must contain 1..{d} paths (got non-array)",
                    .{max_roots},
                );
            return .{ .failure = msg };
        }
        for (list.array.items) |x| {
            const p = string_of(x) orelse return .{
                .failure = "paths must contain nonempty strings",
            };
            if (std.mem.trim(u8, p, " \t").len == 0) return .{
                .failure = "paths must contain nonempty strings",
            };
            try raw.append(arena, p);
        }
    }
    const roots = try arena.alloc([]const u8, raw.items.len);
    for (raw.items, roots) |p, *root| {
        const cleaned = if (checkout) |base| try clean_at(arena, base, p) else try clean_path(arena, p);
        root.* = cleaned orelse return .{
            .failure = "scout path must be inside the project",
        };
    }
    return .{ .request = .{ .roots = roots, .queries = &.{} } };
}

/// Fills `q` from `x`. A refusal names its field, op or id in `diagnostics`.
fn parse_query(
    arena: Allocator,
    x: JsonValue,
    earlier: []const Query,
    roots: []const []const u8,
    checkout: ?[]const u8,
    q: *Query,
    diagnostics: *QueryDiagnostics,
) (QueryError || Allocator.Error)!void {
    if (x != .object) return error.NotObject;
    var op_name: []const u8 = "";
    // The literal aliases of a search pattern, checked in this order.
    var aliases: [2]?[]const u8 = .{ null, null };
    var offset: ?JsonValue = null;
    var limit: ?JsonValue = null;
    q.* = .{ .id = "", .op = .orient };
    var it = x.object.iterator();
    while (it.next()) |entry| {
        const field = std.meta.stringToEnum(Field, entry.key_ptr.*) orelse {
            diagnostics.name = entry.key_ptr.*;
            return error.UnknownField;
        };
        const y = entry.value_ptr.*;
        switch (field) {
            .id, .op, .path, .symbol, .pattern, .text, .query, .from => {
                const s = string_of(y) orelse return error.StringFieldType;
                switch (field) {
                    .id => q.id = s,
                    .op => op_name = s,
                    .path => q.path = s,
                    .symbol => q.symbol = s,
                    .pattern => q.pattern = s,
                    .from => q.from = s,
                    .text => aliases[0] = s,
                    .query => aliases[1] = s,
                    else => unreachable,
                }
            },
            .offset => offset = y,
            .limit => limit = y,
            .target => {
                if (y != .object) return error.TargetNotObject;
                var target_it = y.object.iterator();
                while (target_it.next()) |t| {
                    const target_field = std.meta.stringToEnum(
                        TargetField,
                        t.key_ptr.*,
                    ) orelse return error.UnknownTargetField;
                    switch (target_field) {
                        .path => q.target.path = string_of(
                            t.value_ptr.*,
                        ) orelse return error.TargetStringType,
                        .name => q.target.name = string_of(
                            t.value_ptr.*,
                        ) orelse return error.TargetStringType,
                        .first => {
                            const n = t.value_ptr.*;
                            if (n != .integer or n.integer < 1 or
                                n.integer > std.math.maxInt(u32)) return error.TargetFirst;
                            q.target.first = @intCast(n.integer);
                        },
                    }
                }
            },
            .glob => return error.GlobUnsupported,
        }
    }
    if (q.id.len == 0) return error.MissingId;
    const op = OPS.get(op_name);
    for (aliases, [_][]const u8{ "text", "query" }) |alias, name| {
        const t = alias orelse continue;
        if (op != .occurrences) {
            diagnostics.name = name;
            return error.TextNotOccurrences;
        }
        if (q.pattern.len > 0 and !std.mem.eql(u8, q.pattern, t)) return error.ConflictingSelector;
        q.pattern = t;
    }
    q.op = op orelse {
        diagnostics.name = op_name;
        return error.UnknownOp;
    };
    const has_target = q.target.path.len > 0 or q.target.name.len > 0 or q.target.first > 0;
    if (q.op == .occurrences and
        (q.symbol.len > 0 or (has_target and q.from.len == 0))) return error.SearchTarget;
    if (q.pattern.len > 0 and q.op != .files and q.op != .occurrences) return error.PatternOp;
    if (q.symbol.len > 0 and
        (q.op == .orient or q.op == .files or q.op == .occurrences)) return error.SymbolOp;
    if (q.from.len > 0 and (q.op == .orient or q.op == .files)) return error.FromOp;
    var prior = q.from.len == 0;
    for (earlier) |old| {
        if (std.mem.eql(u8, old.id, q.id)) return error.DuplicateId;
        if (std.mem.eql(u8, old.id, q.from)) prior = true;
    }
    if (!prior) {
        diagnostics.name = q.from;
        return error.FromUnknown;
    }
    const default_limit =
        if (q.op == .occurrences or q.op == .references) HITS_DEFAULT else ROWS_MAX;
    q.offset = option(offset, 0, 0) orelse return error.BadOffsetLimit;
    q.limit = option(limit, default_limit, 1) orelse return error.BadOffsetLimit;
    if (q.limit > ROWS_MAX) return error.BadOffsetLimit;
    if (q.op == .occurrences and q.pattern.len == 0 and
        q.from.len == 0) return error.OccurrencesNeedsPattern;
    if ((q.op == .body or q.op == .definition or q.op == .references) and q.symbol.len == 0 and
        q.from.len == 0) return error.NeedsSymbol;
    if (q.path.len > 0) {
        const cleaned = if (checkout) |base| try clean_at(arena, base, q.path) else try clean_path(arena, q.path);
        q.path = cleaned orelse return error.PathOutside;
        if (!inside(q.path, roots)) return error.PathOutsideRoots;
    }
    if (q.target.path.len > 0) {
        const cleaned = if (checkout) |base| try clean_at(arena, base, q.target.path) else try clean_path(arena, q.target.path);
        q.target.path = cleaned orelse return error.TargetOutside;
        if (!inside(q.target.path, roots)) return error.TargetOutsideRoots;
    }
}

const QueryError = error{
    NotObject,
    UnknownField,
    StringFieldType,
    ConflictingSelector,
    TargetNotObject,
    UnknownTargetField,
    TargetStringType,
    TargetFirst,
    GlobUnsupported,
    MissingId,
    UnknownOp,
    TextNotOccurrences,
    SearchTarget,
    PatternOp,
    SymbolOp,
    FromOp,
    DuplicateId,
    FromUnknown,
    BadOffsetLimit,
    OccurrencesNeedsPattern,
    NeedsSymbol,
    PathOutside,
    PathOutsideRoots,
    TargetOutside,
    TargetOutsideRoots,
};

/// The name a query refusal shows: the unknown field, the unknown op or the `from` id.
const QueryDiagnostics = struct { name: []const u8 = "" };

/// The text the model reads for a query refusal.
fn describe_query(
    arena: Allocator,
    err: QueryError,
    diagnostics: QueryDiagnostics,
) Allocator.Error![]const u8 {
    const literal = "{\"id\":\"hits\",\"op\":\"occurrences\",\"pattern\":\"literal\"}";
    return switch (err) {
        error.NotObject => "query must be an object",
        error.UnknownField => arena.print(
            "unknown query field: {s}; use id, op, path, symbol, pattern (text or query for " ++
                "occurrences), from, target, offset or limit",
            .{diagnostics.name},
        ),
        error.StringFieldType => "query string field has wrong type",
        error.ConflictingSelector => "conflicting pattern, text or query; keep one literal " ++
            "selector, e.g. " ++ literal,
        error.TargetNotObject => "target must be an object",
        error.UnknownTargetField => "unknown target field",
        error.TargetStringType => "target path/name must be strings",
        error.TargetFirst => "target first must be positive",
        error.GlobUnsupported => "query field \"glob\" is unsupported: narrow with path or " ++
            "paths; literal text goes in pattern, e.g. " ++
            "{\"id\":\"hits\",\"op\":\"occurrences\",\"path\":\"src/ui\",\"pattern\":\"filter\"}",
        error.MissingId => "query id is required",
        error.UnknownOp => arena.print(
            "unknown query op \"{s}\"; supported ops: orient, files, symbols, body, occurrences " ++
                "(search; text/pattern literal), references, definition",
            .{diagnostics.name},
        ),
        error.TextNotOccurrences => arena.print(
            "{s} is only supported for search/occurrences; use {s}",
            .{ diagnostics.name, literal },
        ),
        error.SearchTarget => "literal search does not accept symbol/target; use " ++ literal ++
            ", or symbols with symbol and a dependent body query",
        error.PatternOp => "pattern is supported only for files and occurrences",
        error.SymbolOp => "symbol is not supported for this op",
        error.FromOp => "from is not supported for orient/files",
        error.DuplicateId => "duplicate query id",
        error.FromUnknown => arena.print(
            "from=\"{s}\" names no earlier query in this call: from takes the id of a query " ++
                "listed before it in the same queries; for an earlier result use " ++
                "expand={{result_id=...,targets={{...}},op=\"body\"}} or repeat its query in " ++
                "this call",
            .{diagnostics.name},
        ),
        error.BadOffsetLimit => "invalid query offset/limit",
        error.OccurrencesNeedsPattern => "occurrences requires pattern or from",
        error.NeedsSymbol => "operation requires symbol or from",
        error.PathOutside => "query path must be inside the project",
        error.PathOutsideRoots => "query path exceeds explicit roots",
        error.TargetOutside => "target path must be inside the project",
        error.TargetOutsideRoots => "target path exceeds explicit roots",
    };
}

/// An integer option: `default` when absent, null when it is not an integer of at least `min`.
pub fn option(v: ?JsonValue, default: u32, min: u32) ?u32 {
    const x = v orelse return default;
    const n: i64 = switch (x) {
        .integer => |i| i,
        .float => |f| if (@floor(f) == f and f >= 0 and
            f <= std.math.maxInt(u32)) @intFromFloat(f) else return null,
        else => return null,
    };
    if (n < min or n > std.math.maxInt(u32)) return null;
    return @intCast(n);
}

pub const Source = struct {
    path: []const u8,
    kind: tree_module.Kind,
    language: ?line_finder.Language,
    /// The root the source was found under; the source itself when the root is a file.
    root: []const u8,
    alone: bool,
    data: []const u8 = "",
    stamp: ?tree_module.FileStamp = null,
    /// The data is the whole file.
    measured: bool = false,
    /// The file was over the file or source bound: its content is unknown.
    source_limit: bool = false,
    /// The file refused the read (its mode, or a kind that no read opens): its content is unknown.
    refused: bool = false,
    parsed: bool = false,
    parse_skipped: bool = false,
    /// Null: not parsed, or no definition finder for the language.
    defs: ?[]const Def = null,
};

const DEADLINE_SECONDS_MAX = packet_module.DEADLINE_SECONDS_MAX;

const Scan = struct {
    io: std.Io,
    started: ?std.Io.Timestamp = null,
    arena: Allocator,
    tree: Tree,
    finder: Finder,
    bounds: Bounds,
    semantic: ?Semantic = null,
    semantic_calls: u32 = 0,
    entries_left: u32,
    source_left: u32,
    scan_left: u32 = 64 * 1024 * 1024,
    parses: u32 = 0,
    partial: bool = false,
    /// Partial for a cause other than a file exceeding the source-size load bound.
    non_source_partial: bool = false,
    entries_out: bool = false,
    blocked: bool = false,
    generated: @import("inventory_rules.zig").Generated = .{},
    path_prefix: []const u8 = "",
    path_filter: ?PathFilter = null,
    /// Files with a generated-code banner stay: a query for exact rows must not lose them.
    keep_generated: bool = false,

    fn expired(scan: *const Scan) bool {
        const started = scan.started orelse return false;
        return started.untilNow(scan.io, .awake).toSeconds() >= DEADLINE_SECONDS_MAX;
    }

    /// The time left before the deadline; null: the scan has no start time.
    fn left_ns(scan: *const Scan) ?u64 {
        const started = scan.started orelse return null;
        const spent = started.untilNow(scan.io, .awake).nanoseconds;
        const total: i96 = DEADLINE_SECONDS_MAX * std.time.ns_per_s;
        if (spent >= total) return 0;
        return @intCast(total - spent);
    }

    /// The language a group names for a source; a folder names none.
    fn language_of(scan: *Scan, source: *const Source) Allocator.Error!?[]const u8 {
        if (source.kind != .file) return null;
        return scan.generated.language_of(scan.arena, scan.finder, source.path);
    }

    fn cancelled(scan: *const Scan) bool {
        scan.io.checkCancel() catch |err| switch (err) {
            error.Canceled => {
                scan.io.recancel();
                return true;
            },
        };
        return false;
    }

    fn stopped(scan: *const Scan) bool {
        if (scan.expired()) return true;
        return scan.cancelled();
    }

    fn mark_partial(scan: *Scan) void {
        scan.partial = true;
        scan.non_source_partial = true;
    }

    fn admit(scan: *Scan, path: []const u8) Allocator.Error!bool {
        const denied = try scan.tree.denied(scan.arena, path);
        if (denied.len == 0) return true;
        scan.blocked = true;
        scan.mark_partial();
        return false;
    }
};

const Node = struct { path: []const u8, kind: tree_module.Kind };

fn entry_less(_: void, a: tree_module.Entry, b: tree_module.Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The ignore rules of a scan: the `.rgignore`, `.ignore` and `.gitignore` of each folder from
/// the project root down, and the `.git/info/exclude` of the project root. The files are read
/// through the tree, after the read scope admits them, and draw on the source bound; a file
/// that does not fit makes the scan partial. Git rules apply only inside a repository.
const Rules = struct {
    ignore: Ignore = .{},
    const Scope = struct { levels: Ignore.Levels = Ignore.LEVELS_NONE, git: bool = false };

    fn control_path(scan: *Scan, folder: []const u8, name: []const u8) Allocator.Error![]const u8 {
        const path = try std.fs.path.resolve(scan.arena, &.{ scan.tree.checkout, folder, name });
        const slash = try tree_module.slash_path(scan.arena, path);
        if (scan.tree.checkout.len == 0) return slash;
        const base = try tree_module.slash_path(scan.arena, scan.tree.checkout);
        return tree_module.relative(base, slash) orelse slash;
    }

    fn exclude_file(
        rules: *Rules,
        scan: *Scan,
        folder: []const u8,
        marker: []const u8,
        kind: tree_module.Kind,
    ) Allocator.Error!?[]const u8 {
        if (kind == .directory) return try join(scan.arena, marker, "info/exclude");
        const data = try rules.read_input(scan, marker) orelse return null;
        const line = data[0 .. std.mem.findScalar(u8, data, '\n') orelse data.len];
        const prefix = "gitdir:";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        const name = std.mem.trim(u8, line[prefix.len..], " \t\r");
        if (name.len == 0) return null;
        const control = try control_path(scan, folder, name);
        const path = try join(scan.arena, control, "commondir");
        const common = if (try rules.read_input(scan, path)) |bytes|
            try control_path(scan, control, std.mem.trim(u8, bytes, " \t\r\n"))
        else
            control;
        return try join(scan.arena, common, "info/exclude");
    }

    /// The levels of `root` (a folder) before its own files.
    fn above(
        rules: *Rules,
        scan: *Scan,
        root: []const u8,
        named: Ignore.Named,
    ) Allocator.Error!Scope {
        var levels: Scope = .{};
        const outside = std.fs.path.isAbsolute(root);
        const top = if (outside) root else scan.tree.checkout;
        // A top folder below the folder of its repository is inside that repository too.
        if (scan.tree.disk_copy()) |disk| {
            if (std.fs.path.dirname(top)) |parent| {
                levels.git = try Ignore.in_repository(scan.arena, disk.io, parent);
            }
        }
        // The rules of the project do not apply outside it.
        if (outside or std.mem.eql(u8, root, ".")) return levels;
        levels = try rules.enter(scan, ".", levels);
        var from: usize = 0;
        while (std.mem.findScalarPos(u8, root, from, '/')) |slash| {
            levels.levels = rules.ignore.levels_for(levels.levels, root[0..slash], named);
            levels = try rules.enter(scan, root[0..slash], levels);
            from = slash + 1;
        }
        levels.levels = rules.ignore.levels_for(levels.levels, root, named);
        return levels;
    }

    /// The levels inside `folder`: its own ignore files over `levels`.
    fn enter(
        rules: *Rules,
        scan: *Scan,
        folder: []const u8,
        levels: Scope,
    ) Allocator.Error!Scope {
        const base = if (std.mem.eql(u8, folder, ".")) "" else folder;
        var here = levels;
        const marker = try join(scan.arena, folder, ".git");
        if (try scan.admit(marker)) {
            if (scan.tree.kind(marker)) |kind| {
                here.git = true;
                here.levels.set(.git, .none);
                if (try rules.exclude_file(scan, folder, marker, kind)) |file| {
                    here.levels.set(.git, try rules.level(scan, file, base, .none));
                }
            }
        }
        for (std.enums.values(Ignore.Kind)) |kind| {
            if (kind == .git and !here.git) continue;
            const path = try join(scan.arena, folder, Ignore.FILE_NAMES.get(kind));
            here.levels.set(kind, try rules.level(scan, path, base, here.levels.get(kind)));
        }
        return here;
    }

    fn read_input(rules: *Rules, scan: *Scan, path: []const u8) Allocator.Error!?[]const u8 {
        if (scan.stopped()) {
            scan.mark_partial();
            return null;
        }
        if (!try scan.admit(path)) return null;
        if (!rules.ignore.reserve()) {
            scan.mark_partial();
            return null;
        }
        // The file and one more byte fit, as the reference reads it.
        const room = @min(scan.bounds.file_bytes_max, scan.source_left -| 1);
        const read = try read_outside(scan, path, room);
        if (read.missing) {
            if (read.refused) scan.mark_partial();
            rules.ignore.release();
            return null;
        }
        if (read.too_big or scan.source_left == 0) {
            scan.mark_partial();
            return null;
        }
        scan.source_left -= @intCast(read.data.len);
        return read.data;
    }

    /// An ignore input that no handle of the tree holds: a linked worktree keeps its common git
    /// folder outside the checkout. The reference opens it by its absolute path after the read
    /// scope admits it (a0301b53d:src/harness/scout_scan_io.odin:33-86).
    fn read_outside(scan: *Scan, path: []const u8, room: u32) Allocator.Error!tree_module.Read {
        var disk = scan.tree.disk_copy() orelse return scan.tree.read(scan.arena, path, room);
        if (disk.locate(path) != null) return scan.tree.read(scan.arena, path, room);
        const folder = std.fs.path.dirname(path) orelse
            return .{ .missing = true, .refused = true };
        const dir = confine.open_absolute_dir(disk.io, folder) catch |err| return .{
            .missing = true,
            .refused = err != error.Missing,
        };
        defer dir.close(disk.io);
        disk.root = dir;
        disk.pins = &.{};
        return disk.tree().read(scan.arena, std.fs.path.basename(path), room);
    }

    fn level(
        rules: *Rules,
        scan: *Scan,
        path: []const u8,
        base: []const u8,
        parent: Ignore.Level,
    ) Allocator.Error!Ignore.Level {
        const data = try rules.read_input(scan, path) orelse return parent;
        const entered = rules.ignore.enter_text(scan.arena, data, base, parent, null) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // No stop is given: the parse never ends early.
                error.Canceled, error.Timeout => unreachable,
            };
        if (entered) |result| return result;
        scan.mark_partial();
        return parent;
    }
};

const Pending = struct { path: []const u8, kind: tree_module.Kind, levels: Rules.Scope };
/// True when `path` (or any descendant when `folder` is true) can start with `prefix`.
/// Keeps sibling prefixes (e.g. `prefix = "src"` keeps both `"src"` and `"src_extra"`,
/// and `prefix = "src/runner"` enters ancestor `"src"` while pruning `"docs"`).
pub fn path_can_match_prefix(path: []const u8, folder: bool, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (folder and std.mem.eql(u8, path, ".")) return true;
    if (std.mem.startsWith(u8, path, prefix)) return true;
    if (!folder) return false;
    return path.len < prefix.len and
        std.mem.startsWith(u8, prefix, path) and
        prefix[path.len] == '/';
}

/// `root` and the files and folders under it, depth first with names sorted in each folder,
/// as the reference scan orders them. `Ignore.leaves_out` decides what is left out.
fn walk(scan: *Scan, root: []const u8) Allocator.Error![]const Node {
    var rules: Rules = .{};
    var nodes: std.ArrayList(Node) = .empty;
    var stack: std.ArrayList(Pending) = .empty;
    try stack.append(scan.arena, .{
        .path = root,
        .kind = .directory,
        .levels = try rules.above(scan, root, .folder),
    });
    // Each folder is listed once, and every listed entry is charged to the entry bound.
    while (stack.pop()) |pending| {
        if (scan.stopped()) {
            scan.mark_partial();
            break;
        }
        try nodes.append(scan.arena, .{ .path = pending.path, .kind = pending.kind });
        if (pending.kind != .directory) continue;
        if (scan.path_filter) |pf| {
            if (!pf.enter_dir(pf.ctx, pending.path)) continue;
        }
        const listing = try scan.tree.list(scan.arena, pending.path, scan.entries_left);
        assert(listing.examined <= scan.entries_left);
        scan.entries_left -= listing.examined;
        if (listing.cut) {
            scan.mark_partial();
            scan.entries_out = true;
        }
        const here = try rules.enter(scan, pending.path, pending.levels);
        const sorted = try scan.arena.dupe(tree_module.Entry, listing.entries);
        std.mem.sort(tree_module.Entry, sorted, {}, entry_less);
        const start = stack.items.len;
        for (sorted) |entry| {
            const folder = entry.kind == .directory;
            const path = try join(scan.arena, pending.path, entry.name);
            if (!path_can_match_prefix(path, folder, scan.path_prefix)) continue;
            if (scan.path_filter) |pf| {
                if (folder) {
                    if (!pf.allow_dir(pf.ctx, path)) continue;
                } else {
                    if (!pf.allow_file(pf.ctx, path)) continue;
                }
            }
            if (!try scan.admit(path)) continue;
            if (rules.ignore.leaves_out(here.levels, path, folder) != null) continue;
            try stack.append(scan.arena, .{ .path = path, .kind = entry.kind, .levels = here });
        }
        std.mem.reverse(Pending, stack.items[start..]);
    }
    return nodes.items;
}

const MARKERS = [_][]const u8{
    "README.md",    "README",     "AGENTS.md", "Makefile",       "build.zig",      "build.zig.zon",
    "package.json", "Cargo.toml", "go.mod",    "pyproject.toml", "CMakeLists.txt",
};

fn base_name(path: []const u8) []const u8 {
    const cut = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[cut + 1 ..];
}

/// A file orient shows the head of: a readme, an agent guide, a build or package manifest, a
/// shell script.
fn declaration(path: []const u8) bool {
    const base = base_name(path);
    for (MARKERS) |marker| {
        if (std.mem.eql(u8, base, marker)) return true;
    }
    return std.mem.endsWith(u8, base, ".sh");
}

/// Load and row order: folders and source code, then prose and data, then unknown files.
fn tier(node: Node) u32 {
    if (node.kind == .directory or declaration(node.path)) return 0;
    const language = line_finder.language_of(node.path) orelse return 2;
    return switch (language) {
        .markdown, .json, .yaml, .toml => 1,
        else => 0,
    };
}

const TIERS: u32 = 3;

fn needed(queries: []const Query, path: []const u8) bool {
    for (queries) |q| {
        if (q.from.len > 0 and q.op != .occurrences) continue;
        if (q.path.len > 0 and !under(path, q.path)) continue;
        switch (q.op) {
            .orient => if (declaration(path)) return true,
            .files => {},
            else => return true,
        }
    }
    return false;
}

const Loaded = enum { retain, generated };

fn is_explicit_target(queries: []const Query, path: []const u8) bool {
    for (queries) |q| {
        if (q.path.len > 0 and std.mem.eql(u8, q.path, path)) return true;
    }
    return false;
}

/// Minimum needed files in a tier before parallel disk reads start.
const LOAD_PARALLEL_MIN: usize = 8;
/// Maximum concurrent pool_threads reading files in a tier.
const LOAD_THREADS_MAX: usize = 16;
/// Maximum files prefetched in one bounded parallel batch.
const LOAD_BATCH_MAX: usize = 256;
/// Retained scratch capacity per load slot between batches.
const LOAD_SCRATCH_RETAIN_MAX: usize = 256 * 1024;

/// Minimum unparsed candidate files before parallel parse-ahead starts.
const PARSE_PARALLEL_MIN: usize = 4;
/// Maximum concurrent pool_threads parsing files in one batch.
const PARSE_THREADS_MAX: usize = 8;
/// Maximum files parsed in one bounded parallel batch.
const PARSE_BATCH_MAX: usize = 32;
/// Retained scratch capacity per parse slot between batches.
const PARSE_SCRATCH_RETAIN_MAX: usize = 256 * 1024;

fn commit_read(
    scan: *Scan,
    source: *Source,
    explicit_file: bool,
    read: tree_module.Read,
    copy_into_arena: bool,
) Allocator.Error!Loaded {
    const per_file_cap = scan.bounds.file_limit(source.alone or explicit_file);
    const bytes_max = @min(per_file_cap, scan.source_left);
    if (read.too_big) {
        source.source_limit = true;
        scan.partial = true;
        return .retain;
    }
    if (read.missing) {
        source.refused = read.refused;
        return .retain;
    }
    if (read.data.len > bytes_max) {
        source.source_limit = true;
        scan.partial = true;
        return .retain;
    }
    scan.source_left -= @intCast(read.data.len);
    const probe = read.data[0..@min(read.data.len, BINARY_PROBE_BYTES)];
    if (std.mem.findScalar(u8, probe, 0) != null) return .retain;
    // The banner is measured source, not a filename heuristic. Charge its read before omitting it.
    if (!scan.keep_generated and
        try scan.generated.detect(scan.arena, source.path, read.data)) return .generated;
    source.data = if (read.data.len == 0)
        ""
    else if (copy_into_arena)
        try scan.arena.dupe(u8, read.data)
    else
        read.data;
    source.stamp = read.stamp;
    source.measured = true;
    return .retain;
}

fn load(scan: *Scan, source: *Source, explicit_file: bool) Allocator.Error!Loaded {
    if (scan.stopped()) {
        scan.mark_partial();
        return .retain;
    }
    const per_file_cap = scan.bounds.file_limit(source.alone or explicit_file);
    const bytes_max = @min(per_file_cap, scan.source_left);
    const read = try scan.tree.read(scan.arena, source.path, bytes_max);
    return commit_read(scan, source, explicit_file, read, false);
}

const TierItem = struct {
    source: Source,
    needs_load: bool,
    explicit: bool,
    omitted: bool = false,
};

const LoadTask = struct {
    path: []const u8,
    bytes_max: u32,
};

const LoadSlot = struct {
    ready: bool = false,
    read: tree_module.Read = .{},
};

const LoadShared = struct {
    scan: *const Scan,
    disk: tree_module.DiskTree,
    tasks: []const LoadTask,
    slots: []LoadSlot,
    next_index: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),
    oom: std.atomic.Value(bool) = .init(false),
};

const LoadThread = struct {
    shared: *LoadShared = undefined,
    arena: std.heap.ArenaAllocator,
    is_main: bool = false,

    fn run(slot: *LoadThread) void {
        const shared = slot.shared;
        var disk = shared.disk;
        const tree = disk.tree();
        while (!shared.oom.load(.acquire) and !shared.stopped.load(.acquire)) {
            if (slot.is_main and shared.scan.stopped()) {
                shared.stopped.store(true, .release);
                return;
            }
            const index = shared.next_index.fetchAdd(1, .monotonic);
            if (index >= shared.tasks.len) break;
            const task = shared.tasks[index];
            const read = tree.read(slot.arena.allocator(), task.path, task.bytes_max) catch {
                shared.oom.store(true, .release);
                return;
            };
            shared.slots[index] = .{ .ready = true, .read = read };
        }
    }
};

fn load_tier_parallel(
    scan: *Scan,
    disk: tree_module.DiskTree,
    items: []TierItem,
    pending: []const usize,
) Allocator.Error!void {
    const cpu_count: usize = std.Thread.getCpuCount() catch 4;
    const max_threads: usize = @min(@min(cpu_count, LOAD_THREADS_MAX), pending.len / 2);
    if (max_threads <= 1) {
        for (pending) |item_index| {
            const item = &items[item_index];
            if (try load(scan, &item.source, item.explicit) == .generated) item.omitted = true;
        }
        return;
    }

    var pool_threads: [LOAD_THREADS_MAX]LoadThread = undefined;
    for (0..max_threads) |w| {
        pool_threads[w] = .{ .arena = .init(std.heap.smp_allocator) };
    }
    defer for (0..max_threads) |w| pool_threads[w].arena.deinit();

    var offset: usize = 0;
    while (offset < pending.len) {
        if (scan.stopped()) {
            for (pending[offset..]) |item_index| {
                const item = &items[item_index];
                if (try load(scan, &item.source, item.explicit) == .generated) item.omitted = true;
            }
            return;
        }
        const end = @min(offset + LOAD_BATCH_MAX, pending.len);
        const batch = pending[offset..end];
        offset = end;

        const thread_count = @min(max_threads, batch.len / 2);
        if (batch.len < LOAD_PARALLEL_MIN or thread_count <= 1) {
            for (batch) |item_index| {
                const item = &items[item_index];
                if (try load(scan, &item.source, item.explicit) == .generated) item.omitted = true;
            }
            continue;
        }

        var tasks: [LOAD_BATCH_MAX]LoadTask = undefined;
        for (batch, 0..) |item_index, slot_index| {
            const item = &items[item_index];
            const per_file_cap = scan.bounds.file_limit(item.source.alone or item.explicit);
            tasks[slot_index] = .{
                .path = item.source.path,
                .bytes_max = @min(per_file_cap, scan.source_left),
            };
        }
        var slots: [LOAD_BATCH_MAX]LoadSlot = @splat(.{});
        var shared: LoadShared = .{
            .scan = scan,
            .disk = disk,
            .tasks = tasks[0..batch.len],
            .slots = slots[0..batch.len],
        };
        for (0..thread_count) |w| {
            pool_threads[w].shared = &shared;
            pool_threads[w].is_main = (w == 0);
        }

        var group: std.Io.Group = .init;
        defer group.cancel(scan.io);
        for (1..thread_count) |w| {
            group.async(scan.io, LoadThread.run, .{&pool_threads[w]});
        }
        LoadThread.run(&pool_threads[0]);
        group.await(scan.io) catch {
            shared.stopped.store(true, .release);
            scan.mark_partial();
            scan.io.recancel();
        };
        if (shared.oom.load(.acquire)) return error.OutOfMemory;

        for (batch, slots[0..batch.len]) |item_index, slot| {
            const item = &items[item_index];
            if (scan.stopped()) {
                scan.mark_partial();
                continue;
            }
            const loaded: Loaded = if (slot.ready)
                try commit_read(scan, &item.source, item.explicit, slot.read, true)
            else
                try load(scan, &item.source, item.explicit);
            if (loaded == .generated) item.omitted = true;
        }

        for (0..thread_count) |w| {
            _ = pool_threads[w].arena.reset(.{ .retain_with_limit = LOAD_SCRATCH_RETAIN_MAX });
        }
    }
}

/// Every file and folder under the roots, once, in tier order; the files a query reads are
/// loaded, source code first, so the source bound stops in prose and data before code.
pub const Collected = struct {
    sources: []Source,
    partial: bool = false,
    /// Partial for a cause other than a file over the load bound.
    non_source_partial: bool = false,
    entries_out: bool = false,
    blocked: bool = false,
};

/// Reuses scout's walk, ignore rules, admission checks, parallel file loading, and bounds
/// for repository queries (`repo_query.zig`) without duplicating discovery logic.
pub const PathFilter = struct {
    ctx: *const anyopaque,
    /// False: the folder is a row, and the walk does not list it.
    enter_dir: *const fn (*const anyopaque, []const u8) bool = enter_all,
    allow_dir: *const fn (*const anyopaque, []const u8) bool,
    allow_file: *const fn (*const anyopaque, []const u8) bool,

    pub fn enter_all(_: *const anyopaque, _: []const u8) bool {
        return true;
    }
};

pub fn collect_sources(
    io: std.Io,
    arena: Allocator,
    tree: Tree,
    finder: Finder,
    bounds: Bounds,
    roots: []const []const u8,
    load_content: bool,
    path_prefix: []const u8,
) Allocator.Error!Collected {
    return collect_sources_filtered(
        io,
        arena,
        tree,
        finder,
        bounds,
        roots,
        load_content,
        path_prefix,
        null,
    );
}

pub fn collect_sources_filtered(
    io: std.Io,
    arena: Allocator,
    tree: Tree,
    finder: Finder,
    bounds: Bounds,
    roots: []const []const u8,
    load_content: bool,
    path_prefix: []const u8,
    path_filter: ?PathFilter,
) Allocator.Error!Collected {
    var scan: Scan = .{
        .io = io,
        .started = std.Io.Timestamp.now(io, .awake),
        .arena = arena,
        .tree = tree,
        .finder = finder,
        .bounds = bounds,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
        .scan_left = bounds.scan_bytes_max,
        .path_prefix = path_prefix,
        .path_filter = path_filter,
        .keep_generated = true,
    };
    const dummy = [_]Query{.{
        .id = "q",
        .op = if (load_content) .occurrences else .files,
    }};
    const sources = try collect(&scan, roots, &dummy);
    return .{
        .sources = sources,
        .partial = scan.partial,
        .non_source_partial = scan.non_source_partial,
        .entries_out = scan.entries_out,
        .blocked = scan.blocked,
    };
}

fn collect(
    scan: *Scan,
    roots: []const []const u8,
    queries: []const Query,
) Allocator.Error![]Source {
    var sources: std.ArrayList(Source) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    var tier_scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer tier_scratch.deinit();
    for (roots) |root| {
        if (!try scan.admit(root)) continue;
        const kind = scan.tree.kind(root) orelse {
            scan.mark_partial();
            continue;
        };
        if (kind == .file) {
            if (!path_can_match_prefix(root, false, scan.path_prefix)) continue;
            if (scan.path_filter) |pf| {
                if (!pf.allow_file(pf.ctx, root)) continue;
            }
            if (seen.contains(root)) continue;
            var rules: Rules = .{};
            const scope = try rules.above(scan, root, .file);
            if (rules.ignore.leaves_out(scope.levels, root, false) != null) continue;
            try seen.put(scan.arena, root, {});
            var source: Source = .{
                .path = root,
                .kind = .file,
                .language = line_finder.language_of(root),
                .root = root,
                .alone = true,
            };
            if (needed(queries, root)) {
                if (try load(scan, &source, true) == .generated) continue;
            }
            try sources.append(scan.arena, source);
            continue;
        }
        if (!path_can_match_prefix(root, true, scan.path_prefix)) continue;
        if (scan.path_filter) |pf| {
            if (!pf.allow_dir(pf.ctx, root)) continue;
        }
        const nodes = try walk(scan, root);
        const disk = scan.tree.disk_copy();
        for (0..TIERS) |t| {
            defer _ = tier_scratch.reset(.{ .retain_with_limit = LOAD_SCRATCH_RETAIN_MAX });
            const scratch = tier_scratch.allocator();
            var items: std.ArrayList(TierItem) = .empty;
            var pending: std.ArrayList(usize) = .empty;
            for (nodes) |node| {
                if (tier(node) != t or seen.contains(node.path)) continue;
                try seen.put(scan.arena, node.path, {});
                const needs_load = node.kind == .file and needed(queries, node.path);
                const explicit = needs_load and is_explicit_target(queries, node.path);
                const item_index = items.items.len;
                try items.append(scratch, .{
                    .source = .{
                        .path = node.path,
                        .kind = node.kind,
                        .language = line_finder.language_of(node.path),
                        .root = root,
                        .alone = false,
                    },
                    .needs_load = needs_load,
                    .explicit = explicit,
                });
                if (needs_load) try pending.append(scratch, item_index);
            }
            if (disk != null and pending.items.len >= LOAD_PARALLEL_MIN and !scan.stopped()) {
                try load_tier_parallel(scan, disk.?, items.items, pending.items);
            } else {
                for (pending.items) |item_index| {
                    const item = &items.items[item_index];
                    if (try load(scan, &item.source, item.explicit) == .generated) {
                        item.omitted = true;
                    }
                }
            }
            for (items.items) |item| {
                if (!item.omitted) try sources.append(scan.arena, item.source);
            }
        }
    }
    return sources.items;
}

/// Clones definitions from a slot scratch arena into `arena` using one contiguous string buffer.
fn clone_defs(arena: Allocator, defs: []const Def) Allocator.Error![]const Def {
    if (defs.len == 0) return &.{};
    comptime assert(@typeInfo(Def).@"struct".field_names.len == 9);
    const out = try arena.alloc(Def, defs.len);
    var bytes: usize = 0;
    for (defs) |d| {
        bytes += d.name.len + d.parent.len + d.signature.len + d.label.len;
    }
    const strings: []u8 = if (bytes > 0) try arena.alloc(u8, bytes) else &.{};
    var at: usize = 0;
    for (defs, out) |d, *dst| {
        dst.* = d;
        inline for (.{ "name", "parent", "signature", "label" }) |field| {
            const src = @field(d, field);
            if (src.len > 0) {
                @memcpy(strings[at .. at + src.len], src);
                @field(dst, field) = strings[at .. at + src.len];
                at += src.len;
            } else {
                @field(dst, field) = "";
            }
        }
    }
    assert(at == bytes);
    return out;
}

/// Parses a loaded source once under the shared parse bound.
fn parse_source(scan: *Scan, source: *Source) Allocator.Error!void {
    if (source.parsed or !source.measured or scan.stopped()) return;
    if (scan.parses >= scan.bounds.parses_max) {
        source.parse_skipped = true;
        return;
    }
    source.parsed = true;
    scan.parses += 1;
    source.defs = try scan.finder.defs(scan.arena, source.path, source.data);
}

const ParseSlot = struct {
    ready: bool = false,
    defs: ?[]const Def = null,
};

const ParseShared = struct {
    scan: *const Scan,
    sources: []const Source,
    batch: []const usize,
    slots: []ParseSlot,
    next_index: std.atomic.Value(usize) = .init(0),
    stopped: std.atomic.Value(bool) = .init(false),
    oom: std.atomic.Value(bool) = .init(false),
};

const ParseThread = struct {
    shared: *ParseShared = undefined,
    arena: std.heap.ArenaAllocator,
    is_main: bool = false,

    fn run(slot: *ParseThread) void {
        const shared = slot.shared;
        const finder = shared.scan.finder;
        while (!shared.oom.load(.acquire) and !shared.stopped.load(.acquire)) {
            if (slot.is_main and shared.scan.stopped()) {
                shared.stopped.store(true, .release);
                return;
            }
            const slot_index = shared.next_index.fetchAdd(1, .monotonic);
            if (slot_index >= shared.batch.len) break;
            const source = &shared.sources[shared.batch[slot_index]];
            const defs = finder.defs(slot.arena.allocator(), source.path, source.data) catch {
                shared.oom.store(true, .release);
                return;
            };
            shared.slots[slot_index] = .{ .ready = true, .defs = defs };
        }
    }
};

/// Parses up to `parses_max - scan.parses` unique unparsed measured candidates in deterministic
/// order, using bounded parallel pool_threads when enough files remain to parse.
fn parse_sources_batch(
    scan: *Scan,
    sources: []Source,
    candidates: []const usize,
    scratch: Allocator,
) Allocator.Error!void {
    if (candidates.len == 0 or scan.stopped()) return;
    const remaining = scan.bounds.parses_max -| scan.parses;
    if (remaining == 0) return;

    const queued = try scratch.alloc(bool, sources.len);
    defer scratch.free(queued);
    @memset(queued, false);

    var work: std.ArrayList(usize) = .empty;
    defer work.deinit(scratch);
    try work.ensureTotalCapacity(scratch, @min(candidates.len, remaining));
    for (candidates) |index| {
        if (work.items.len >= remaining) break;
        if (queued[index]) continue;
        const source = &sources[index];
        if (source.parsed or !source.measured) continue;
        queued[index] = true;
        work.appendAssumeCapacity(index);
    }
    if (work.items.len == 0) return;

    const cpu_count: usize = std.Thread.getCpuCount() catch 4;
    const max_threads: usize = @min(@min(cpu_count, PARSE_THREADS_MAX), work.items.len / 2);
    if (work.items.len < PARSE_PARALLEL_MIN or max_threads <= 1) {
        for (work.items) |index| {
            try parse_source(scan, &sources[index]);
        }
        return;
    }

    var pool_threads: [PARSE_THREADS_MAX]ParseThread = undefined;
    for (0..max_threads) |w| {
        pool_threads[w] = .{ .arena = .init(std.heap.smp_allocator) };
    }
    defer for (0..max_threads) |w| pool_threads[w].arena.deinit();

    var offset: usize = 0;
    while (offset < work.items.len) {
        if (scan.stopped()) return;
        const end = @min(offset + PARSE_BATCH_MAX, work.items.len);
        const batch = work.items[offset..end];
        offset = end;

        const thread_count = @min(max_threads, batch.len / 2);
        if (batch.len < PARSE_PARALLEL_MIN or thread_count <= 1) {
            for (batch) |index| {
                try parse_source(scan, &sources[index]);
            }
            continue;
        }

        var slots: [PARSE_BATCH_MAX]ParseSlot = @splat(.{});
        var shared: ParseShared = .{
            .scan = scan,
            .sources = sources,
            .batch = batch,
            .slots = slots[0..batch.len],
        };
        for (0..thread_count) |w| {
            pool_threads[w].shared = &shared;
            pool_threads[w].is_main = (w == 0);
        }

        var threads: [PARSE_THREADS_MAX]?std.Thread = @splat(null);
        for (1..thread_count) |w| {
            threads[w] = std.Thread.spawn(.{}, ParseThread.run, .{&pool_threads[w]}) catch null;
        }
        defer for (1..thread_count) |w| {
            if (threads[w]) |thread| thread.join();
        };

        ParseThread.run(&pool_threads[0]);
        for (1..thread_count) |w| {
            if (threads[w]) |thread| {
                thread.join();
                threads[w] = null;
            }
        }

        if (shared.oom.load(.acquire)) return error.OutOfMemory;

        for (batch, slots[0..batch.len]) |source_index, slot| {
            if (scan.stopped()) return;
            const source = &sources[source_index];
            if (source.parsed or !source.measured) continue;
            if (scan.parses >= scan.bounds.parses_max) {
                source.parse_skipped = true;
                continue;
            }
            if (!slot.ready) {
                try parse_source(scan, source);
                continue;
            }
            source.parsed = true;
            scan.parses += 1;
            source.defs = if (slot.defs) |defs| try clone_defs(scan.arena, defs) else null;
        }

        for (0..thread_count) |w| {
            _ = pool_threads[w].arena.reset(.{ .retain_with_limit = PARSE_SCRATCH_RETAIN_MAX });
        }
    }
}
const ParsePriority = enum { named_declaration, declaration, named_file, header, mention };
const SourceIndex = enum(u32) { _ };
const ParsePick = struct { index: SourceIndex, priority: ParsePriority = .mention };

fn parse_priority_less(_: void, left: ParsePick, right: ParsePick) bool {
    return @backingInt(left.priority) < @backingInt(right.priority);
}

fn name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

// These checks rank text, not syntax. The finder still decides if the file defines the name.
fn declaration_hint(data: []const u8, name: []const u8, language: line_finder.Language) bool {
    const keywords: []const []const u8 = switch (language) {
        .zig => &.{ "fn", "const", "var" },
        .go => &.{ "func", "type", "var", "const" },
        .python => &.{ "def", "class" },
        .rust => &.{ "fn", "struct", "enum", "trait", "type", "const", "static", "mod" },
        .javascript, .typescript => &.{
            "function", "class", "const", "let", "var", "interface", "type", "enum",
        },
        .lua, .shell => &.{"function"},
        .ruby => &.{ "def", "class", "module" },
        .c, .cpp => &.{
            "void",   "char", "short", "int",    "long",  "float", "double", "unsigned",
            "signed", "bool", "_Bool", "struct", "union", "enum",
        },
        .odin => &.{}, // A declaration starts with the name and then `::`.
        .markdown, .json, .yaml, .toml => return false,
    };
    const separators = if (language == .c or language == .cpp) " \t\r\n*&" else " \t\r\n";
    var next: usize = 0;
    while (std.mem.findPos(u8, data, next, name)) |start| {
        const end = start + name.len;
        next = end;
        if (start > 0 and name_byte(data[start - 1])) continue;
        if (end < data.len and name_byte(data[end])) continue;
        if (language == .odin) {
            const suffix = std.mem.trimStart(u8, data[end..], separators);
            if (std.mem.startsWith(u8, suffix, "::")) return true;
            continue;
        }
        const prefix = std.mem.trimEnd(u8, data[0..start], separators);
        var first = prefix.len;
        while (first > 0 and name_byte(prefix[first - 1])) first -= 1;
        for (keywords) |word| {
            if (std.mem.eql(u8, prefix[first..], word)) return true;
        }
    }
    return false;
}

fn parse_priority(source: *const Source, name: []const u8) ParsePriority {
    const filename = base_name(source.path);
    const extension = std.fs.path.extension(filename);
    const named = std.mem.eql(u8, filename[0 .. filename.len - extension.len], name);
    if (source.language) |language| {
        if (declaration_hint(source.data, name, language)) {
            return if (named) .named_declaration else .declaration;
        }
    }
    if (named) return .named_file;
    if (std.ascii.eqlIgnoreCase(extension, ".h") or std.ascii.eqlIgnoreCase(extension, ".hpp")) {
        return .header;
    }
    return .mention;
}

/// Fast literal byte pre-filter for named-symbol queries (`definition`, `references`,
/// `symbols` with a name filter). Returns false when `data` cannot contain a matching definition
/// so Tree-sitter parsing is skipped without exhausting `parses_max`.
fn literal_symbol_present(
    data: []const u8,
    names: []const []const u8,
    target_name: []const u8,
) bool {
    if (target_name.len > 0) {
        const key = name_key(target_name);
        if (key.len > 0 and std.mem.find(u8, data, key) == null) return false;
    }
    if (names.len > 0) {
        var present = false;
        for (names) |name| {
            const key = name_key(name);
            if (key.len == 0 or std.mem.find(u8, data, key) != null) {
                present = true;
                break;
            }
        }
        if (!present) return false;
    }
    return true;
}

// Fill the remaining budget by likelihood only when the literal candidates cannot all fit.
// The query still walks the original order for rows, coverage and retained targets.
fn parse_definition_first(
    scan: *Scan,
    q: Query,
    sources: []Source,
    scratch: Allocator,
) Allocator.Error!void {
    const named_op = switch (q.op) {
        .definition, .references, .symbols => true,
        .orient, .files, .body, .occurrences => false,
    };
    const requested = if (q.symbol.len > 0) q.symbol else q.target.name;
    if (!named_op or q.from.len > 0 or requested.len == 0) return;
    const remaining = scan.bounds.parses_max - scan.parses;
    if (remaining == 0 or sources.len <= remaining) return;
    const name = name_key(requested);
    if (name.len != requested.len) return;

    if (sources.len > std.math.maxInt(u32)) return;
    var picks: std.ArrayList(ParsePick) = .empty;
    defer picks.deinit(scratch);
    for (sources, 0..) |*source, index| {
        if (source.kind != .file or !source.measured or source.parsed) continue;
        if (q.path.len > 0 and !under(source.path, q.path)) continue;
        if (q.target.path.len > 0 and !std.mem.eql(u8, q.target.path, source.path)) continue;
        if (std.mem.find(u8, source.data, name) == null) continue;
        try picks.append(scratch, .{ .index = @fromBackingInt(@as(u32, @intCast(index))) });
    }
    if (picks.items.len <= remaining) return;

    var ranked = false;
    for (picks.items) |*pick| {
        pick.priority = parse_priority(&sources[@backingInt(pick.index)], name);
        ranked = ranked or pick.priority != .mention;
    }
    if (!ranked) return;
    std.mem.sort(ParsePick, picks.items, {}, parse_priority_less);
    const batch = try scratch.alloc(usize, remaining);
    defer scratch.free(batch);
    for (picks.items[0..remaining], batch) |pick, *slot| {
        slot.* = @backingInt(pick.index);
    }
    try parse_sources_batch(scan, sources, batch, scratch);
}

/// The part of folder `base` that holds `path`: base/<first part>, or base for a file in it.
fn part_of(arena: Allocator, base: []const u8, path: []const u8) Allocator.Error![]const u8 {
    var rest = path;
    if (!std.mem.eql(u8, base, ".")) {
        if (!(path.len > base.len and std.mem.startsWith(
            u8,
            path,
            base,
        ) and path[base.len] == '/')) return base;
        rest = path[base.len + 1 ..];
    }
    const cut = std.mem.findScalar(u8, rest, '/') orelse return base;
    return join(arena, base, rest[0..cut]);
}

/// The first part of a definition name: a heading's later words and a cut mark are not in the
/// source as written.
fn name_key(name: []const u8) []const u8 {
    var key = name;
    if (std.mem.findAny(u8, key, " \t")) |cut| key = key[0..cut];
    if (std.mem.endsWith(u8, key, "…")) key = key[0 .. key.len - "…".len];
    return key;
}

/// A line cut at a UTF-8 boundary, with a cut mark.
fn clip(arena: Allocator, line: []const u8, bytes_max: u32) Allocator.Error![]const u8 {
    if (line.len <= bytes_max) return line;
    var k: usize = bytes_max;
    while (k > 0 and (line[k] & 0xC0) == 0x80) k -= 1;
    return arena.print("{s}…", .{line[0..k]});
}

/// A test file by its path: name_test.ext, test_name.ext, name.test.ext, name.spec.ext, or a
/// file under a tests, test, testdata or __tests__ folder.
pub fn is_test(path: []const u8) bool {
    const base = base_name(path);
    if (std.mem.find(u8, base, "_test.") != null or std.mem.startsWith(
        u8,
        base,
        "test_",
    )) return true;
    if (std.mem.find(u8, base, ".test.") != null or std.mem.find(
        u8,
        base,
        ".spec.",
    ) != null) return true;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (it.peek() == null) break; // the base name
        for ([_][]const u8{ "tests", "test", "testdata", "__tests__" }) |dir| {
            if (std.mem.eql(u8, part, dir)) return true;
        }
    }
    return false;
}

fn names_test(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "test") != null or std.ascii.findIgnoreCase(
        text,
        "spec",
    ) != null;
}

/// An occurrences query shows hits in test files as per-file counts, unless its pattern or path
/// names a test, or no other file in its scope holds the pattern.
fn hide_tests(q: Query, sources: []const Source) bool {
    if (q.pattern.len == 0 or names_test(q.pattern) or names_test(q.path)) return false;
    for (sources) |source| {
        if (q.path.len > 0 and !under(source.path, q.path)) continue;
        if (source.data.len > 0 and !is_test(source.path) and std.mem.find(
            u8,
            source.data,
            q.pattern,
        ) != null) return true;
    }
    return false;
}

fn find_source(sources: []const Source, path: []const u8) ?usize {
    for (sources, 0..) |source, index| {
        if (std.mem.eql(u8, source.path, path)) return index;
    }
    return null;
}

fn find_result(previous: []const QueryResult, id: []const u8) ?*const QueryResult {
    for (previous) |*old| {
        if (std.mem.eql(u8, old.id, id)) return old;
    }
    return null;
}

fn target_allows(target: Target, path: []const u8, name: []const u8, first: u32) bool {
    if (target.path.len > 0 and !std.mem.eql(u8, target.path, path)) return false;
    if (target.name.len > 0 and !std.mem.eql(u8, target.name, name)) return false;
    if (target.first > 0 and target.first != first) return false;
    return true;
}

/// The lines `first`..`last` of `data` joined by "\n", cut after the line that passes
/// `bytes_max`; the last line kept.
fn excerpt(
    arena: Allocator,
    data: []const u8,
    first: u32,
    last: u32,
    bytes_max: u32,
) Allocator.Error!struct { text: []const u8, last: u32 } {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    var number: u32 = 0;
    var kept: u32 = first - 1;
    while (it.next()) |raw| {
        number += 1;
        if (number < first) continue;
        if (number > last or out.items.len > bytes_max) break;
        // Keep the final empty split line in the cited range when it fits.
        if (number > first) try out.append(arena, '\n');
        try out.appendSlice(arena, std.mem.trimEnd(u8, raw, "\r"));
        kept = number;
    }
    return .{ .text = out.items, .last = @max(kept, first) };
}

const Counts = std.array_hash_map.String(u32);

fn add_count(arena: Allocator, counts: *Counts, key: []const u8, n: u32) Allocator.Error!void {
    const slot = try counts.getOrPut(arena, key);
    if (!slot.found_existing) slot.value_ptr.* = 0;
    slot.value_ptr.* += n;
}

fn unsearched_more(_: void, a: Unsearched, b: Unsearched) bool {
    return a.files > b.files;
}

/// Runs one query over the sources; `previous` holds the results of the queries before it.
const OccurrenceLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    pattern: []const u8,
    number: u32 = 0,

    const Hit = struct { number: u32, text: []const u8 };

    fn init(data: []const u8, pattern: []const u8) OccurrenceLines {
        assert(data.len < std.math.maxInt(u32));
        return .{ .lines = std.mem.splitScalar(u8, data, '\n'), .pattern = pattern };
    }

    fn next(scan: *OccurrenceLines) ?Hit {
        while (scan.lines.next()) |raw| {
            scan.number += 1;
            // One CR ends the line; any earlier CR is line text.
            const line = std.mem.cutSuffix(u8, raw, "\r") orelse raw;
            if (std.mem.find(u8, line, scan.pattern) != null) {
                return .{ .number = scan.number, .text = line };
            }
        }
        return null;
    }
};

const OversizedScan = union(enum) {
    data: []const u8,
    limit,
    skip,
    stopped,
};

fn scan_oversized(
    scan: *Scan,
    scratch: Allocator,
    path: []const u8,
) Allocator.Error!OversizedScan {
    if (scan.stopped()) return .stopped;
    const bytes_max = @min(scan.scan_left, std.math.maxInt(u32) - 1);
    if (bytes_max == 0) return .limit;
    const read = try scan.tree.read(scratch, path, bytes_max);
    if (read.too_big) return .limit;
    if (read.missing) return .skip;
    scan.scan_left -= @intCast(read.data.len);
    const probe = read.data[0..@min(read.data.len, BINARY_PROBE_BYTES)];
    if (std.mem.findScalar(u8, probe, 0) != null) return .skip;
    if (try scan.generated.detect(scratch, path, read.data)) return .skip;
    return .{ .data = read.data };
}

fn run_query(
    scan: *Scan,
    q: Query,
    sources: []Source,
    previous: []const QueryResult,
    full: bool,
    scratch: Allocator,
) Allocator.Error!QueryResult {
    const arena = scan.arena;
    var r: QueryResult = .{ .id = q.id, .op = q.op, .partial = scan.non_source_partial };
    var names: std.ArrayList([]const u8) = .empty;
    var candidates: std.ArrayList(Symbol) = .empty;
    if (q.symbol.len > 0) try names.append(arena, q.symbol);
    var from_hits = false;
    var late = scan.expired();
    var parse_skipped = false;
    // A selected file with no definitions read (no finder, a parse bound, unmeasured).
    var unavailable = false;
    // The install hint of the first such file whose grammar is not installed.
    var gap: ?[]const u8 = null;
    if (q.from.len > 0) {
        const old = find_result(previous, q.from).?;
        r.partial = r.partial or old.partial;
        if (old.op == .occurrences) {
            // The hits' enclosing definitions are the targets.
            from_hits = true;
            const req_names: []const []const u8 = if (q.symbol.len > 0)
                &.{q.symbol}
            else
                &.{};
            {
                var parse_batch: std.ArrayList(usize) = .empty;
                defer parse_batch.deinit(scratch);
                for (old.groups.items) |g| for (g.ranges.items) |span| {
                    const index = find_source(sources, span.path) orelse continue;
                    if (q.target.path.len > 0 and
                        !std.mem.eql(u8, q.target.path, span.path)) continue;
                    if (!sources[index].measured or sources[index].parsed) continue;
                    if ((req_names.len > 0 or q.target.name.len > 0) and
                        !literal_symbol_present(sources[index].data, req_names, q.target.name))
                    {
                        continue;
                    }
                    try parse_batch.append(scratch, index);
                };
                try parse_sources_batch(scan, sources, parse_batch.items, scratch);
            }
            var seen: std.hash_map.String(void) = .empty;
            for (old.groups.items) |g| for (g.ranges.items) |span| {
                const index = find_source(sources, span.path) orelse continue;
                if (q.target.path.len > 0 and
                    !std.mem.eql(u8, q.target.path, span.path)) continue;
                if (sources[index].measured and (req_names.len > 0 or q.target.name.len > 0) and
                    !literal_symbol_present(sources[index].data, req_names, q.target.name))
                {
                    continue;
                }
                try parse_source(scan, &sources[index]);
                if (sources[index].parse_skipped) parse_skipped = true;
                const d = Finder.enclosing(
                    sources[index].defs orelse continue,
                    span.first,
                ) orelse continue;
                const first = d.first -| d.doc;
                const key = try arena.print("{s}:{s}:{d}", .{ span.path, d.name, first });
                if (seen.contains(key)) continue;
                try seen.put(arena, key, {});
                try candidates.append(
                    arena,
                    .{
                        .path = span.path,
                        .name = d.name,
                        .kind = d.kind,
                        .first = first,
                        .last = d.last,
                    },
                );
                try names.append(arena, d.name);
            };
        } else {
            for (old.groups.items) |g| for (g.symbols.items) |sym| {
                if (!target_allows(q.target, sym.path, sym.name, sym.first)) continue;
                try candidates.append(arena, sym);
                try names.append(arena, sym.name);
            };
        }
        if (candidates.items.len == 0) {
            r.status = .unresolved;
            r.coverage = .unresolved;
            late = late or scan.expired();
            if (parse_skipped or late) r.partial = true;
            if (r.partial) r.stop = .{
                .deadline = late,
                .parses = parse_skipped,
                .read_scope = scan.blocked,
                .other = !late and !parse_skipped and !scan.blocked,
            };
            return r;
        }
    }
    r.coverage = switch (q.op) {
        .orient => .metadata,
        .files => .files,
        .occurrences => .text,
        .body => if (full) .syntax else .body_compact,
        .symbols, .definition, .references => .syntax,
    };
    var pattern = q.pattern;
    if (q.op == .occurrences and pattern.len == 0) {
        if (names.items.len != 1) {
            r.status = .ambiguous;
            return r;
        }
        pattern = names.items[0];
    }
    var count: u32 = 0;
    var searched: u32 = 0;
    var size_skipped = false;
    var scan_limit = false;
    var hits: Counts = .empty;
    var unread: Counts = .empty;
    var file_arena: std.heap.ArenaAllocator = .init(scratch);
    defer file_arena.deinit();
    const tests = q.op == .occurrences and hide_tests(
        .{ .id = q.id, .op = q.op, .path = q.path, .pattern = pattern },
        sources,
    );
    try parse_definition_first(scan, q, sources, scratch);
    switch (q.op) {
        .symbols, .body, .references, .definition => if (!late and !scan.stopped()) {
            var parse_batch: std.ArrayList(usize) = .empty;
            defer parse_batch.deinit(scratch);
            for (sources, 0..) |*source, index| {
                if (q.path.len > 0 and !under(source.path, q.path)) continue;
                if (source.kind != .file or !source.measured or source.parsed) continue;
                if (q.from.len > 0) {
                    var selected = false;
                    for (candidates.items) |c| {
                        selected = selected or std.mem.eql(u8, c.path, source.path);
                    }
                    if (!selected) continue;
                }
                if (q.target.path.len > 0 and
                    !std.mem.eql(u8, q.target.path, source.path)) continue;
                if ((names.items.len > 0 or q.target.name.len > 0) and
                    !literal_symbol_present(source.data, names.items, q.target.name)) continue;
                try parse_batch.append(scratch, index);
            }
            try parse_sources_batch(scan, sources, parse_batch.items, scratch);
        },
        .orient, .files, .occurrences => {},
    }
    for (sources) |*source| {
        // The deadline prevents new work but does not discard loaded text or definitions.
        late = late or scan.expired();
        if (q.path.len > 0 and !under(source.path, q.path)) continue;
        const base = if (source.alone or std.mem.eql(
            u8,
            q.path,
            source.path,
        )) source.path else if (q.path.len > 0) q.path else source.root;
        if (source.source_limit and q.op != .files and q.op != .orient and q.op != .occurrences) {
            size_skipped = true;
            try add_count(arena, &unread, try part_of(arena, base, source.path), 1);
        }
        switch (q.op) {
            .orient, .files => {
                if (q.op == .files and source.kind != .file) continue;
                if (source.kind == .file) searched += 1;
                if (q.op == .files and q.pattern.len > 0 and std.mem.find(
                    u8,
                    source.path,
                    q.pattern,
                ) == null) continue;
                if (count >= q.offset and count - q.offset < q.limit) {
                    const g = try r.group(arena, source.path);
                    g.kind = source.kind;
                    g.language = try scan.language_of(source);
                    if (q.op == .orient and source.data.len > 0 and declaration(source.path)) {
                        const head = try excerpt(
                            arena,
                            source.data,
                            1,
                            HEAD_LINES_MAX,
                            EXCERPT_BYTES_MAX,
                        );
                        try g.ranges.append(
                            arena,
                            .{
                                .path = source.path,
                                .first = 1,
                                .last = head.last,
                                .text = head.text,
                            },
                        );
                    }
                }
                count += 1;
                continue;
            },
            .occurrences => {
                var data = source.data;
                var scanned = false;
                if (source.source_limit) {
                    if (late or scan.stopped()) {
                        late = true;
                        continue;
                    }
                    switch (try scan_oversized(scan, file_arena.allocator(), source.path)) {
                        .data => |bytes| {
                            data = bytes;
                            scanned = true;
                        },
                        .limit => {
                            scan_limit = true;
                            try add_count(
                                arena,
                                &unread,
                                try part_of(arena, base, source.path),
                                1,
                            );
                            continue;
                        },
                        .skip => continue,
                        .stopped => {
                            late = true;
                            continue;
                        },
                    }
                }
                defer if (scanned) {
                    _ = file_arena.reset(.retain_capacity);
                };
                if (data.len > 0) searched += 1;
                if (data.len == 0 or std.mem.find(u8, data, pattern) == null) continue;
                const hidden = tests and is_test(source.path);
                const before = count;
                var file_hits: u32 = 0;
                var lines: OccurrenceLines = .init(data, pattern);
                while (lines.next()) |hit| {
                    const line = hit.text;
                    const number = hit.number;
                    file_hits += 1;
                    if (hidden) continue;
                    if (count >= q.offset and count - q.offset < q.limit) {
                        const g = try r.group(arena, source.path);
                        g.language = try scan.language_of(source);
                        const clipped = if (full) line else try clip(arena, line, LINE_BYTES_MAX);
                        const text = if (scanned and clipped.ptr == line.ptr)
                            try arena.dupe(u8, clipped)
                        else
                            clipped;
                        try g.ranges.append(
                            arena,
                            .{ .path = source.path, .first = number, .last = number, .text = text },
                        );
                    }
                    count += 1;
                }
                if (hidden) {
                    if (file_hits > 0) try r.tests.append(
                        arena,
                        .{ .path = source.path, .hits = file_hits },
                    );
                    continue;
                }
                if (count > before) {
                    try r.rest.append(arena, .{ .path = source.path, .hits = count - before });
                    try add_count(
                        arena,
                        &hits,
                        try part_of(arena, base, source.path),
                        count - before,
                    );
                }
                continue;
            },
            .symbols, .body, .references, .definition => {},
        }
        if (source.kind != .file) continue;
        if (q.from.len > 0) {
            var selected = false;
            for (candidates.items) |c| selected = selected or std.mem.eql(u8, c.path, source.path);
            if (!selected) continue;
        }
        if (q.target.path.len > 0 and !std.mem.eql(u8, q.target.path, source.path)) {
            searched += 1;
            continue;
        }
        if (source.measured and (names.items.len > 0 or q.target.name.len > 0)) {
            // A definition matches by exact name, so a file without the name cannot match.
            if (!literal_symbol_present(source.data, names.items, q.target.name)) {
                searched += 1;
                continue;
            }
        }
        if (late and !source.parsed) continue;
        try parse_source(scan, source);
        if (!source.parsed and scan.expired()) {
            late = true;
            continue;
        }
        if (source.parse_skipped) parse_skipped = true;
        const defs = source.defs orelse {
            unavailable = true;
            r.partial = true;
            if (gap == null and source.kind == .file) {
                gap = scan.finder.missing_install(source.path);
            }
            continue;
        };
        searched += 1;
        for (defs) |d| {
            var matches = names.items.len == 0;
            for (names.items) |name| matches = matches or std.mem.eql(u8, d.name, name);
            if (!matches) continue;
            // A symbol's lines start at the comment that documents it.
            const first = d.first -| d.doc;
            if (q.from.len > 0) {
                matches = false;
                for (candidates.items) |c| matches = matches or (std.mem.eql(
                    u8,
                    c.path,
                    source.path,
                ) and std.mem.eql(u8, c.name, d.name) and c.first == first);
                if (!matches) continue;
            }
            if (!target_allows(q.target, source.path, d.name, first)) continue;
            const paged = count >= q.offset and count - q.offset < q.limit;
            if (q.op == .references or q.op == .definition or paged) {
                const g = try r.group(arena, source.path);
                g.language = try scan.language_of(source);
                try g.symbols.append(
                    arena,
                    .{
                        .path = source.path,
                        .name = d.name,
                        .kind = d.kind,
                        .first = first,
                        .last = d.last,
                    },
                );
                if (q.op == .body and full) {
                    const body = try excerpt(
                        arena,
                        source.data,
                        first,
                        d.last,
                        scan.bounds.packet_bytes_max,
                    );
                    try g.ranges.append(
                        arena,
                        .{
                            .path = source.path,
                            .name = d.name,
                            .first = first,
                            .last = body.last,
                            .text = body.text,
                        },
                    );
                    if (body.last != d.last) r.partial = true;
                }
            }
            try add_count(arena, &hits, try part_of(arena, base, source.path), 1);
            count += 1;
        }
    }
    var best: u32 = 0;
    var hit_it = hits.iterator();
    while (hit_it.next()) |entry| {
        const n = entry.value_ptr.*;
        if (n > best or (n == best and std.mem.order(u8, entry.key_ptr.*, r.focus) == .lt)) {
            r.focus = entry.key_ptr.*;
            best = n;
        }
    }
    var unread_it = unread.iterator();
    while (unread_it.next()) |entry| try r.unsearched.append(
        arena,
        .{ .path = entry.key_ptr.*, .files = entry.value_ptr.* },
    );
    std.mem.sort(Unsearched, r.unsearched.items, {}, unsearched_more);
    if (r.unsearched.items.len > UNSEARCHED_MAX) {
        var rest: Unsearched = .{ .path = "…", .files = 0 };
        for (r.unsearched.items[UNSEARCHED_MAX..]) |u| rest.files += u.files;
        r.unsearched.shrinkRetainingCapacity(UNSEARCHED_MAX);
        try r.unsearched.append(arena, rest);
    }
    if (count == 0) r.status = if (unavailable) .unavailable else .no_match;
    if (unavailable) r.coverage = .unavailable;
    if (gap) |hint| {
        r.coverage = .missing_grammar;
        r.detail = hint;
    }
    if (((q.op == .body and !from_hits) or q.op == .definition or q.op == .references) and
        count > 1)
    {
        r.status = .ambiguous;
        for (r.groups.items) |*g| g.ranges.clearRetainingCapacity();
    }
    r.more = count > q.offset + q.limit;
    if (r.more) r.next = q.offset + q.limit;
    if (q.op == .occurrences) {
        r.hits = count;
        r.hit_files = @intCast(r.rest.items.len);
    }
    if (r.tests.items.len > REST_MAX) {
        var more: Rest = .{ .path = "…", .hits = 0 };
        for (r.tests.items[REST_MAX..]) |f| more.hits += f.hits;
        r.tests.shrinkRetainingCapacity(REST_MAX);
        try r.tests.append(arena, more);
    }
    late = late or scan.expired();
    r.partial = r.partial or scan.non_source_partial or size_skipped or scan_limit or
        parse_skipped or late;
    if (r.partial) {
        r.incomplete = !unavailable;
        r.stop = .{
            .deadline = late,
            .entries = scan.entries_out,
            .source_size = size_skipped,
            .scan_bytes = scan_limit,
            .parses = parse_skipped,
            .read_scope = scan.blocked,
        };
        if (!r.stop.any()) r.stop.other = true;
    }
    r.searched = searched;
    if (q.op == .occurrences and count == 0 and std.mem.findAny(
        u8,
        q.pattern,
        "|\\[*+?^$",
    ) != null) r.note = .literal;
    if ((q.op == .references or q.op == .definition) and count == 1) {
        try ask_semantic(scan, q, &r, sources);
    }
    return r;
}

/// The semantic seam's answer for the one definition a definition or references query found:
/// its status and detail become the query's, and its rows are ranges of the definition's name.
fn ask_semantic(scan: *Scan, q: Query, r: *QueryResult, sources: []Source) Allocator.Error!void {
    const arena = scan.arena;
    const relation: Relation = switch (q.op) {
        .definition => .definition,
        .references => .references,
        .orient, .files, .symbols, .body, .occurrences => unreachable,
    };
    const seam = scan.semantic orelse {
        if (relation == .references) {
            r.status = .unavailable;
            r.coverage = .semantic_unavailable;
            r.incomplete = false;
        }
        return;
    };
    if (scan.semantic_calls >= SEMANTIC_FILES_MAX) {
        r.status = .budget_exhausted;
        r.partial = true;
        r.coverage = .semantic_spent;
        r.incomplete = false;
        return;
    }
    var seed: ?Symbol = null;
    for (r.groups.items) |g| for (g.symbols.items) |s| {
        seed = s;
    };
    const s = seed orelse return;
    scan.semantic_calls += 1;
    // The server is asked at the line of the name; a symbol's lines start at its doc comment.
    var line = s.first;
    // The seed symbol came from these sources.
    const source = sources[find_source(sources, s.path) orelse unreachable];
    for (source.defs orelse &.{}) |d| {
        if (std.mem.eql(u8, d.name, s.name) and d.first -| d.doc == s.first) line = d.first;
    }
    const answer = try seam.relations(seam.context, arena, .{
        .relation = relation,
        .root = if (source.alone) std.fs.path.dirname(source.root) orelse "." else source.root,
        .path = s.path,
        .line = line,
        .name = s.name,
        .offset = q.offset,
        .limit = q.limit,
        .cancelled = scan.cancelled(),
        .deadline_ns = scan.left_ns(),
    });
    r.status = answer.status;
    r.coverage = .detail;
    r.detail = answer.detail;
    r.incomplete = false;
    var count: u32 = 0;
    for (answer.rows) |row| {
        if (find_source(sources, row.path) == null) {
            r.partial = true;
            continue;
        }
        if (count < q.limit) {
            const g = try r.group(arena, row.path);
            try g.ranges.append(
                arena,
                .{ .path = row.path, .name = s.name, .first = row.first, .last = row.last },
            );
        }
        count += 1;
    }
    r.more = answer.more;
    r.next = answer.next;
    const answered = answer.status == .confirmed or answer.status == .empty;
    r.partial = r.partial or answer.partial or !answered;
}

fn digits(n: u32) u32 {
    var d: u32 = 1;
    var x = n;
    while (x >= 10) : (x /= 10) d += 1;
    return d;
}

const Cost = struct {
    json: usize,
    text: usize,

    fn add(a: Cost, b: Cost) Cost {
        return .{ .json = a.json + b.json, .text = a.text + b.text };
    }

    fn sub(a: Cost, b: Cost) Cost {
        return .{ .json = a.json - b.json, .text = a.text - b.text };
    }

    fn excess(used: Cost, limit: Cost) usize {
        return @max(used.json -| limit.json, used.text -| limit.text);
    }
};

/// The rendered bytes are an estimate. The JSON bytes include the encoded path and fields.
fn symbol_cost(scratch: Allocator, checkout: []const u8, s: Symbol) Allocator.Error!Cost {
    return .{
        .json = try packet_module.fit_item_bytes(scratch, checkout, .{ .symbol = s }),
        .text = @tagName(s.kind).len + s.name.len + 60,
    };
}

fn range_cost(scratch: Allocator, checkout: []const u8, r: Range) Allocator.Error!Cost {
    const wire = try packet_module.fit_item_bytes(scratch, checkout, .{ .range = r });
    const text = std.mem.trimEnd(u8, r.text, "\n");
    // A hit row's enclosing name is added after fitting: reserve its capped size.
    if (r.first == r.last and r.name.len == 0 and std.mem.findScalar(u8, text, '\n') == null) {
        return .{ .json = wire + DEF_BYTES_MAX + 10, .text = r.text.len + DEF_BYTES_MAX + 22 };
    }
    const lines = std.mem.count(u8, text, "\n") + 1;
    return .{
        .json = wire,
        .text = r.text.len + r.name.len + 30 + lines * (digits(r.last) + 10),
    };
}

/// The bytes of `focus` as an absolute path: the reference keeps scan paths absolute and
/// charges the focus before it is shown relative.
fn focus_bytes(focus: []const u8, checkout: []const u8) usize {
    if (focus.len == 0 or checkout.len == 0 or std.fs.path.isAbsolute(focus)) return focus.len;
    const base = std.mem.trimEnd(u8, checkout, "/");
    if (std.mem.eql(u8, focus, ".")) return base.len;
    return base.len + 1 + focus.len;
}

fn header_cost(r: *const QueryResult, checkout: []const u8) u32 {
    var used: usize = r.id.len + @tagName(r.status).len + 120;
    for (r.rest.items[0..@min(r.rest.items.len, REST_MAX)]) |f| used += f.path.len + 8;
    for (r.unsearched.items) |u| used += u.path.len + 16;
    for (r.tests.items) |f| used += f.path.len + 8;
    used += focus_bytes(r.focus, checkout) + r.id.len + 200; // the stop line's runnable call
    return @intCast(used);
}

fn fit_header(
    scratch: Allocator,
    result: *const QueryResult,
    checkout: []const u8,
) Allocator.Error!Cost {
    var header = result.*;
    header.groups = .empty;
    header.rest = .empty;
    var encoded = try packet_module.fit_item_bytes(scratch, checkout, .{ .query = header });
    // The wire header keeps tests and unread roots; reserve bounded tail counts as well.
    for (result.rest.items[0..@min(result.rest.items.len, REST_MAX)]) |row| {
        encoded += try packet_module.fit_item_bytes(scratch, checkout, .{ .rest = row });
    }
    for (result.unsearched.items) |row| {
        encoded += try packet_module.fit_item_bytes(scratch, checkout, .{ .unsearched = row });
    }
    return .{ .json = encoded, .text = header_cost(result, checkout) };
}

const BODY_CUTS_MAX: u32 = 64;

/// Keeps the leading rows that fit in `share` and pages the rest; the first row may use all of
/// `room`, so work done returns rows when one fits. A row is a file for orient and files, a
/// symbol for symbols and a line for occurrences; other ops fit whole or not at all. Returns the
/// bytes used.
fn fit(
    arena: Allocator,
    scratch: Allocator,
    r: *QueryResult,
    offset: u32,
    share: Cost,
    room: Cost,
    checkout: []const u8,
) Allocator.Error!Cost {
    var used = try fit_header(scratch, r, checkout);
    const op = r.op;
    const by_rows = op == .symbols or op == .occurrences;
    const paged = by_rows or op == .orient or op == .files;
    var cut = false;
    var kept: u32 = 0;
    var out: std.ArrayList(Group) = .empty;
    groups: for (r.groups.items) |listed| {
        var g = listed;
        const shell_cost: Cost = .{
            .json = try packet_module.fit_item_bytes(scratch, checkout, .{
                .group = .{ .group = g, .op = op },
            }),
            .text = g.path.len + 6,
        };
        if (!by_rows) {
            var cost = shell_cost;
            for (g.symbols.items) |s| cost = cost.add(try symbol_cost(scratch, checkout, s));
            for (g.ranges.items) |span| cost = cost.add(try range_cost(scratch, checkout, span));
            const limit = if (kept > 0) share else room;
            if (op == .body) {
                // Several bodies in one file: the last ones past the bound go with their symbols.
                while (g.ranges.items.len > 1 and used.add(cost).excess(limit) > 0) {
                    const span = g.ranges.pop().?;
                    cost = cost.sub(try range_cost(scratch, checkout, span));
                    var kept_symbols: std.ArrayList(Symbol) = .empty;
                    for (g.symbols.items) |s| {
                        if (std.mem.eql(u8, s.path, span.path) and s.first == span.first) {
                            cost = cost.sub(try symbol_cost(scratch, checkout, s));
                            continue;
                        }
                        try kept_symbols.append(arena, s);
                    }
                    g.symbols = kept_symbols;
                    r.partial = true;
                    r.note = .bodies_omitted;
                }
                // A body over the room is cut at a line end, not dropped.
                var round: u32 = 0;
                while (g.ranges.items.len > 0 and round < BODY_CUTS_MAX) : (round += 1) {
                    const span = &g.ranges.items[g.ranges.items.len - 1];
                    const over = used.add(cost).excess(room);
                    if (over == 0) break;
                    if (span.text.len <= over + 64) break;
                    const keep = span.text.len - over - 64;
                    const end = std.mem.findScalarLast(u8, span.text[0..keep], '\n') orelse break;
                    if (end == 0) break;
                    const old = try range_cost(scratch, checkout, span.*);
                    span.text = span.text[0..end];
                    span.last = span.first + @as(u32, @intCast(std.mem.count(u8, span.text, "\n")));
                    cost = cost.sub(old).add(try range_cost(scratch, checkout, span.*));
                    r.partial = true;
                }
                if (kept > 0 and used.add(cost).excess(share) > 0) {
                    r.partial = true;
                    r.note = .bodies_omitted;
                    break :groups;
                }
            }
            if (paged and used.add(cost).excess(limit) > 0) {
                cut = true;
                break :groups;
            }
            used = used.add(cost);
            kept += 1;
            try out.append(arena, g);
            continue;
        }
        const rows = if (op == .symbols) g.symbols.items.len else g.ranges.items.len;
        for (0..rows) |index| {
            var cost = if (op == .symbols)
                try symbol_cost(scratch, checkout, g.symbols.items[index])
            else
                try range_cost(scratch, checkout, g.ranges.items[index]);
            if (index == 0) cost = cost.add(shell_cost);
            if (used.add(cost).excess(if (kept > 0) share else room) > 0) {
                cut = true;
                break :groups;
            }
            if (index == 0) try out.append(
                arena,
                .{ .path = g.path, .kind = g.kind, .language = g.language },
            );
            const last = &out.items[out.items.len - 1];
            if (op == .symbols) {
                try last.symbols.append(arena, g.symbols.items[index]);
            } else {
                try last.ranges.append(arena, g.ranges.items[index]);
            }
            used = used.add(cost);
            kept += 1;
        }
    }
    if (cut and kept > 0) {
        r.groups = out;
        r.more = true;
        r.next = offset + kept;
        return used;
    }
    if (cut or used.excess(room) > 0) {
        r.groups = .empty;
        r.status = .budget_exhausted;
        r.partial = true;
        r.more = false;
        r.stop = .{ .output = true };
        return .{ .json = 0, .text = r.id.len + 120 };
    }
    r.groups = out;
    return used;
}

/// Turns the per-file hit counts of occurrences into the hits past the shown page, capped.
fn rest_past(arena: Allocator, r: *QueryResult, offset: u32) Allocator.Error!void {
    var shown: u32 = 0;
    for (r.groups.items) |g| shown += @intCast(g.ranges.items.len);
    const end = offset + shown;
    var rest: std.ArrayList(Rest) = .empty;
    var start: u32 = 0;
    for (r.rest.items) |f| {
        const before = end -| start;
        if (f.hits > before and rest.items.len < REST_MAX) try rest.append(
            arena,
            .{ .path = f.path, .hits = f.hits - before },
        );
        start += f.hits;
    }
    r.rest = rest;
}

/// The innermost definition of a literal hit. The documentation belongs to the declaration
/// below it, but does not change the declaration line used by the other queries.
fn occurrence_enclosing(defs: []const Def, line: u32) ?Def {
    var found: ?Def = null;
    for (defs) |d| {
        const first = d.first -| d.doc;
        if (line < first or d.last < line) continue;
        if (found) |previous| {
            if (first < previous.first -| previous.doc or d.last > previous.last) continue;
        }
        found = d;
    }
    return found;
}

/// The enclosing definition of each shown hit line, after every query ran, within the shared
/// parse bound: a row past the bound has no name.
fn name_hits(
    scan: *Scan,
    packet: *Packet,
    sources: []Source,
    scratch: Allocator,
) Allocator.Error!void {
    {
        var parse_batch: std.ArrayList(usize) = .empty;
        defer parse_batch.deinit(scratch);
        for (packet.queries.items) |*result| {
            if (result.op != .occurrences and result.op != .references) continue;
            for (result.groups.items) |*g| {
                const index = find_source(sources, g.path) orelse continue;
                if (!sources[index].measured or sources[index].parsed) continue;
                try parse_batch.append(scratch, index);
            }
        }
        try parse_sources_batch(scan, sources, parse_batch.items, scratch);
    }
    for (packet.queries.items) |*result| {
        if (result.op != .occurrences and result.op != .references) continue;
        for (result.groups.items) |*g| {
            const index = find_source(sources, g.path) orelse continue;
            try parse_source(scan, &sources[index]);
            const defs = sources[index].defs orelse continue;
            for (g.ranges.items) |*span| {
                const d = (if (result.op == .occurrences)
                    occurrence_enclosing(defs, span.first)
                else
                    Finder.enclosing(defs, span.first)) orelse continue;
                span.def = try clip(scan.arena, d.name, DEF_BYTES_MAX - "…".len);
            }
        }
    }
}

pub const Outcome = union(enum) {
    packet: Result,
    failure: []const u8,
};

pub const Result = struct {
    packet: Packet,
    /// Source bytes measured in this call. They stay in the request arena, not in the store.
    sources: []const Source = &.{},
    /// The tree the query read; a cited file it did not read is hashed through it at store
    /// time. Valid only during the call that made the result.
    tree: ?Tree = null,
    file_bytes_max: u32 = 0,

    pub fn source_version(result: *const Result, path: []const u8) ?u64 {
        const index = find_source(result.sources, path) orelse return null;
        const source = &result.sources[index];
        if (!source.measured) return null;
        return std.hash.Fnv1a_64.hash(source.data);
    }

    /// The hash of a cited file the query did not read, read now: 0 when it is unreadable or
    /// too big, so recall reports it as changed.
    fn version_now(result: *const Result, arena: Allocator, path: []const u8) Allocator.Error!u64 {
        const tree = result.tree orelse return 0;
        const read = try tree.read(arena, path, result.file_bytes_max);
        if (read.too_big or read.missing) return 0;
        return std.hash.Fnv1a_64.hash(read.data);
    }

    /// Collect only the selected queries, after an investigation drops its dependencies.
    /// If any citation cannot be kept, keep no recall id rather than skip the access check.
    pub fn citations(result: *const Result, arena: Allocator) Allocator.Error!?Citations {
        var cited: Citations = .{};
        for (result.packet.queries.items) |item| for (item.groups.items) |group| {
            if (!try cited.add(arena, result, group.path, group.kind == .file)) return null;
            for (group.symbols.items) |symbol| {
                if (!try cited.add(arena, result, symbol.path, true)) return null;
            }
            for (group.ranges.items) |span| {
                if (!try cited.add(arena, result, span.path, true)) return null;
            }
        };
        for (result.packet.queries.items) |item| {
            if (item.stop.any()) {
                if (!try cited.add_summary(arena, result, item.focus)) return null;
                for (item.unsearched.items) |entry| {
                    if (!try cited.add_summary(arena, result, entry.path)) return null;
                }
            }
            for (item.rest.items) |entry| {
                if (!try cited.add_summary(arena, result, entry.path)) return null;
            }
            for (item.tests.items) |entry| {
                if (!try cited.add_summary(arena, result, entry.path)) return null;
            }
        }
        return cited;
    }
};

pub const Citations = struct {
    paths: std.ArrayList(Store.File) = .empty,
    files_cut: bool = false,
    seen: std.hash_map.String(void) = .empty,
    tracked: u32 = 0,
    access_only: u32 = 0,

    fn add(
        cited: *Citations,
        arena: Allocator,
        result: *const Result,
        path: []const u8,
        hash_file: bool,
    ) Allocator.Error!bool {
        if (path.len == 0 or cited.seen.contains(path)) return true;
        if (path.len > Store.LABEL_BYTES_MAX) return false;
        const tracked = hash_file and cited.tracked < Store.FILES_MAX;
        var version: ?u64 = null;
        if (tracked) {
            version = result.source_version(path) orelse try result.version_now(arena, path);
            cited.tracked += 1;
        } else {
            if (cited.access_only == Store.ACCESS_PATHS_MAX) return false;
            cited.access_only += 1;
            if (hash_file) cited.files_cut = true;
        }
        try cited.seen.put(arena, path, {});
        try cited.paths.append(arena, .{ .path = path, .version = version });
        return true;
    }

    fn add_summary(
        cited: *Citations,
        arena: Allocator,
        result: *const Result,
        path: []const u8,
    ) Allocator.Error!bool {
        if (std.mem.eql(u8, path, "…")) return true;
        return cited.add(arena, result, path, false);
    }
};

/// Runs a parsed request over `tree`, reading definitions through `finder` and references
/// through `semantic` when given.
pub fn run(
    arena: Allocator,
    io: std.Io,
    tree: Tree,
    finder: Finder,
    request: Request,
    bounds: Bounds,
    semantic: ?Semantic,
) Allocator.Error!Outcome {
    assert(request.roots.len > 0 and request.roots.len <= ROOTS_MAX);
    assert(request.queries.len > 0 and request.queries.len <= QUERIES_MAX);
    var scan: Scan = .{
        .io = io,
        .started = .now(io, .awake),
        .arena = arena,
        .tree = tree,
        .finder = finder,
        .bounds = bounds,
        .semantic = semantic,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
        .scan_left = bounds.scan_bytes_max,
    };
    // A root that is not an existing file or folder stops the request before any scan.
    for (request.roots) |root| {
        if ((try tree.denied(arena, root)).len != 0) continue;
        if (tree.kind(root) == null) return .{
            .failure = try missing_hint.message(arena, tree, root, ""),
        };
    }
    // When every independent query names a path, unrelated parts of the roots are not walked.
    var scan_roots = request.roots;
    var targeted: std.ArrayList([]const u8) = .empty;
    var all_targeted = true;
    for (request.queries) |q| {
        if (q.op == .references or q.op == .occurrences) {
            all_targeted = false;
            break;
        }
        if (q.from.len > 0) continue;
        if (q.path.len == 0) {
            all_targeted = false;
            break;
        }
        var duplicate = false;
        for (targeted.items) |path| duplicate = duplicate or std.mem.eql(u8, path, q.path);
        if (!duplicate) try targeted.append(arena, q.path);
    }
    if (all_targeted and targeted.items.len > 0) scan_roots = targeted.items;
    const sources = try collect(&scan, scan_roots, request.queries);
    return .{ .packet = try run_queries(&scan, request, sources) };
}

pub fn run_expansion(
    arena: Allocator,
    io: std.Io,
    tree: Tree,
    finder: Finder,
    request: Request,
    bounds: Bounds,
    semantic: ?Semantic,
    targets: []const Store.Target,
    operation: Op,
) Allocator.Error!Outcome {
    assert(targets.len == request.queries.len);
    var scan: Scan = .{
        .io = io,
        .started = .now(io, .awake),
        .arena = arena,
        .tree = tree,
        .finder = finder,
        .bounds = bounds,
        .semantic = semantic,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
        .scan_left = bounds.scan_bytes_max,
    };
    var exact: [QUERIES_MAX][]const u8 = undefined;
    for (targets, 0..) |target, index| exact[index] = target.path;
    var sources = try collect(&scan, exact[0..targets.len], request.queries);
    for (targets) |target| {
        const source = find_source(sources, target.path) orelse return .{
            .failure = "retained target unavailable; rerun scout discovery",
        };
        if (!sources[source].measured) return .{
            .failure = "retained target unavailable; rerun scout discovery",
        };
        if (std.hash.Fnv1a_64.hash(sources[source].data) != target.version) return .{
            .failure = "retained target is stale; rerun scout discovery",
        };
    }
    if (operation == .body) return .{ .packet = try run_queries(&scan, request, sources) };
    var queries: [QUERIES_MAX]Query = undefined;
    @memcpy(queries[0..request.queries.len], request.queries);
    for (queries[0..request.queries.len]) |*spec| {
        spec.op = operation;
        if (operation == .occurrences) {
            spec.pattern = spec.symbol;
            spec.path = "";
        }
    }
    var search = request;
    search.queries = queries[0..request.queries.len];
    sources = try collect(&scan, search.roots, search.queries);
    return .{ .packet = try run_queries(&scan, search, sources) };
}

fn run_queries(scan: *Scan, request: Request, sources: []Source) Allocator.Error!Result {
    const arena = scan.arena;
    var packet: Packet = .{};
    const full = request.view == .full;
    const half = scan.bounds.packet_bytes_max / 2;
    const json_half = @as(usize, half) * if (request.json) @as(usize, 1) else 4;
    var json_used = packet_module.empty_packet_bytes();
    var text_used: usize = 0;
    var temporary: std.heap.ArenaAllocator = .init(arena);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    for (request.queries, 0..) |q, index| {
        var result = try run_query(scan, q, sources, packet.queries.items, full, scratch);
        // Leave the other half for the collection and retained targets. Unused share flows on.
        const room: Cost = .{
            .json = json_half -| json_used,
            .text = if (request.json) std.math.maxInt(u32) / 4 else half -| text_used,
        };
        const left = request.queries.len - index;
        const share: Cost = .{ .json = room.json / left, .text = room.text / left };
        const used = try fit(arena, scratch, &result, q.offset, share, room, scan.tree.checkout);
        text_used += used.text;
        if (q.op == .occurrences) try rest_past(arena, &result, q.offset);
        try packet.queries.append(arena, result);
        packet.partial = packet.partial or result.partial;
        if (left > 1) {
            const encoded = try packet_module.fit_item_bytes(
                scratch,
                scan.tree.checkout,
                .{ .query = result },
            );
            // The first query in the packet has no comma before it.
            json_used += encoded - @intFromBool(index == 0);
        }
        _ = temporary.reset(.retain_capacity);
    }
    try name_hits(scan, &packet, sources, scratch);
    packet.partial = packet.partial or scan.non_source_partial;
    packet.usage = .{
        .harness_io_bytes = (scan.bounds.source_bytes_max - scan.source_left) +|
            (scan.bounds.scan_bytes_max - scan.scan_left),
        .metadata_entries = scan.bounds.entries_max - scan.entries_left,
        .semantic_calls = scan.semantic_calls,
    };
    return .{
        .packet = packet,
        .sources = sources,
        .tree = scan.tree,
        .file_bytes_max = scan.bounds.file_limit(true),
    };
}

test "scout query: the header cost counts the status and the focus as an absolute path" {
    // The rendered bytes the reference reserves: id, status and 120, then the focus as the scan
    // holds it (an absolute path), the id and 200 for the stop line's call.
    var result: QueryResult = .{ .id = "c", .op = .body, .focus = "src/agent" };
    try std.testing.expectEqual(1 + 2 + 120 + 17 + 1 + 200, header_cost(&result, "/w/repo"));
    result.focus = ".";
    result.status = .ambiguous;
    try std.testing.expectEqual(1 + 9 + 120 + 7 + 1 + 200, header_cost(&result, "/w/repo"));
    result.focus = "/lib/x";
    try std.testing.expectEqual(1 + 9 + 120 + 6 + 1 + 200, header_cost(&result, "/w/repo"));
    result.focus = "";
    try std.testing.expectEqual(1 + 9 + 120 + 1 + 200, header_cost(&result, "/w/repo"));
}
fn parse_count_run(arena: Allocator, tree: Tree, finder: Finder, args: []const u8) !struct {
    queries: []const QueryResult,
    parses: u32,
    scan_partial: bool,
} {
    const parsed_json = try std.json.parseFromSliceLeaky(JsonValue, arena, args, .{});
    const request = switch (try parse(arena, parsed_json)) {
        .request => |request| request,
        .failure => |reason| {
            std.debug.print("Scout refused the fixture: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
    };
    const bounds: Bounds = .{};
    var scan: Scan = .{
        .io = std.testing.io,
        .arena = arena,
        .tree = tree,
        .finder = finder,
        .bounds = bounds,
        .semantic = null,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
    };
    const sources = try collect(&scan, &.{"src"}, request.queries);
    var results: std.ArrayList(QueryResult) = .empty;
    for (request.queries) |q| {
        const result = try run_query(&scan, q, sources, results.items, true, arena);
        try results.append(arena, result);
    }
    return .{ .queries = results.items, .parses = scan.parses, .scan_partial = scan.partial };
}

fn parse_count_hits(result: QueryResult) usize {
    var count: usize = 0;
    for (result.groups.items) |group| count += if (result.op == .occurrences)
        group.ranges.items.len
    else
        group.symbols.items.len;
    return count;
}

// reference: src/harness/scout_query_parse_test.odin:31
test "scout reference: only needed sources are parsed" {
    const testing = std.testing;
    const bounds: Bounds = .{};
    const fixture_files_max = bounds.parses_max + 2;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, "src", .default_dir);
    for (0..fixture_files_max) |i| try temp.dir.writeFile(testing.io, .{
        .sub_path = try arena.print("src/file_{d:0>3}.odin", .{i}),
        .data = try arena.print(
            "package fixture\n// shared_marker\nfunction_{d:0>3} :: proc() {{}}\n",
            .{i},
        ),
    });
    const last = try arena.print("function_{d:0>3}", .{fixture_files_max - 1});
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = temp.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer finder.deinit();
    const tree = disk.tree();
    const occ = try parse_count_run(
        arena,
        tree,
        finder.finder(),
        "{\"path\":\"src\",\"queries\":[" ++
            "{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"shared_marker\",\"limit\":128}]}",
    );
    try testing.expectEqual(1, occ.queries.len);
    try testing.expectEqual(0, occ.parses);
    try testing.expect(!occ.scan_partial and !occ.queries[0].partial);
    try testing.expectEqual(packet_module.Status.ok, occ.queries[0].status);
    try testing.expectEqual(fixture_files_max, parse_count_hits(occ.queries[0]));
    const named = try parse_count_run(arena, tree, finder.finder(), try arena.print(
        "{{\"path\":\"src\",\"queries\":[{{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"{s}\"}}," ++
            "{{\"id\":\"b\",\"op\":\"body\",\"from\":\"s\"}}," ++
            "{{\"id\":\"u\",\"op\":\"occurrences\",\"from\":\"s\"}}]}}",
        .{last},
    ));
    try testing.expectEqual(3, named.queries.len);
    try testing.expectEqual(1, named.parses);
    for (named.queries) |result| {
        try testing.expectEqual(packet_module.Status.ok, result.status);
        try testing.expect(!result.partial);
        try testing.expectEqual(1, parse_count_hits(result));
    }
    const body_groups = named.queries[1].groups.items;
    if (body_groups.len == 1 and body_groups[0].ranges.items.len == 1) {
        try testing.expect(std.mem.find(u8, body_groups[0].ranges.items[0].text, last) != null);
    }
    const list = try parse_count_run(arena, tree, finder.finder(), "{\"path\":\"src\",\"queries" ++
        "\":[{\"id\":\"l\",\"op\":\"symbols\"}]}");
    try testing.expectEqual(1, list.queries.len);
    try testing.expectEqual(bounds.parses_max, list.parses);
    try testing.expect(list.queries[0].partial and !list.scan_partial);

    var scout: @import("tool.zig").Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = finder.finder(),
        .store = null,
        .session = "",
    };
    const mixed = try scout.call(arena, try arena.print(
        "{{\"json\":true,\"path\":\"src\",\"queries\":[" ++
            "{{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"shared_marker\",\"limit\":4}}," ++
            "{{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"{s}\"}}," ++
            "{{\"id\":\"l\",\"op\":\"symbols\",\"limit\":1}}]}}",
        .{last},
    ), false);
    const Mixed = struct {
        partial: bool,
        queries: []const struct { status: []const u8, partial: bool },
    };
    const packet = try std.json.parseFromSliceLeaky(Mixed, arena, mixed.text, .{
        .ignore_unknown_fields = true,
    });
    try testing.expectEqual(3, packet.queries.len);
    try testing.expect(!packet.queries[0].partial and !packet.queries[1].partial);
    try testing.expectEqualStrings("ok", packet.queries[1].status);
    try testing.expect(packet.queries[2].partial and packet.partial);
}
const ScoutReferenceScan = struct {
    const Root = struct { path: []const u8 };

    fn start(arena: Allocator, tree: Tree, finder: Finder, left: u32) Scan {
        const bounds: Bounds = .{};
        return .{
            .io = std.testing.io,
            .arena = arena,
            .tree = tree,
            .finder = finder,
            .bounds = bounds,
            .entries_left = bounds.entries_max,
            .source_left = left,
        };
    }

    fn inside(context: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const scope: *const Root = @ptrCast(@alignCast(context));
        return if (tree_module.relative(scope.path, path) != null) "" else "denied";
    }

    fn private_child(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
        if (std.mem.find(u8, path, "secret") != null) return "private child detail";
        if (std.mem.endsWith(u8, path, "/vendor")) return "private child detail";
        if (std.mem.endsWith(u8, path, "/ignored")) return "private child detail";
        return "";
    }
};

// reference: src/harness/scout_scan_io_test.odin:28
test "scout reference: deny child metadata regardless of the source budget" {
    const testing = std.testing;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bounds: Bounds = .{};
    const oversized = try arena.alloc(u8, bounds.file_bytes_max + 1);
    @memset(oversized, 'x');
    try tmp.dir.createDirPath(io, "vendor");
    try tmp.dir.createDirPath(io, "ignored");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.py", .data = oversized });
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor/secret.py", .data = "secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored/secret.py", .data = "secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored/\n" });
    var disk: tree_module.DiskTree = .{ .io = io, .root = tmp.dir };
    var tree = disk.tree();
    tree.checkout = try tmp.dir.realPathFileAlloc(io, ".", arena);
    tree.read_scope = .{ .context = &disk, .check = ScoutReferenceScan.private_child };
    var finder: line_finder.LineFinder = .{};
    for ([_]u32{ 0, bounds.source_bytes_max }) |left| {
        var scan = ScoutReferenceScan.start(arena, tree, finder.finder(), left);
        const nodes = try walk(&scan, ".");
        try testing.expect(scan.partial);
        try testing.expect(scan.blocked);
        // The only node is the scan root: there are no file or directory children.
        try testing.expectEqual(1, nodes.len);
        for (nodes) |node| {
            try testing.expect(std.mem.find(u8, node.path, "secret") == null);
            try testing.expect(std.mem.find(u8, node.path, "vendor") == null);
            try testing.expect(std.mem.find(u8, node.path, "ignored") == null);
        }
    }
    // The pinned fixture invokes the inventory scan, not the public orientation router.
    const request = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"json\":true}",
        .{},
    );
    const opts = switch (try @import("inventory_controls.zig").parse(arena, request)) {
        .ready => |opts| opts,
        .failure => return error.InvalidScoutFixture,
    };
    const ctx: @import("followup.zig").Context = .{
        .io = io,
        .tree = tree,
        .finder = finder.finder(),
        .bounds = bounds,
        .semantic = null,
        .store = null,
        .session = "s_reference",
        .library_roots = &.{},
    };
    const page = try reference_inventory(arena, &ctx, opts);
    errdefer std.debug.print("Scout page:\n{s}\n", .{page.text});
    try testing.expect(page.scan_partial);
    try testing.expect(std.mem.find(u8, page.text, "private child detail") == null);
    try testing.expect(std.mem.find(u8, page.text, "secret.py") == null);
}

// reference: src/harness/scout_scan_io_test.odin:93
test "scout reference: share source bytes with ignore files and resolve a linked worktree" {
    const testing = std.testing;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/info");
    const files = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = ".git/HEAD", .data = "ref: refs/heads/main\n" },
        .{ .path = ".git/info/exclude", .data = "excluded.py\n" },
        .{ .path = ".gitignore", .data = "hidden.py\n" },
        .{ .path = ".ignore", .data = "other.py\n" },
        .{ .path = ".rgignore", .data = "rg.py\n" },
        .{ .path = "hidden.py", .data = "pass\n" },
        .{ .path = "excluded.py", .data = "pass\n" },
        .{ .path = "other.py", .data = "pass\n" },
        .{ .path = "rg.py", .data = "pass\n" },
        .{ .path = "visible.py", .data = "def visible(): pass\n" },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file.path, .data = file.data });
    var disk: tree_module.DiskTree = .{ .io = io, .root = tmp.dir };
    var tree = disk.tree();
    var root: ScoutReferenceScan.Root = .{
        .path = try tmp.dir.realPathFileAlloc(io, ".", arena),
    };
    tree.checkout = root.path;
    tree.read_scope = .{ .context = &root, .check = ScoutReferenceScan.inside };
    var finder: line_finder.LineFinder = .{};
    const bounds: Bounds = .{};
    var ctx: @import("followup.zig").Context = .{
        .io = io,
        .tree = tree,
        .finder = finder.finder(),
        .bounds = bounds,
        .semantic = null,
        .store = null,
        .session = "s_reference",
        .library_roots = &.{},
    };
    const full = try reference_inventory(arena, &ctx, .{});
    try testing.expectEqual(1, full.counts.files);
    const want = "excluded.py\n".len + "hidden.py\n".len + "other.py\n".len + "rg.py\n".len +
        "def visible(): pass\n".len;
    try testing.expectEqual(want, full.retrieval.io_bytes);

    ctx.bounds.source_bytes_max = want - 1;
    const short = try reference_inventory(arena, &ctx, .{});
    try testing.expect(short.retrieval.io_bytes <= want - 1);
    try testing.expectEqual(0, short.counts.measured_files);

    try tmp.dir.deleteFile(io, ".git/HEAD");
    try tmp.dir.deleteFile(io, ".git/info/exclude");
    try tmp.dir.deleteDir(io, ".git/info");
    try tmp.dir.deleteDir(io, ".git");
    try tmp.dir.createDirPath(io, "control");
    try tmp.dir.createDirPath(io, "common/info");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: control\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "control/commondir", .data = "../common\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "common/info/exclude", .data = "excluded.py\n" });
    ctx.bounds = bounds;
    const linked = try reference_inventory(arena, &ctx, .{});
    try testing.expect(linked.retrieval.io_bytes <= bounds.source_bytes_max);
    for (linked.items) |item| try testing.expect(!std.mem.eql(u8, item.path, "excluded.py"));
}

fn reference_inventory(
    arena: Allocator,
    ctx: *const @import("followup.zig").Context,
    opts: @import("inventory_controls.zig").Options,
) !@import("inventory_page.zig").Page {
    const inventory = @import("inventory_local.zig");
    var sources: inventory.Sources = .{};
    const result = try inventory.page(arena, ctx, ".", ".", opts, &sources, false);
    switch (result) {
        .page => |page| return page,
        .failure => |failure| {
            std.debug.print("Scout inventory: {s}\n", .{failure});
            return error.MissingInventory;
        },
    }
}

// reference: src/harness/scout_followup_test.odin:82
test "ledger scout: fit omits bodies and reserves the enclosing name" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const body = try arena.alloc(u8, 200 * "\tx := 1\n".len);
    for (0..200) |i| @memcpy(body[i * 8 ..][0..8], "\tx := 1\n");
    var result: QueryResult = .{ .id = "b", .op = .body };
    const group = try result.group(arena, "a.odin");
    for (0..3) |i| {
        const first: u32 = @intCast(1 + i * 300);
        const name = try arena.print("f{d}", .{i});
        try group.symbols.append(arena, .{
            .path = group.path,
            .name = name,
            .kind = .function,
            .first = first,
            .last = first + 200,
        });
        try group.ranges.append(arena, .{
            .path = group.path,
            .name = name,
            .first = first,
            .last = first + 200,
            .text = body,
        });
    }
    const one = try range_cost(arena, "", group.ranges.items[0]);
    const room: Cost = .{ .json = std.math.maxInt(usize) / 4, .text = one.text + one.text / 2 };
    _ = try fit(arena, arena, &result, 0, room, room, "");
    try testing.expectEqual(1, result.groups.items.len);
    try testing.expectEqual(1, result.groups.items[0].ranges.items.len);
    try testing.expectEqual(1, result.groups.items[0].symbols.items.len);
    try testing.expect(result.partial);
    try testing.expectEqual(packet_module.Note.bodies_omitted, result.note);
    const row: Range = .{ .path = "a.odin", .first = 3, .last = 3, .text = "x" };
    var named = row;
    const name: [DEF_BYTES_MAX]u8 = @splat('n');
    named.def = &name;
    try testing.expect((try range_cost(arena, "", row)).json >=
        try packet_module.fit_item_bytes(arena, "", .{ .range = named }));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/a.odin",
        .data = "package a\nmarker :: 1\n",
    });
    const checkout = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = tmp.dir };
    var tree = disk.tree();
    tree.checkout = checkout;
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer finder.deinit();
    const input = try std.json.parseFromSliceLeaky(JsonValue, arena,
        \\{"path":"src/a.odin","queries":[{"id":"h","op":"occurrences","pattern":"marker"}]}
    , .{});
    const request = try parse(arena, input);
    try testing.expect(request == .request);
    const outcome = try run(arena, testing.io, tree, finder.finder(), request.request, .{
        .source_bytes_max = 1,
        .scan_bytes_max = 1,
    }, null);
    try testing.expect(outcome == .packet);
    const packet = try packet_module.display_packet(arena, &outcome.packet.packet, .{
        .checkout = checkout,
        .roots = &.{},
        .absolute = true,
    });
    const hits = packet.queries.items[0];
    try testing.expectEqual(1, hits.unsearched.items.len);
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ checkout, "src/a.odin" }),
        hits.unsearched.items[0].path,
    );
    try testing.expectEqual(0, tier(.{ .path = "README.md", .kind = .file }));
    try testing.expectEqual(1, tier(.{ .path = "notes.md", .kind = .file }));
}
fn ignore_scope(context: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    const denied: *const bool = @ptrCast(context);
    return if (denied.*) "denied" else "";
}

// reference: src/harness/scout_scan_io_test.odin:48
test "reference scout inventory: ignore inputs charge only admitted reads" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const bounds: Bounds = .{};
    const huge = try arena.alloc(u8, bounds.file_bytes_max + 1);
    @memset(huge, 'x');
    for ([_][2][]const u8{
        .{ "rules", "hidden.py\n" },             .{ "huge", huge }, .{ ".ignore", huge },
        .{ "git-control", "gitdir: nowhere\n" },
    }) |entry| try tmp.dir.writeFile(io, .{ .sub_path = entry[0], .data = entry[1] });
    var disk: tree_module.DiskTree = .{ .io = io, .root = tmp.dir };
    var denied = false;
    var source = disk.tree();
    source.read_scope = .{ .context = &denied, .check = ignore_scope };
    var scan: Scan = .{
        .io = io,
        .arena = arena,
        .tree = source,
        .finder = undefined,
        .bounds = bounds,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
    };
    var rules: Rules = .{};
    for ([_][]const u8{ "huge", ".ignore" }) |name| {
        scan.partial = false;
        try testing.expectEqual(null, try rules.read_input(&scan, name));
        try testing.expectEqual(bounds.source_bytes_max, scan.source_left);
        try testing.expect(scan.partial);
    }
    scan.source_left = 1;
    scan.partial = false;
    try testing.expectEqual(null, try rules.read_input(&scan, "rules"));
    try testing.expect(scan.partial);
    try testing.expectEqual(1, scan.source_left);
    scan.source_left = bounds.source_bytes_max;
    const data = try rules.read_input(&scan, "rules") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("hidden.py\n", data);
    try testing.expectEqual("hidden.py\n".len, bounds.source_bytes_max - scan.source_left);
    denied = true;
    const before = scan.source_left;
    try testing.expectEqual(null, try rules.read_input(&scan, "git-control"));
    try testing.expect(scan.blocked);
    try testing.expectEqual(before, scan.source_left);
}
// reference: src/harness/scout_query_prefetch_test.odin:176
test "reference scout query: dependent bodies get the first parses" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = testing.io;
    const left_count = 4;
    const bounds: Bounds = .{};
    try fixture.dir.createDirPath(io, "src/a");
    try fixture.dir.createDirPath(io, "src/b");
    for (0..left_count) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/a/a_{d}.odin", .{index}),
        .data = try arena.print(
            "package fixture\n\nholder_{d} :: proc() {{\n\tneedle_a := 1\n}}\n",
            .{index},
        ),
    });
    for (0..bounds.parses_max) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/b/b_{d:0>3}.odin", .{index}),
        .data = "package fixture\n\ntarget :: proc() {}\n",
    });
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    const value = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        "{\"path\":\"src\",\"queries\":[" ++
            "{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"needle_a\",\"path\":\"src/a\"}," ++
            "{\"id\":\"b\",\"op\":\"body\",\"from\":\"o\"}," ++
            "{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"target\",\"path\":\"src/b\"}]}",
        .{},
    );
    const parsed = try parse(arena, value);
    try testing.expect(parsed == .request);
    var scan: Scan = .{
        .io = io,
        .arena = arena,
        .tree = disk.tree(),
        .finder = finder.finder(),
        .bounds = bounds,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
    };
    const sources = try collect(&scan, parsed.request.roots, parsed.request.queries);
    var request = parsed.request;
    request.view = .full;
    const result = try run_queries(&scan, request, sources);
    try testing.expectEqual(bounds.parses_max, scan.parses);
    const results = result.packet.queries.items;
    try testing.expectEqual(3, results.len);
    try testing.expectEqualStrings("o", results[0].id);
    try testing.expectEqualStrings("b", results[1].id);
    try testing.expectEqualStrings("s", results[2].id);
    var parsed_left: u32 = 0;
    var parsed_right: u32 = 0;
    for (sources) |source| {
        if (!source.parsed) continue;
        if (under(source.path, "src/a")) parsed_left += 1 else parsed_right += 1;
    }
    try testing.expectEqual(left_count, parsed_left);
    try testing.expectEqual(bounds.parses_max - left_count, parsed_right);
    try testing.expectEqual(.ok, results[1].status);
    try testing.expect(results[2].partial);
}

// reference: src/harness/scout_query_fit_test.odin:68
test "reference scout query: deadline still searches loaded text" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = testing.io;
    try fixture.dir.createDirPath(io, "src");
    const fixture_files = 3;
    for (0..fixture_files) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/f_{d}.odin", .{index}),
        .data = "package fixture\n// late_mark\nlate_proc :: proc() {}\n",
    });
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    const input = "{\"path\":\"src\",\"queries\":[" ++
        "{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"late_mark\"}," ++
        "{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"late_proc\"}]}";
    const value = try std.json.parseFromSliceLeaky(JsonValue, arena, input, .{});
    const parsed = try parse(arena, value);
    try testing.expect(parsed == .request);
    const bounds: Bounds = .{};
    var scan: Scan = .{
        .io = io,
        .arena = arena,
        .tree = disk.tree(),
        .finder = finder.finder(),
        .bounds = bounds,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
    };
    const queries = parsed.request.queries;
    const sources = try collect(&scan, parsed.request.roots, queries);
    scan.started = std.Io.Timestamp.now(io, .awake).subDuration(
        .fromSeconds(DEADLINE_SECONDS_MAX + 1),
    );
    const hits = try run_query(&scan, queries[0], sources, &.{}, false, arena);
    try testing.expectEqual(.ok, hits.status);
    try testing.expectEqual(fixture_files, parse_count_hits(hits));
    try testing.expectEqual(fixture_files, hits.searched);
    try testing.expect(hits.partial);
    try testing.expectStringStartsWith(try hits.stop.text(arena), "deadline");
    const symbols = try run_query(&scan, queries[1], sources, &.{}, false, arena);
    try testing.expectEqual(0, scan.parses);
    try testing.expectEqual(.no_match, symbols.status);
    try testing.expect(symbols.partial);
    try testing.expectStringStartsWith(try symbols.stop.text(arena), "deadline");
}
// reference: src/harness/scout_query_prefetch_test.odin:89
test "reference scout query load: growth after stat" {
    const testing = std.testing;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    const former_serial_limit = 64;
    for ([_]u32{ 2, 2 * former_serial_limit + 4 }) |files| {
        const left = 6 * @divExact(files, 2) + 5;
        var scan: Scan = .{
            .io = io,
            .arena = arena,
            .tree = disk.tree(),
            .finder = finder.finder(),
            .bounds = .{},
            .entries_left = 0,
            .source_left = left,
        };
        var loaded_bytes: u32 = 0;
        for (0..files) |index| {
            const path = try arena.print("g{d}_{d:0>3}.txt", .{ files, index });
            try fixture.dir.writeFile(io, .{ .sub_path = path, .data = "abcde" });
            try testing.expectEqual(5, (try fixture.dir.statFile(io, path, .{})).size);
            try fixture.dir.writeFile(io, .{ .sub_path = path, .data = "abcdef" });
            var source: Source = .{
                .path = path,
                .kind = .file,
                .language = null,
                .root = ".",
                .alone = false,
            };
            try testing.expectEqual(.retain, try load(&scan, &source, false));
            const fits = index < @divExact(files, 2);
            try testing.expectEqual(fits, source.measured);
            try testing.expectEqual(!fits, source.source_limit);
            try testing.expectEqual(.file, source.kind);
            try testing.expectEqualStrings(if (fits) "abcdef" else "", source.data);
            loaded_bytes += @intCast(source.data.len);
        }
        try testing.expect(scan.partial);
        try testing.expectEqual(5, scan.source_left);
        try testing.expectEqual(left - scan.source_left, loaded_bytes);
    }
}

fn load_test_cancel(_: ?*anyopaque) std.Io.Cancelable!void {
    return error.Canceled;
}

fn load_test_recancel(_: ?*anyopaque) void {}

fn unexpected_load_read(
    _: *anyopaque,
    _: Allocator,
    _: []const u8,
    _: u32,
) Allocator.Error!tree_module.Read {
    return error.OutOfMemory;
}

// reference: src/harness/scout_query_prefetch_test.odin:108
test "reference scout query load: stopped reads do not open files" {
    const testing = std.testing;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    var tree = disk.tree();
    var tree_vtable = tree.vtable.*;
    tree_vtable.read = unexpected_load_read;
    tree.vtable = &tree_vtable;
    var canceled_vtable = io.vtable.*;
    canceled_vtable.checkCancel = load_test_cancel;
    canceled_vtable.recancel = load_test_recancel;
    const file_count = 64 + 4;
    var paths: [file_count + 1][]const u8 = undefined;
    paths[0] = "gone.txt";
    for (paths[1..], 0..) |*path, index| {
        path.* = try arena.print("s_{d:0>3}.txt", .{index});
        try fixture.dir.writeFile(io, .{ .sub_path = path.*, .data = "text\n" });
    }
    const StopCase = enum { canceled, expired };
    for ([_]StopCase{ .expired, .canceled }) |stop| {
        try fixture.dir.writeFile(io, .{ .sub_path = paths[0], .data = "text\n" });
        for (paths) |path| _ = try fixture.dir.statFile(io, path, .{});
        try fixture.dir.deleteFile(io, paths[0]);
        const bounds: Bounds = .{};
        var scan: Scan = .{
            .io = if (stop == .expired) io else .{
                .userdata = io.userdata,
                .vtable = &canceled_vtable,
            },
            .started = if (stop == .expired)
                std.Io.Timestamp.now(io, .awake).subDuration(.fromSeconds(2 * DEADLINE_SECONDS_MAX))
            else
                null,
            .arena = arena,
            .tree = tree,
            .finder = finder.finder(),
            .bounds = bounds,
            .entries_left = bounds.entries_max,
            .source_left = bounds.source_bytes_max,
        };
        for (paths) |path| {
            var source: Source = .{
                .path = path,
                .kind = .file,
                .language = null,
                .root = ".",
                .alone = false,
            };
            try testing.expectEqual(.retain, try load(&scan, &source, false));
            try testing.expect(!source.measured);
            try testing.expect(!source.source_limit);
            try testing.expectEqualStrings("", source.data);
        }
        try testing.expect(scan.partial);
        try testing.expectEqual(bounds.source_bytes_max, scan.source_left);
    }
}
// reference: src/harness/scout_query_lines_test.odin:26
test "reference scout query: line scanner matches split lines" {
    const fixed = [_][]const u8{
        "",
        "\n",
        "\n\n",
        "a",
        "a\n",
        "a\r\n",
        "\r\n\r\n",
        "ab ab ab\nab\r\nxab\r\r\n\nab",
        "\rab\r",
        "a\rb\nab\r",
        "ab\n",
        &@as([40]u8, @splat('x')),
    };
    const pieces = [_][]const u8{
        "ab",
        "a",
        "b",
        "\n",
        "\r\n",
        "\r",
        "xxxxxxxxxxxxxxxxxxxx",
        "needle_long_literal",
        "needle_long",
        "  ",
        "\n\n",
    };
    const patterns = [_][]const u8{
        "a", "ab", "b",  "x",   "needle_long_literal", "needle_long", "xxxxxxxxxxxxxxxxx",
        "",  "\n", "\r", "a\r", "\r\n",                "b\na",        "zz",
    };
    const generated_count = 200;
    const pieces_max = 40;
    const piece_bytes_max = 20;
    var seed: u32 = 7;
    var cases: u32 = 0;
    for (0..fixed.len + generated_count) |index| {
        var buffer: [pieces_max * piece_bytes_max]u8 = undefined;
        var data: std.ArrayList(u8) = .initBuffer(&buffer);
        if (index < fixed.len) {
            try data.appendSliceBounded(fixed[index]);
        } else {
            for (0..seed % pieces_max) |_| {
                seed = seed *% 1664525 +% 1013904223;
                try data.appendSliceBounded(pieces[(seed >> 16) % pieces.len]);
            }
            seed = seed *% 1664525 +% 1013904223;
        }
        for (patterns) |pattern| {
            try expect_split_lines(data.items, pattern);
            cases += 1;
        }
    }
    try std.testing.expectEqual(2968, cases);
}

fn expect_split_lines(data: []const u8, pattern: []const u8) !void {
    var scan: OccurrenceLines = .init(data, pattern);
    var expected = std.mem.splitSequence(u8, data, "\n");
    var number: u32 = 0;
    while (expected.next()) |raw| {
        number += 1;
        const end = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw.len - 1 else raw.len;
        const line = raw[0..end];
        if (std.mem.find(u8, line, pattern) == null) continue;
        const found = scan.next() orelse return error.MissingLine;
        try std.testing.expectEqual(number, found.number);
        try std.testing.expectEqualStrings(line, found.text);
    }
    try std.testing.expectEqual(null, scan.next());
}
// reference: src/harness/scout_query_prefetch_test.odin:139
test "reference scout query: parsed source definitions equal inline definitions" {
    const testing = std.testing;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const bounds: Bounds = .{};
    const file_count = bounds.parses_max + 3;
    try fixture.dir.createDirPath(io, "src");
    for (0..file_count) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/file_{d:0>3}.odin", .{index}),
        .data = try arena.print(
            "package fixture\n\ntarget :: proc() {{\n\tvalue_{d:0>3} := 1\n}}\n\n" ++
                "other_{d:0>3} :: struct {{}}\n",
            .{ index, index },
        ),
    });
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    for ([_][]const u8{
        "{\"path\":\"src\",\"queries\":[{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"target\"}]}",
        "{\"path\":\"src\",\"queries\":[" ++
            "{\"id\":\"o\",\"op\":\"occurrences\",\"pattern\":\"value_\",\"limit\":128}," ++
            "{\"id\":\"b\",\"op\":\"body\",\"from\":\"o\"}]}",
    }) |input| {
        const value = try std.json.parseFromSliceLeaky(JsonValue, arena, input, .{});
        const parsed = try parse(arena, value);
        try testing.expect(parsed == .request);
        var request = parsed.request;
        request.view = .full;
        var scan: Scan = .{
            .io = io,
            .arena = arena,
            .tree = disk.tree(),
            .finder = finder.finder(),
            .bounds = bounds,
            .entries_left = bounds.entries_max,
            .source_left = bounds.source_bytes_max,
        };
        const sources = try collect(&scan, request.roots, request.queries);
        _ = try run_queries(&scan, request, sources);
        const is_symbols = request.queries[0].op == .symbols;
        if (is_symbols) {
            try testing.expectEqual(bounds.parses_max, scan.parses);
        } else {
            try testing.expect(scan.parses > 1);
        }
        var visited: u32 = 0;
        for (sources) |source| {
            if (source.kind != .file) continue;
            const was_parsed = visited < scan.parses;
            try testing.expectEqual(was_parsed, source.parsed);
            if (was_parsed) {
                const direct = try scan.finder.defs(arena, source.path, source.data);
                try testing.expect(direct != null);
                try testing.expectEqualDeep(direct, source.defs);
            } else if (is_symbols) {
                try testing.expect(source.parse_skipped);
            }
            visited += 1;
        }
        try testing.expectEqual(file_count, visited);
    }
}

// reference: src/harness/scout_query_prefetch_test.odin:208
test "reference scout query: Lua definitions fit in the shared parse budget" {
    const testing = std.testing;
    const io = testing.io;
    const bounds: Bounds = .{};
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const lua_count = 40;
    try fixture.dir.createDirPath(io, "src");
    for (0..lua_count) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/a_{d:0>3}.lua", .{index}),
        .data = try arena.print("local function holder_{d:0>3}()\n  return 1\nend\n", .{index}),
    });
    for (0..bounds.parses_max) |index| try fixture.dir.writeFile(io, .{
        .sub_path = try arena.print("src/b_{d:0>3}.odin", .{index}),
        .data = "package fixture\n\nholder :: proc() {}\n",
    });
    var disk: tree_module.DiskTree = .{ .io = io, .root = fixture.dir };
    var finder: @import("../syntax/tree_finder.zig") = .{ .io = io };
    defer finder.deinit();
    const value = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        "{\"path\":\"src\",\"queries\":[{\"id\":\"s\",\"op\":\"symbols\"}]}",
        .{},
    );
    const parsed = try parse(arena, value);
    try testing.expect(parsed == .request);
    var scan: Scan = .{
        .io = io,
        .arena = arena,
        .tree = disk.tree(),
        .finder = finder.finder(),
        .bounds = bounds,
        .entries_left = bounds.entries_max,
        .source_left = bounds.source_bytes_max,
    };
    const sources = try collect(&scan, parsed.request.roots, parsed.request.queries);
    var request = parsed.request;
    request.view = .full;
    const result = try run_queries(&scan, request, sources);
    try testing.expectEqual(bounds.parses_max, scan.parses);
    try testing.expectEqual(1, result.packet.queries.items.len);
    try testing.expect(result.packet.queries.items[0].partial);
    var parsed_lua: u32 = 0;
    for (sources) |source| {
        if (source.parsed and source.language == .lua) parsed_lua += 1;
    }
    try testing.expectEqual(lua_count, parsed_lua);
}
