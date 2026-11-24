//! The scout packet: the rows each query found, before they are shown. `render.zig` turns a
//! packet into the text a model reads; `details` gives the same rows as JSON for a script.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Finder = @import("finder.zig");
const tree_module = @import("tree.zig");
const line_finder = @import("line_finder.zig");
const LibraryRoots = @import("../harness/library_roots.zig");

const DefKind = Finder.DefKind;
const Language = line_finder.Language;

pub const Op = enum { orient, files, symbols, body, occurrences, references, definition };

pub const Status = enum { ok, no_match, ambiguous, unresolved, unavailable, budget_exhausted };

/// What a query's rows cover.
pub const Coverage = enum {
    syntax,
    body_compact,
    metadata,
    files,
    text,
    references,
    semantic,
    semantic_spent,
    unresolved,
    unavailable,

    pub fn message(coverage: Coverage) []const u8 {
        return switch (coverage) {
            .syntax => "syntax; bounded parsed definitions, not semantic resolution",
            .body_compact => "syntax identities; bodies omitted in compact view; use full view",
            .metadata => "metadata and cited declarations inside explicit roots; commands are " ++
                "not executed; ancestor instructions outside roots are not read",
            .files => "bounded file metadata; pattern is a literal path substring, not a glob",
            .text => "text; literal line occurrences, not semantic references",
            .references => "syntax; uses of the defined name by line, not semantic references",
            .semantic => "LSP confirmed",
            .semantic_spent => "semantic fanout or deadline exhausted; narrow queries",
            .unresolved => "dependency has no resolved targets; inspect its status and partial " ++
                "coverage",
            .unavailable => "partial syntax coverage; no definition finder for selected files; " ++
                "use explicit text occurrences or narrow paths",
        };
    }
};

/// The status of a scout LSP row.
pub const LspStatus =
    enum {
        confirmed,
        recovery,
        empty,
        unavailable,
        startup,
        @"error",
        timeout,
        cancelled,
        blocked,
        busy,
        skipped,
    };

/// Why the language server did not confirm a query's rows: `[LSP <path>: <status>; <detail>;
/// <recovery>]`.
pub const LspRow = struct {
    path: []const u8,
    status: LspStatus,
    detail: []const u8,
    recovery: []const u8,
};

/// The coverage suffix of a scan a bound stopped early.
pub const INCOMPLETE_SCAN = "; incomplete scan (shared source, entry or parse bounds); narrow " ++
    "path and rerun; no_match is not proof of absence";

pub const Note = enum {
    none,
    literal,
    bodies_omitted,

    pub fn message(note: Note) []const u8 {
        return switch (note) {
            .none => "",
            .literal => "pattern is literal, not a regex; search each alternative separately",
            .bodies_omitted => "bodies past the output bound omitted; ask for them with symbol " ++
                "and path",
        };
    }
};

/// The bounds that stopped a scan.
pub const Stop = packed struct {
    entries: bool = false,
    source_size: bool = false,
    parses: bool = false,
    output: bool = false,
    read_scope: bool = false,
    /// A partial dependency or an unread file, with no bound named.
    other: bool = false,

    pub fn any(stop: Stop) bool {
        return stop.entries or stop.source_size or stop.parses or stop.output or
            stop.read_scope or stop.other;
    }

    /// The bounds as one line ("" when none).
    pub fn text(stop: Stop, arena: Allocator) Allocator.Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        if (stop.entries) try parts.append(arena, "entry bound");
        if (stop.source_size) try parts.append(arena, "source size bound");
        if (stop.parses) try parts.append(arena, "parse budget");
        if (stop.read_scope) try parts.append(arena, "read scope");
        if (stop.output) try parts.append(arena, "output budget");
        if (parts.items.len == 0 and stop.other) return "incomplete read or partial dependency";
        return std.mem.join(arena, ", ", parts.items);
    }
};

