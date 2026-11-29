//! The data and text of a bounded inventory page.
const std = @import("std");
const Finder = @import("finder.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const Mode = @import("inventory_controls.zig").Mode;
const Value = std.json.Value;

// model-visible label, fixed by parity with the pinned output; it names no implementation
pub const BACKEND = "odin";
pub const BACKEND_NOTE = "candidate backend: Odin guarded scan; fff bypassed (cold git-root " ++
    "indexing; warm live search lacks admitted-input/cancel bounds); rg bypassed (runner lacks " ++
    "admitted-input/time/output bounds); neither accelerator attempted";
pub const COVERAGE = "bounded source coverage; ignored/dependency/generated subtrees excluded; " ++
    "unmeasured lines and unavailable definitions are unknown";
pub const END = "[end of selected rows; narrow path/focus or read{path=...,outline=true} " ++
    "for precise detail]\n";
pub const ENCODE: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
pub const Counts = struct {
    files: u32 = 0,
    directories: u32 = 0,
    lines: u32 = 0,
    measured_files: u32 = 0,
    languages: Value = .{ .object = .empty },
};
pub const Kind = enum { file, directory, ignored, dependency, generated };
pub const Role = enum {
    documentation,
    configuration,
    entry,
    implementation,
    script,
    @"test",
    type,
};
pub const Basis = enum { inferred, grounded };
pub const Symbol = struct {
    name: []const u8,
    kind: Finder.DefKind,
    signature: []const u8,
    line: u32,
    last: u32,
};
pub const Evidence = struct {
    line: u32,
    last: u32,
    text: []const u8,
    basis: []const u8,
    truncated: bool = false,
};
pub const Item = struct {
    path: []const u8,
    kind: Kind,
    depth: u8 = 0,
    bytes: u64 = 0,
    files: u32 = 0,
    directories: u32 = 0,
    lines: u32 = 0,
    measured_files: u32 = 0,
    languages: ?Value = null,
    language: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    symbols: ?[]const Symbol = null,
    outline: ?[]const u8 = null,
    more_symbols: u32 = 0,
    role: ?Role = null,
    description: ?[]const u8 = null,
    description_basis: ?Basis = null,
    next_read: ?[]const u8 = null,
    evidence: ?[]const Evidence = null,
};
pub const Retrieval = struct {
    backend: []const u8 = "",
    source_bytes: u32 = 0,
    measured_files: u32 = 0,
    io_bytes: u32 = 0,
    outline_candidates: u32 = 0,
    relation_seeds: u32 = 0,
    relation_candidates: u32 = 0,
    relation_edges: u32 = 0,
    source_stop: []const u8 = "",
    selection_stop: []const u8 = "",
    relation_stop: []const u8 = "",
};
pub const Next = struct {
    path: []const u8 = "",
    focus: []const u8 = "",
    mode: []const u8 = "",
    depth: u8 = 0,
    offset: u32 = 0,
    limit: u32 = 0,
};
pub const ServerSymbol = struct { name: []const u8, kind: []const u8, line: u32, last: u32 };
pub const Relation = struct {
    path: []const u8,
    line: u32,
    last: u32,
    column: u32,
    target_path: []const u8,
    target_line: u32,
    target_last: u32,
    target_column: u32,
    kind: enum { definition, references },
    basis: []const u8 = "LSP confirmed",
};
pub const Status = enum {
    cancelled,
    unavailable,
    busy,
    timeout,
    blocked,
    startup,
    @"error",
    empty,
    recovery,
    confirmed,
    skipped,
};
pub const Lsp = struct {
    path: []const u8 = "",
    status: Status,
    detail: []const u8,
    recovery: []const u8 = "",
    definitions: ?[]const ServerSymbol = null,
    relation_status: ?Status = null,
    relation_detail: ?[]const u8 = null,
};
pub const Page = struct {
    retrieval: Retrieval = .{},
    lsp: ?[]const Lsp = null,
    relations: ?[]const Relation = null,
    path: []const u8,
    depth: u8 = 0,
    counts: Counts = .{},
    items: []const Item = &.{},
    more: bool = false,
    scan_partial: bool = false,
    continued: bool = false,
    text: []const u8 = "",
    mode: Mode,
    focus: []const u8 = "",
    coverage: []const u8 = COVERAGE,
    offset: u32 = 0,
    limit: u32,
    next: Next = .{},
    stage: enum { @"bounded-tree", @"tree-sitter", inventory },
    next_calls: []const []const u8 = &.{},
    note: ?[]const u8 = null,
};

pub const FRAME_RESERVE = 128;
pub const NAVIGATION_RESERVE = 1024;
const OUTPUT_BYTES_MAX = 12 * 1024;

pub fn fits(page: Page, reserve: usize) Allocator.Error!bool {
    if (page.text.len + reserve > OUTPUT_BYTES_MAX) return false;
    var sink: std.Io.Writer.Discarding = .init(&.{});
    std.json.Stringify.value(page, ENCODE, &sink.writer) catch return error.OutOfMemory;
    return sink.count + sink.writer.end + reserve <= OUTPUT_BYTES_MAX;
}

pub fn render(arena: Allocator, page: *Page) Allocator.Error!void {
    var out: Writer.Allocating = .init(arena);
    try write_page(arena, &out.writer, page);
    page.text = out.written();
}

fn write_page(arena: Allocator, w: *Writer, p: *const Page) Allocator.Error!void {
    write_rows(arena, w, p) catch return error.OutOfMemory;
}

fn write_rows(arena: Allocator, w: *Writer, p: *const Page) (Allocator.Error || Writer.Error)!void {
    try w.print("[answer stage: {t}]\n", .{p.stage});
    if (p.note) |note| try w.print("[{s}]\n", .{note});
    const r = p.retrieval;
    if (r.backend.len > 0) try w.print("[retrieval {s}: {d} source bytes/{d} measured files; " ++
        "{d} IO bytes; {d} outline candidates; relations {d} seeds/{d} candidates/{d} edges; " ++
        "stops: {s}; {s}; {s}]\n", .{
        r.backend,
        r.source_bytes,
        r.measured_files,
        r.io_bytes,
        r.outline_candidates,
        r.relation_seeds,
        r.relation_candidates,
        r.relation_edges,
        r.source_stop,
        r.selection_stop,
        r.relation_stop,
    });
    if (p.scan_partial) try w.writeAll("[partial scan: entry/depth/IO/ignore limit or read " ++
        "blocked; denied metadata omitted; offset pages only retained rows, NOT unscanned " ++
        "entries; narrow path for more coverage]\n");
    if (p.relations) |edges| for (edges) |e| {
        try w.print("[relation {s}:{d}-{d} -> {s}:{d}-{d}; {t}; {s}]\n", .{
            e.path, e.line, e.last, e.target_path, e.target_line, e.target_last, e.kind, e.basis,
        });
    };
    if (p.lsp) |rows| for (rows) |row| {
        try w.print(
            "[LSP {s}: {t}; {s}; {s}]\n",
            .{
                row.path,
                row.status,
                row.detail,
                row.recovery,
            },
        );
        if (row.relation_status) |s| try w.print("  [navigation {t}: {s}]\n", .{
            s, row.relation_detail orelse "",
        });
        if (row.definitions) |defs| for (defs) |d| {
            try w.print("  {s}:{d}-{d} {s} {s}\n", .{ row.path, d.line, d.last, d.kind, d.name });
        };
    };
    if (p.items.len == 0) for (p.next_calls) |call| try w.print("[next: {s}]\n", .{call});
    for (p.items) |row| try write_row(arena, w, row, p.mode);
    const c = p.counts;
    if (!p.continued) {
        try w.print("{s}: {d} files, {d} folders; {d} lines in {d} measured text files " ++
            "(summarized subtrees excluded)\n", .{
            p.path,
            c.files,
            c.directories,
            c.lines,
            c.measured_files,
        });
        try write_languages(arena, w, c.languages, "Languages (files): ", "\n");
    }
    if (c.measured_files < c.files) try w.writeAll(PARTIAL_LINES ++ "\n");
    try w.print("[{s}]\n", .{p.coverage});
    if (p.more) {
        try w.print("[more: scout {f}]\n", .{std.json.fmt(p.next, .{})});
    } else try w.writeAll(END);
}

const PARTIAL_LINES = "[partial line coverage: unmeasured lines unknown]";
fn write_row(
    arena: Allocator,
    w: *Writer,
    i: Item,
    mode: Mode,
) (Allocator.Error || Writer.Error)!void {
    try w.writeAll(i.path);
    if (i.kind == .directory) {
        try w.writeByte('/');
        if (mode == .tree) try w.print(
            " ({d} files, {d} folders; {d} lines/{d} measured " ++
                "files)",
            .{
                i.files,
                i.directories,
                i.lines,
                i.measured_files,
            },
        );
        if (i.measured_files < i.files) try w.writeAll(" " ++ PARTIAL_LINES);
        if (i.languages) |langs| try write_languages(arena, w, langs, " [", "]");
    } else if (i.kind != .file and i.files == 0) {
        try w.print("/ [{t}: contents not scanned]", .{i.kind});
    } else {
        if (mode == .tree) {
            try w.print(" ({d} bytes; ", .{i.bytes});
            if (i.measured_files == 1) try w.print(
                "{d} lines)",
                .{i.lines},
            ) else try w.writeAll("lines unknown)");
        } else if (i.measured_files != 1) try w.writeAll(" [lines unknown]");
        try w.print(" {s}", .{i.language orelse ""});
        if (i.kind == .generated) try w.writeAll(" [generated]");
    }
    if (i.@"error") |reason| try w.print(" [{s}]", .{reason});
    if (i.description) |desc| try w.print(" [{t}: {s}]", .{ i.description_basis.?, desc });
    try w.writeByte('\n');
    if (i.symbols) |symbols| for (symbols) |s| {
        try w.print("  {d}-{d} {t} {s}\n", .{ s.line, s.last, s.kind, s.name });
    };
    if (i.evidence) |entries| for (entries) |e| {
        try w.print(
            "  {d}-{d} [{s}{s}] {s}\n",
            .{
                e.line,
                e.last,
                e.basis,
                if (e.truncated) "; excerpt truncated" else "",
                e.text,
            },
        );
    };
    if (i.next_read) |call| try w.print("  [next: {s}]\n", .{call});
    if (i.outline) |call| try w.print(
        "  [{d} more/omitted symbols: {s}]\n",
        .{
            i.more_symbols,
            call,
        },
    );
}

fn write_languages(
    arena: Allocator,
    w: *Writer,
    langs: Value,
    head: []const u8,
    end: []const u8,
) (Allocator.Error || Writer.Error)!void {
    if (langs.object.count() == 0) return;
    const names = try arena.dupe([]const u8, langs.object.keys());
    std.mem.sort([]const u8, names, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.before);
    try w.writeAll(head);
    for (names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{s} {d}", .{ name, langs.object.get(name).?.integer });
    }
    try w.writeAll(end);
}
