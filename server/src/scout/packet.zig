//! The scout packet: the rows each query found, before they are shown. `render.zig` turns a
//! packet into the text a model reads; `details` gives the same rows as JSON for a script.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Finder = @import("finder.zig");
const tree_module = @import("tree.zig");
const LibraryRoots = @import("../harness/library_roots.zig");

const DefKind = Finder.DefKind;

pub const Op = enum { orient, files, symbols, body, occurrences, references, definition };

/// The last nine: the language server's answer to a definition or references query.
pub const Status = enum {
    ok,
    no_match,
    ambiguous,
    unresolved,
    unavailable,
    budget_exhausted,
    confirmed,
    recovery,
    empty,
    startup,
    @"error",
    timeout,
    cancelled,
    blocked,
    busy,
};

/// What a query's rows cover.
pub const Coverage = enum {
    none,
    syntax,
    body_compact,
    metadata,
    files,
    text,
    /// The language server's detail (`QueryResult.detail`).
    lsp,
    semantic_unavailable,
    semantic_spent,
    unresolved,
    unavailable,
    /// Unavailable, and a selected file's grammar is not installed: the install hint is
    /// `QueryResult.detail`.
    missing_grammar,

    pub fn message(coverage: Coverage) []const u8 {
        return switch (coverage) {
            .syntax => "syntax; bounded parsed definitions, not semantic resolution",
            .body_compact => "syntax identities; bodies omitted in compact view; use full view",
            .metadata => "metadata and cited declarations inside explicit roots; commands are " ++
                "not executed; ancestor instructions outside roots are not read",
            .files => "bounded file metadata; pattern is a literal path substring, not a glob",
            .text => "text; literal line occurrences, not semantic references",
            .none, .lsp, .missing_grammar => "",
            .semantic_unavailable => "semantic references unavailable; use explicit occurrences " ++
                "for literal text coverage",
            .semantic_spent => "semantic fanout or deadline exhausted; narrow queries",
            .unresolved => "dependency has no resolved targets; inspect its status and partial " ++
                "coverage",
            .unavailable => "partial syntax coverage; grammar, parse, source or shared parse " ++
                "budget unavailable for selected files; use explicit text occurrences or " ++
                "narrow paths",
        };
    }
};

/// The coverage suffix of a scan a bound stopped early.
pub const INCOMPLETE_SCAN = "; incomplete scan (shared time, source, metadata or parse bounds); " ++
    "narrow path and rerun; no_match is not proof of absence";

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

pub const DEADLINE_SECONDS_MAX = 15;