pub const Symbol = struct {
    path: []const u8,
    name: []const u8,
    kind: DefKind,
    first: u32,
    last: u32,
};

/// Lines of a file: a body (name set), a head excerpt or one hit line. `def`: the innermost
/// definition that holds a hit line.
pub const Range = struct {
    path: []const u8,
    name: []const u8 = "",
    first: u32,
    last: u32,
    text: []const u8 = "",
    def: []const u8 = "",
};

pub const Group = struct {
    path: []const u8,
    kind: tree_module.Kind = .file,
    language: ?Language = null,
    symbols: std.ArrayList(Symbol) = .empty,
    ranges: std.ArrayList(Range) = .empty,
};

pub const Rest = struct {
    path: []const u8,
    hits: u32,
};

pub const Unsearched = struct {
    path: []const u8,
    files: u32,
};

pub const QueryResult = struct {
    id: []const u8,
    op: Op,
    status: Status = .ok,
    coverage: Coverage = .syntax,
    groups: std.ArrayList(Group) = .empty,
    more: bool = false,
    next: u32 = 0,
    partial: bool = false,
    /// Why a partial scan stopped (none: it did not).
    stop: Stop = .{},
    /// Files searched (shown for a stop and a complete no_match).
    searched: u32 = 0,
    note: Note = .none,
    /// References: the definition whose uses the rows are.
    seed: ?Symbol = null,
    /// References: why the language server did not confirm the rows; null: it did, or it was not
    /// asked.
    lsp: ?LspRow = null,
    /// Occurrences: hits counted and files with hits.
    hits: u32 = 0,
    hit_files: u32 = 0,
    /// Occurrences: hits past the shown page per file, at most REST_MAX.
    rest: std.ArrayList(Rest) = .empty,
    /// Occurrences: hits in test files whose rows are hidden.
    tests: std.ArrayList(Rest) = .empty,
    /// The part of the scope with the most hits: the narrower rerun a stop names.
    focus: []const u8 = "",
    /// The parts of the scope the source bound left unread.
    unsearched: std.ArrayList(Unsearched) = .empty,
    /// The scan of this query was bounded: its coverage ends with INCOMPLETE_SCAN.
    incomplete: bool = false,

    /// The group of `path`, made when missing.
    pub fn group(result: *QueryResult, arena: Allocator, path: []const u8) Allocator.Error!*Group {
        for (result.groups.items) |*g| {
            if (std.mem.eql(u8, g.path, path)) return g;
        }
        try result.groups.append(arena, .{ .path = path });
        return &result.groups.items[result.groups.items.len - 1];
    }
};

pub const RetainedTarget = struct {
    id: []const u8,
    path: []const u8,
    name: []const u8,
    first: u32,
    last: u32,
    version: u64,
    body: Body,

    const Body = enum {
        present,
        truncated,
        @"omitted; expand body",
    };
};

pub const Retention = union(enum) {
    none,
    no_targets,
    available: Available,
    recipe,
    unavailable: []const u8,

    pub const Available = struct {
        result_id: []const u8,
        targets: []const RetainedTarget = &.{},
    };

    fn status(retention: Retention) []const u8 {
        return switch (retention) {
            .none, .no_targets, .available => @tagName(retention),
            .recipe => "query recipes retained; rerun named queries for fresh evidence",
            .unavailable => |reason| reason,
        };
    }
};

pub const Investigation = struct {
    id: []const u8 = "",
    refusal: []const u8 = "",
    mode: union(enum) {
        listing: []const std.json.Value,
        run: Run,
    },

    pub const Run = struct {
        names: []const []const u8,
        executed: []const []const u8,
        next_specs: []const std.json.Value,
    };

    pub fn freshness(investigation: Investigation) []const u8 {
        return switch (investigation.mode) {
            .listing => "query metadata only; source not read",
            .run => "executed now; inspect per-query partial coverage",
        };
    }

    // The listing contains definitions, not a source result.
    pub fn jsonStringify(investigation: Investigation, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("id");
        try json.write(investigation.id);
        try json.objectField("status");
        try json.write(if (investigation.refusal.len == 0) "available" else investigation.refusal);
        try json.objectField("freshness");
        try json.write(investigation.freshness());
        switch (investigation.mode) {
            .listing => |specs| {
                try json.objectField("queries");
                try json.write(specs);
            },
            .run => |run| {
                try json.objectField("executed");
                try json.write(run.executed);
                try json.objectField("names");
                try json.write(run.names);
                if (run.next_specs.len > 0) {
                    try json.objectField("continue");
                    try json.write(run.next_specs);
                }
            },
        }
        try json.endObject();
    }
};

pub const Packet = struct {
    queries: std.ArrayList(QueryResult) = .empty,
    partial: bool = false,
    retention: Retention = .none,
    investigation: ?Investigation = null,
};

/// Paths to show in a Scout reply. The dispatch orders roots from longest to shortest.
pub const PathAliases = struct {
    checkout: []const u8,
    roots: []const LibraryRoots.Root,

    pub fn path(
        aliases: PathAliases,
        arena: Allocator,
        native_path: []const u8,
    ) Allocator.Error![]const u8 {
        if (aliases.roots.len == 0 or native_path.len == 0) return native_path;
        const absolute = if (std.fs.path.isAbsolute(native_path))
            native_path
        else
            try tree_module.canonical(arena, aliases.checkout, native_path);
        const full = try tree_module.slash_path(arena, absolute);
        for (aliases.roots) |root| {
            const prefix = try tree_module.slash_path(arena, root.path);
            const tail = tree_module.relative(prefix, full) orelse continue;
            return arena.print("{s}:{s}", .{ root.name, tail });
        }
        return native_path;
    }
};

/// A presentation copy. Keep native paths for citation checks, execution and retention.
/// Borrow non-path payloads and replayable query specifications without rewriting them.
pub fn display_packet(
    arena: Allocator,
    packet: *const Packet,
    aliases: PathAliases,
) Allocator.Error!Packet {
    if (aliases.roots.len == 0) return packet.*;
    var shown = packet.*;
    shown.queries = try packet.queries.clone(arena);
    for (shown.queries.items) |*query| {
        query.groups = try query.groups.clone(arena);
        for (query.groups.items) |*group| {
            group.path = try aliases.path(arena, group.path);
            group.symbols = try group.symbols.clone(arena);
            for (group.symbols.items) |*symbol| symbol.path = try aliases.path(arena, symbol.path);
            group.ranges = try group.ranges.clone(arena);
            for (group.ranges.items) |*range| range.path = try aliases.path(arena, range.path);
        }
        if (query.seed) |*seed| seed.path = try aliases.path(arena, seed.path);
        if (query.lsp) |*row| row.path = try aliases.path(arena, row.path);
        query.focus = try aliases.path(arena, query.focus);
        query.rest = try query.rest.clone(arena);
        query.tests = try query.tests.clone(arena);
        for ([_][]Rest{ query.rest.items, query.tests.items }) |rows| {
            for (rows) |*row| {
                if (!std.mem.eql(u8, row.path, "…")) row.path = try aliases.path(arena, row.path);
            }
        }
        query.unsearched = try query.unsearched.clone(arena);
        for (query.unsearched.items) |*row| {
            if (!std.mem.eql(u8, row.path, "…")) row.path = try aliases.path(arena, row.path);
        }
    }
    if (shown.retention == .available) {
        const retained = try arena.dupe(RetainedTarget, shown.retention.available.targets);
        for (retained) |*target| target.path = try aliases.path(arena, target.path);
        shown.retention.available.targets = retained;
    }
    return shown;
}