/// The bounds that stopped a scan.
pub const Stop = packed struct {
    deadline: bool = false,
    entries: bool = false,
    source_size: bool = false,
    scan_bytes: bool = false,
    parses: bool = false,
    output: bool = false,
    read_scope: bool = false,
    /// A partial dependency or an unread file, with no bound named.
    other: bool = false,

    pub fn any(stop: Stop) bool {
        return stop.deadline or stop.entries or stop.source_size or stop.scan_bytes or
            stop.parses or stop.output or stop.read_scope or stop.other;
    }

    /// The bounds as one line ("" when none).
    pub fn text(stop: Stop, arena: Allocator) Allocator.Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        if (stop.deadline) try parts.append(arena, std.fmt.comptimePrint(
            "deadline {d}s",
            .{DEADLINE_SECONDS_MAX},
        ));
        if (stop.entries) try parts.append(arena, "entry bound");
        if (stop.source_size) try parts.append(arena, "source size bound");
        if (stop.scan_bytes) try parts.append(arena, "scan byte bound");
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
    /// The language id the row names (Generated.language_of); null: none.
    language: ?[]const u8 = null,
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
    /// Coverage lsp: the language server's detail; missing_grammar: the install hint.
    detail: []const u8 = "",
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

    /// The coverage text: the language server's detail, or the coverage message with the
    /// incomplete scan suffix.
    pub fn coverage_text(result: *const QueryResult, arena: Allocator) Allocator.Error![]const u8 {
        if (result.coverage == .lsp) return result.detail;
        const message = if (result.coverage == .missing_grammar)
            try arena.print("partial syntax coverage; {s}", .{result.detail})
        else
            result.coverage.message();
        if (!result.incomplete) return message;
        return arena.print("{s}{s}", .{ message, INCOMPLETE_SCAN });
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

/// Source bytes the reference keeps for two language server calls: two files of the file bound
/// and three 64 KiB configuration files each (a0301b53d `scout_query_usage`).
pub const SEMANTIC_IO_RESERVED_BYTES: u32 = 2 * (2 * (256 * 1024 + 1) + 3 * (64 * 1024 + 1));

/// What one call used of its shared bounds.
pub const Usage = struct {
    harness_io_bytes: u32 = 0,
    metadata_entries: u32 = 0,
    semantic_calls: u32 = 0,
};

pub const Packet = struct {
    queries: std.ArrayList(QueryResult) = .empty,
    partial: bool = false,
    retention: Retention = .none,
    investigation: ?Investigation = null,
    usage: Usage = .{},
};

/// Paths to show in a Scout reply. The dispatch orders roots from longest to shortest.
pub const PathAliases = struct {
    checkout: []const u8,
    roots: []const LibraryRoots.Root,
    /// A path under no alias is shown absolute (the JSON packet), not relative to the checkout.
    absolute: bool = false,

    pub fn path(
        aliases: PathAliases,
        arena: Allocator,
        native_path: []const u8,
    ) Allocator.Error![]const u8 {
        if (native_path.len == 0) return native_path;
        if (aliases.roots.len == 0 and !aliases.absolute and
            !std.fs.path.isAbsolute(native_path)) return native_path;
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
        if (aliases.absolute) return absolute;
        if (aliases.checkout.len > 0 and std.fs.path.isAbsolute(native_path)) {
            const checkout = try tree_module.slash_path(arena, aliases.checkout);
            if (tree_module.relative(checkout, full)) |tail| {
                return if (tail.len == 0) "." else tail;
            }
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
    if (aliases.roots.len == 0 and aliases.checkout.len == 0 and !aliases.absolute) {
        return packet.*;
    }
    var shown = packet.*;
    shown.queries = try packet.queries.clone(arena);
    for (shown.queries.items) |*query| try display_query(arena, query, aliases);
    if (shown.retention == .available) {
        const retained = try arena.dupe(RetainedTarget, shown.retention.available.targets);
        for (retained) |*target| target.path = try aliases.path(arena, target.path);
        shown.retention.available.targets = retained;
    }
    return shown;
}

fn display_query(
    arena: Allocator,
    query: *QueryResult,
    aliases: PathAliases,
) Allocator.Error!void {
    query.groups = try query.groups.clone(arena);
    for (query.groups.items) |*group| {
        group.path = try aliases.path(arena, group.path);
        group.symbols = try group.symbols.clone(arena);
        for (group.symbols.items) |*symbol| symbol.path = try aliases.path(arena, symbol.path);
        group.ranges = try group.ranges.clone(arena);
        for (group.ranges.items) |*range| range.path = try aliases.path(arena, range.path);
    }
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

const SymbolOut = struct {
    path: []const u8,
    name: []const u8,
    kind: []const u8,
    first: u32,
    last: u32,
};
/// `text` and `def` are left out when empty.
const RangeOut = struct {
    path: []const u8,
    name: []const u8,
    first: u32,
    last: u32,
    text: ?[]const u8 = null,
    def: ?[]const u8 = null,
};
const GroupOut = struct {
    path: []const u8,
    kind: []const u8,
    language: []const u8,
    symbols: []const SymbolOut,
    ranges: []const RangeOut,
};
/// The reference field order; optional fields are left out when empty. `searched` is always
/// written, as the reference's encoder writes a zero int.
const QueryOut = struct {
    id: []const u8,
    op: []const u8,
    status: []const u8,
    coverage: []const u8,
    groups: []const GroupOut,
    more: bool,
    next: u32,
    partial: bool,
    stop: ?[]const u8 = null,
    searched: u32,
    note: ?[]const u8 = null,
    hits: u32,
    hit_files: u32,
    rest: ?[]const Rest = null,
    tests: ?[]const Rest = null,
    focus: ?[]const u8 = null,
    unsearched: ?[]const Unsearched = null,
};
const CollectionOut = struct {
    paths: []const []const u8,
    symbols: []const SymbolOut,
    ranges: []const RangeOut,
};
const UsageOut = struct {
    harness_io_bytes: u32,
    semantic_io_reserved_bytes: u32,
    metadata_entries: u32,
    semantic_calls: u32,
};

fn non_empty(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

fn rows_or_null(comptime T: type, rows: []const T) ?[]const T {
    return if (rows.len == 0) null else rows;
}

/// The packet as one JSON object `{queries, collection, retention, partial, usage}` in the
/// reference order, with `recall` after it when `recall` is not null (a structured call).
pub fn details(
    arena: Allocator,
    packet: *const Packet,
    recall: ?[]const u8,
) Allocator.Error![]const u8 {
    const queries = try arena.alloc(QueryOut, packet.queries.items.len);
    for (packet.queries.items, queries) |q, *out| out.* = try query_out(arena, q);
    const collection = try collect(arena, packet);
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{
        .writer = &out.writer,
        .options = JSON_OPTIONS,
    };
    write_details(&json, packet, queries, collection, recall) catch return error.OutOfMemory;
    return out.written();
}

fn query_out(arena: Allocator, q: QueryResult) Allocator.Error!QueryOut {
    const groups = try arena.alloc(GroupOut, q.groups.items.len);
    for (q.groups.items, groups) |g, *out| {
        out.* = group_shell(g, q.op);
        out.symbols = try symbols_out(arena, g.symbols.items);
        out.ranges = try ranges_out(arena, g.ranges.items, .with_text);
    }
    return .{
        .id = q.id,
        .op = @tagName(q.op),
        .status = @tagName(q.status),
        .coverage = try q.coverage_text(arena),
        .groups = groups,
        .more = q.more,
        .next = q.next,
        .partial = q.partial,
        .stop = non_empty(try q.stop.text(arena)),
        .searched = q.searched,
        .note = non_empty(q.note.message()),
        .hits = q.hits,
        .hit_files = q.hit_files,
        .rest = rows_or_null(Rest, q.rest.items),
        .tests = rows_or_null(Rest, q.tests.items),
        .focus = non_empty(q.focus),
        .unsearched = rows_or_null(Unsearched, q.unsearched.items),
    };
}

fn group_shell(g: Group, op: Op) GroupOut {
    const typed = op == .orient or op == .files;
    return .{
        .path = g.path,
        .kind = if (typed) @tagName(g.kind) else "",
        .language = if (typed) g.language orelse "" else "",
        .symbols = &.{},
        .ranges = &.{},
    };
}

const RangeText = enum { with_text, identity };

fn symbols_out(arena: Allocator, symbols: []const Symbol) Allocator.Error![]const SymbolOut {
    const out = try arena.alloc(SymbolOut, symbols.len);
    for (symbols, out) |s, *o| o.* = symbol_out(s);
    return out;
}

fn symbol_out(s: Symbol) SymbolOut {
    return .{
        .path = s.path,
        .name = s.name,
        .kind = @tagName(s.kind),
        .first = s.first,
        .last = s.last,
    };
}

fn ranges_out(
    arena: Allocator,
    ranges: []const Range,
    form: RangeText,
) Allocator.Error![]const RangeOut {
    const out = try arena.alloc(RangeOut, ranges.len);
    for (ranges, out) |r, *o| o.* = range_out(r, form);
    return out;
}

fn range_out(r: Range, form: RangeText) RangeOut {
    return .{
        .path = r.path,
        .name = r.name,
        .first = r.first,
        .last = r.last,
        .text = if (form == .with_text) non_empty(r.text) else null,
        .def = if (form == .with_text) non_empty(r.def) else null,
    };
}

const JSON_OPTIONS: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// Count the wire bytes before collection and retention fill the other half of the packet.
pub fn empty_packet_bytes() usize {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var json: std.json.Stringify = .{ .writer = &sink.writer, .options = JSON_OPTIONS };
    const packet: Packet = .{ .retention = .{ .unavailable = "unavailable" } };
    write_details(&json, &packet, &.{}, .{
        .paths = &.{},
        .symbols = &.{},
        .ranges = &.{},
    }, null) catch unreachable;
    return @intCast(sink.fullCount());
}

pub const FitItem = union(enum) {
    query: QueryResult,
    group: struct { group: Group, op: Op },
    symbol: Symbol,
    range: Range,
    rest: Rest,
    unsearched: Unsearched,
};

/// The same JSON shape as the reply, including path escapes and the separator for one row.
pub fn fit_item_bytes(
    scratch: Allocator,
    checkout: []const u8,
    item: FitItem,
) Allocator.Error!usize {
    const aliases: PathAliases = .{ .checkout = checkout, .roots = &.{}, .absolute = true };
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const writer = &sink.writer;
    switch (item) {
        .query => |value| {
            var row = value;
            try display_query(scratch, &row, aliases);
            const out = try query_out(scratch, row);
            std.json.Stringify.value(out, JSON_OPTIONS, writer) catch unreachable;
        },
        .group => |value| {
            var out = group_shell(value.group, value.op);
            out.path = try aliases.path(scratch, out.path);
            std.json.Stringify.value(out, JSON_OPTIONS, writer) catch unreachable;
        },
        .symbol => |value| {
            var out = symbol_out(value);
            out.path = try aliases.path(scratch, out.path);
            std.json.Stringify.value(out, JSON_OPTIONS, writer) catch unreachable;
        },
        .range => |value| {
            var out = range_out(value, .with_text);
            out.path = try aliases.path(scratch, out.path);
            std.json.Stringify.value(out, JSON_OPTIONS, writer) catch unreachable;
        },
        inline .rest, .unsearched => |value| {
            var out = value;
            if (!std.mem.eql(u8, out.path, "…")) out.path = try aliases.path(scratch, out.path);
            std.json.Stringify.value(out, JSON_OPTIONS, writer) catch unreachable;
        },
    }
    return @as(usize, @intCast(sink.fullCount())) + 1;
}

fn range_less(_: void, a: Range, b: Range) bool {
    const order = std.mem.order(u8, a.path, b.path);
    if (order != .eq) return order == .lt;
    if (a.first != b.first) return a.first < b.first;
    return a.last < b.last;
}

/// The union of the query rows: group paths in first-seen order, distinct symbols, and ranges
/// without text sorted by path and lines, overlaps merged (a0301b53d `scout_query_collect`).
fn collect(arena: Allocator, packet: *const Packet) Allocator.Error!CollectionOut {
    var paths: std.ArrayList([]const u8) = .empty;
    var symbols: std.ArrayList(Symbol) = .empty;
    var ranges: std.ArrayList(Range) = .empty;
    for (packet.queries.items) |q| {
        for (q.groups.items) |g| {
            if (!has_path(paths.items, g.path)) try paths.append(arena, g.path);
            for (g.symbols.items) |s| {
                if (!has_symbol(symbols.items, s)) try symbols.append(arena, s);
            }
            for (g.ranges.items) |span| {
                if (!has_range(ranges.items, span)) try ranges.append(arena, span);
            }
        }
    }
    std.mem.sort(Range, ranges.items, {}, range_less);
    var merged: std.ArrayList(Range) = .empty;
    for (ranges.items) |span| {
        if (merged.items.len > 0) {
            const previous = &merged.items[merged.items.len - 1];
            if (std.mem.eql(u8, previous.path, span.path) and span.first <= previous.last) {
                previous.last = @max(previous.last, span.last);
                if (!std.mem.eql(u8, previous.name, span.name)) previous.name = "";
                continue;
            }
        }
        try merged.append(arena, span);
    }
    return .{
        .paths = paths.items,
        .symbols = try symbols_out(arena, symbols.items),
        .ranges = try ranges_out(arena, merged.items, .identity),
    };
}

fn has_path(paths: []const []const u8, path: []const u8) bool {
    for (paths) |seen| {
        if (std.mem.eql(u8, seen, path)) return true;
    }
    return false;
}

fn has_symbol(symbols: []const Symbol, s: Symbol) bool {
    for (symbols) |seen| {
        if (seen.first == s.first and seen.last == s.last and
            std.mem.eql(u8, seen.path, s.path) and std.mem.eql(u8, seen.name, s.name)) return true;
    }
    return false;
}

fn has_range(ranges: []const Range, span: Range) bool {
    for (ranges) |seen| {
        if (seen.first == span.first and seen.last == span.last and
            std.mem.eql(u8, seen.path, span.path)) return true;
    }
    return false;
}

fn write_details(
    json: *std.json.Stringify,
    packet: *const Packet,
    queries: []const QueryOut,
    collection: CollectionOut,
    recall: ?[]const u8,
) std.Io.Writer.Error!void {
    try json.beginObject();
    if (packet.investigation) |investigation| {
        try json.objectField("investigation");
        try json.write(investigation);
        if (investigation.mode == .listing) return json.endObject();
    }
    try json.objectField("queries");
    try json.write(queries);
    try json.objectField("collection");
    try json.write(collection);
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
    try json.objectField("partial");
    try json.write(packet.partial);
    try json.objectField("usage");
    try json.write(UsageOut{
        .harness_io_bytes = packet.usage.harness_io_bytes,
        .semantic_io_reserved_bytes = SEMANTIC_IO_RESERVED_BYTES,
        .metadata_entries = packet.usage.metadata_entries,
        .semantic_calls = packet.usage.semantic_calls,
    });
    if (recall) |id| {
        if (packet.investigation == null or id.len > 0) {
            try json.objectField("recall");
            try json.write(id);
        }
    }
    try json.endObject();
}