const SymbolOut = struct {
    name: []const u8,
    kind: []const u8,
    path: []const u8,
    first: u32,
    last: u32,
};
const RangeOut = struct {
    path: []const u8,
    name: []const u8,
    first: u32,
    last: u32,
    text: []const u8,
    def: []const u8,
};
const GroupOut = struct {
    path: []const u8,
    kind: []const u8,
    language: []const u8,
    symbols: []const SymbolOut,
    ranges: []const RangeOut,
};
const LspOut = struct {
    path: []const u8,
    status: []const u8,
    detail: []const u8,
    recovery: []const u8,
};
const QueryOut = struct {
    id: []const u8,
    op: []const u8,
    status: []const u8,
    coverage: []const u8,
    partial: bool,
    more: bool,
    next: u32,
    hits: u32,
    hit_files: u32,
    stop: []const u8,
    note: []const u8,
    lsp: ?LspOut,
    groups: []const GroupOut,
};

/// The packet as one JSON object `{queries, partial, recall}` for a structured call.
pub fn details(
    arena: Allocator,
    packet: *const Packet,
    recall: []const u8,
) Allocator.Error![]const u8 {
    const queries = try arena.alloc(QueryOut, packet.queries.items.len);
    for (packet.queries.items, queries) |q, *out| {
        const groups = try arena.alloc(GroupOut, q.groups.items.len);
        for (q.groups.items, groups) |g, *group_out| {
            const symbols = try arena.alloc(SymbolOut, g.symbols.items.len);
            for (g.symbols.items, symbols) |s, *o| o.* = .{
                .name = s.name,
                .kind = @tagName(s.kind),
                .path = s.path,
                .first = s.first,
                .last = s.last,
            };
            const ranges = try arena.alloc(RangeOut, g.ranges.items.len);
            for (g.ranges.items, ranges) |r, *o| o.* = .{
                .path = r.path,
                .name = r.name,
                .first = r.first,
                .last = r.last,
                .text = r.text,
                .def = r.def,
            };
            const language = if (g.language) |l| @tagName(l) else "";
            group_out.* = .{
                .path = g.path,
                .kind = @tagName(g.kind),
                .language = language,
                .symbols = symbols,
                .ranges = ranges,
            };
        }
        var coverage: []const u8 = q.coverage.message();
        if (q.incomplete) coverage = try arena.print("{s}{s}", .{ coverage, INCOMPLETE_SCAN });
        out.* = .{
            .id = q.id,
            .op = @tagName(q.op),
            .status = @tagName(q.status),
            .coverage = coverage,
            .partial = q.partial,
            .more = q.more,
            .next = q.next,
            .hits = q.hits,
            .hit_files = q.hit_files,
            .stop = try q.stop.text(arena),
            .note = q.note.message(),
            .lsp = if (q.lsp) |row| .{
                .path = row.path,
                .status = @tagName(row.status),
                .detail = row.detail,
                .recovery = row.recovery,
            } else null,
            .groups = groups,
        };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    write_details(&json, packet, queries, recall) catch return error.OutOfMemory;
    return out.written();
}

fn write_details(
    json: *std.json.Stringify,
    packet: *const Packet,
    queries: []const QueryOut,
    recall: []const u8,
) std.Io.Writer.Error!void {
    try json.beginObject();
    if (packet.investigation) |investigation| {
        try json.objectField("investigation");
        try json.write(investigation);
        if (investigation.mode == .listing) return json.endObject();
    }
    try json.objectField("queries");
    try json.write(queries);
    try json.objectField("partial");
    try json.write(packet.partial);
    if (packet.retention != .none) {
        const retained: Retention.Available = switch (packet.retention) {
            .available => |available| available,
            else => .{ .result_id = "" },
        };
        try json.objectField("retention");
        try json.write(.{
            .status = packet.retention.status(),
            .result_id = retained.result_id,
            .targets = retained.targets,
        });
    }
    if (packet.investigation == null or recall.len > 0) {
        try json.objectField("recall");
        try json.write(recall);
    }
    try json.endObject();
}
