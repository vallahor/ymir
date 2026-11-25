//! Walk the admitted tree and aggregate measured source under each folder.
const std = @import("std");
const Allocator = std.mem.Allocator;
const pages = @import("inventory_page.zig");
const external = @import("inventory_external.zig");
const Rules = @import("inventory_rules.zig");
const Context = @import("followup.zig").Context;
const Entry = @import("tree.zig").Entry;
const Options = @import("inventory_controls.zig").Options;
const Value = std.json.Value;
const FOLDERS = std.StaticStringMap(pages.Kind).initComptime(.{
    .{
        "vendor",
        .dependency,
    },
    .{
        "vendored",
        .dependency,
    },
    .{
        "node_modules",
        .dependency,
    },
    .{ "third_party", .dependency },
    .{ "third-party", .dependency },
    .{ "external", .dependency },
    .{ "dist", .generated },
    .{ "build", .generated },
    .{ "target", .generated },
    .{ "__pycache__", .generated },
    .{ "coverage", .generated },
    .{ "generated", .generated },
});
const ROLES = std.StaticStringMap(pages.Role).initComptime(.{
    .{ ".sh", .script },          .{ ".md", .documentation },   .{ ".json", .configuration },
    .{ ".toml", .configuration }, .{ ".yaml", .configuration },
});
const languages = @import("../settings/languages.zig");
const comments = @import("../codemode/file_helpers.zig");
const Frame = struct {
    row: u32,
    entries: []const Entry,
    levels: Rules.Levels,
    at: u32 = 0,
};
pub const Sources = struct {
    base: []const u8 = "",
    bytes: std.StringHashMapUnmanaged([]const u8) = .empty,
};
const Scan = struct {
    sources: *Sources,
    rows: std.ArrayList(pages.Item) = .empty,
    entries_left: u32,
    rules: Rules,
    opts: Options,
    outlines: u32 = 0,
    bytes: u32 = 0,
    partial: bool = false,
    started: std.Io.Timestamp,
    languages: ?languages.Table = null,
};

pub fn page(
    arena: Allocator,
    ctx: *const Context,
    path: []const u8,
    entered: []const u8,
    opts: Options,
    sources: *Sources,
    enrich: bool,
) Allocator.Error!external.Outcome {
    const kind = ctx.tree.kind(path) orelse return .{ .failure = try arena.print(
        "scout needs an existing non-symlink file or " ++
            "directory: {s}",
        .{entered},
    ) };
    const reserved: u32 = 2 * (256 * 1024 + 1) + 3 * (64 * 1024 + 1);
    const budget = ctx.bounds.source_bytes_max;
    const initial = if (enrich) budget -| reserved else budget;
    var s: Scan = .{
        .sources = sources,
        .opts = opts,
        .entries_left = ctx.bounds.entries_max,
        .rules = .{ .source_left = initial },
        .started = .now(
            ctx.io,
            .awake,
        ),
    };
    const base = if (kind == .file) std.fs.path.dirname(path) orelse "." else path;
    const shown = if (kind == .file) std.fs.path.dirname(entered) orelse "" else entered;
    sources.base = base;
    const above = try s.rules.above(arena, ctx.tree, base);
    try s.rows.append(arena, .{ .path = "", .kind = .directory });
    if (kind == .file) {
        const row = try file(arena, ctx, &s, base, shown, std.fs.path.basename(path), 1);
        try s.rows.append(arena, row);
        try add(arena, &s.rows.items[0], row);
    } else {
        var stack: [65]Frame = undefined;
        stack[0] = try frame(arena, ctx, &s, base, 0, above);
        var len: usize = 1;
        while (len > 0) {
            if (s.started.untilNow(ctx.io, .awake).toMilliseconds() >= 15000) {
                s.partial = true;
                break;
            }
            const f = &stack[len - 1];
            if (f.at == f.entries.len) {
                len -= 1;
                if (len > 0) try add(arena, &s.rows.items[stack[len - 1].row], s.rows.items[f.row]);
                continue;
            }
            const e = f.entries[f.at];
            f.at += 1;
            if (std.mem.eql(u8, e.name, ".git")) continue;
            const rel = try Rules.join(arena, s.rows.items[f.row].path, e.name);
            const full = try Rules.join(arena, base, rel);
            if ((try ctx.tree.denied(arena, full)).len != 0) {
                s.partial = true;
                continue;
            }
            // A path no ignore rule decides is left out when its name is hidden.
            const decided = s.rules.ignore.decision(f.levels, full, e.kind == .directory);
            const ignored = decided orelse (e.name.len > 0 and e.name[0] == '.');
            if (e.kind == .file) {
                if (ignored) continue;
                const row = try file(arena, ctx, &s, base, shown, rel, @intCast(len));
                try add(arena, &s.rows.items[f.row], row);
                try s.rows.append(arena, row);
                continue;
            }
            s.rows.items[f.row].directories += 1;
            const normal = FOLDERS.get(e.name) orelse .directory;
            const folder: pages.Kind = if (ignored) .ignored else normal;
            const index: u32 = @intCast(s.rows.items.len);
            try s.rows.append(arena, .{ .path = rel, .kind = folder, .depth = @intCast(len) });
            if (folder != .directory) continue;
            if (len == stack.len) {
                s.rows.items[index].@"error" = "scan depth limit";
                s.partial = true;
                continue;
            }
            stack[len] = try frame(arena, ctx, &s, full, index, f.levels);
            len += 1;
        }
    }
    const root = s.rows.items[0];
    var p: pages.Page = .{
        .stage = if (opts.mode == .tree) .@"bounded-tree" else .@"tree-sitter",
        .path = shown,
        .mode = opts.mode,
        .depth = opts.depth,
        .offset = opts.offset,
        .limit = opts.limit,
        .continued = opts.offset > 0,
        .note = if (kind == .file) try arena.print("file scope: {s}; row paths relative to {s}; " ++
            pages.BACKEND_NOTE, .{
            entered,
            shown,
        }) else pages.BACKEND_NOTE,
        .counts = .{
            .files = root.files,
            .directories = root.directories,
            .lines = root.lines,
            .measured_files = root.measured_files,
            .languages = root.languages orelse .{ .object = .empty },
        },
        .scan_partial = s.partial or s.rules.partial,
    };
    var n: usize = 0;
    for (s.rows.items[1..]) |row| {
        if (row.depth > opts.depth) continue;
        s.rows.items[n] = row;
        if (row.kind == .directory) {
            s.rows.items[n].description_basis = .grounded;
            s.rows.items[n].description = try arena.print(
                "bounded subtree: {d} files, {d} folders; {d} " ++
                    "measured text files",
                .{
                    row.files,
                    row.directories,
                    row.measured_files,
                },
            );
        }
        n += 1;
    }
    const rows = s.rows.items[0..n];
    std.mem.sort(pages.Item, rows, {}, before_row);
    p.retrieval = .{
        .backend = pages.BACKEND,
        .outline_candidates = s.outlines,
        .source_bytes = s.bytes,
        .io_bytes = initial - s.rules.source_left,
        .measured_files = root.measured_files,
        .source_stop = if (p.scan_partial)
            "partial scan/admission"
        else if (root.files == root.measured_files)
            "complete measured source"
        else
            "unmeasured source (size/budget/binary/read limits)",
        .selection_stop = if (n > 32) "candidate cap" else "no additional candidates",
        .relation_stop = "not requested",
    };
    const calls = try arena.alloc([]const u8, 1);
    const start = @min(opts.offset, n);
    const next_read = if (start < n) rows[start].next_read else null;
    calls[0] = next_read orelse try arena.print(
        "grep{{path={f},pattern=\"\"}}",
        .{std.json.fmt(
            entered,
            .{},
        )},
    );
    p.next_calls = calls;
    for (start..@min(n, start + opts.limit)) |i| {
        p.items = rows[start .. i + 1];
        continuation(&p, entered, i + 1, n);
        const fits = while (true) {
            try pages.render(arena, &p);
            if (try pages.fits(p, pages.FRAME_RESERVE + pages.NAVIGATION_RESERVE)) break true;
            if (i != start) break false;
            const row = &rows[start];
            if (row.evidence != null) {
                row.evidence = null;
                continue;
            }
            const symbols = row.symbols orelse break false;
            if (symbols.len == 0) break false;
            row.symbols = if (symbols.len == 1) null else symbols[0 .. symbols.len - 1];
            row.more_symbols += 1;
            const name = try Rules.join(arena, shown, row.path);
            row.outline = try arena.print(
                "read{{path={f},outline=true}}",
                .{std.json.fmt(
                    name,
                    .{},
                )},
            );
        };
        if (fits) continue;
        if (i == start) return .{
            .failure = "scout row cannot be shown; narrow path/focus or read its outline",
        };
        p.items = rows[start..i];
        continuation(&p, entered, i, n);
        break;
    }
    try pages.render(arena, &p);
    return .{ .page = p };
}

fn continuation(p: *pages.Page, path: []const u8, end: usize, total: usize) void {
    p.more = end < total;
    p.next = if (p.more) .{
        .offset = @intCast(end),
        .mode = @tagName(p.mode),
        .limit = p.limit,
        .depth = p.depth,
        .path = path,
    } else .{};
}
fn frame(
    arena: Allocator,
    ctx: *const Context,
    s: *Scan,
    full: []const u8,
    row: u32,
    parent: Rules.Levels,
) Allocator.Error!Frame {
    const levels = try s.rules.enter(arena, ctx.tree, full, parent);
    const listing = try ctx.tree.list(arena, full, s.entries_left);
    s.partial = s.partial or listing.cut;
    s.entries_left -|= listing.examined;
    const entries = try arena.dupe(Entry, listing.entries);
    std.mem.sort(Entry, entries, {}, before_entry);
    return .{ .row = row, .levels = levels, .entries = entries };
}
fn before_entry(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}
fn before_row(_: void, a: pages.Item, b: pages.Item) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}
fn file(
    arena: Allocator,
    ctx: *const Context,
    s: *Scan,
    base: []const u8,
    shown: []const u8,
    rel: []const u8,
    depth: u8,
) Allocator.Error!pages.Item {
    const path = try Rules.join(arena, base, rel);
    const call = try arena.print(
        "read{{path={f},outline=true}}",
        .{std.json.fmt(
            try Rules.join(
                arena,
                shown,
                rel,
            ),
            .{},
        )},
    );
    var row: pages.Item = .{
        .kind = .file,
        .path = rel,
        .depth = depth,
        .files = 1,
        .outline = call,
        .next_read = call,
        .description_basis = .inferred,
        .description = "path candidate; responsibility not established",
    };
    const fallback = @import("line_finder.zig").language_of(path);
    row.language = ctx.finder.language(path) orelse if (fallback) |lang| @tagName(lang) else null;
    if (row.language) |lang| {
        row.languages = .{ .object = .empty };
        try row.languages.?.object.put(arena, lang, .{ .integer = 1 });
    }
    const size = external.size(ctx.tree, path);
    row.bytes = size orelse 0;
    const max = @min(ctx.bounds.file_bytes_max, s.rules.source_left -| 1);
    const body = if (s.rules.source_left > 0 and row.bytes <= max)
        try ctx.tree.read(arena, path, max)
    else
        @import("tree.zig").Read{ .too_big = true };
    if (body.too_big) {
        row.@"error" = "source size/budget limit; definitions unknown";
        s.partial = true;
    } else if (body.missing) {
        row.@"error" = "source changed or unavailable";
    } else {
        const data = body.data;
        s.rules.source_left -= @intCast(data.len);
        if (size == null) row.bytes = data.len;
        if (std.mem.findScalar(u8, data[0..@min(8000, data.len)], 0) != null) {
            row.@"error" = "binary file; definitions unknown";
        } else {
            row.lines = @intCast(std.mem.count(u8, data, "\n") +
                @intFromBool(data.len > 0 and data[data.len - 1] != '\n'));
            row.measured_files = 1;
            if (s.opts.mode == .definitions and data.len <= 256 * 1024)
                try s.sources.bytes.put(arena, rel, data);
            s.bytes += @intCast(data.len);
            if (try generated(arena, s, rel, data)) {
                row.kind = .generated;
                row.description = null;
                row.description_basis = null;
                row.next_read = null;
                if (s.opts.mode == .definitions) row.outline = null;
                return row;
            }
            row.role = if (std.mem.find(u8, rel, "test") != null)
                .@"test"
            else
                ROLES.get(std.fs.path.extension(rel));
            if (s.opts.mode == .definitions and depth <= s.opts.depth) {
                s.outlines += 1;
                try @import("inventory_defs.zig").fill(
                    arena,
                    ctx.finder,
                    &row,
                    path,
                    data,
                    try Rules.join(
                        arena,
                        shown,
                        rel,
                    ),
                );
            }
        }
    }
    return row;
}
fn generated(
    arena: Allocator,
    scan: *Scan,
    path: []const u8,
    data: []const u8,
) Allocator.Error!bool {
    const head = data[0..@min(8000, data.len)];
    if (std.ascii.findIgnoreCase(head, "do not edit") == null) return false;
    if (scan.languages == null) scan.languages = try languages.merge(arena, &.{});
    const syntax = try comments.comment_of(arena, &scan.languages.?, path);
    const open = syntax.block[0];
    const close = if (syntax.block[2].len > 0) syntax.block[2] else syntax.block[1];
    var block = false;
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, std.ascii.whitespace[0..]);
        if (line.len == 0 or std.mem.startsWith(u8, line, "#!")) continue;
        if (open.len != 0 and std.mem.startsWith(u8, line, open)) {
            block = true;
            line = line[open.len..];
        } else if (!block) {
            if (syntax.line.len == 0 or !std.mem.startsWith(u8, line, syntax.line)) break;
            line = line[syntax.line.len..];
        }
        const end = if (close.len > 0) std.mem.find(u8, line, close) else null;
        if (block) if (end) |i| {
            line = line[0..i];
            block = false;
        };
        line = std.mem.trim(u8, line, std.ascii.whitespace[0..]);
        if (block and std.mem.startsWith(u8, line, "*")) {
            line = std.mem.trimStart(u8, line[1..], std.ascii.whitespace[0..]);
        }
        for ([_][]const u8{
            "code generated",
            "generated",
            "auto-generated",
            "automatically generated",
        }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(line, prefix) and
                std.ascii.findIgnoreCase(line, "do not edit") != null) return true;
        }
        if (end != null) break;
    }
    return false;
}

fn add(arena: Allocator, parent: *pages.Item, child: pages.Item) Allocator.Error!void {
    parent.files += child.files;
    parent.directories += child.directories;
    parent.lines += child.lines;
    parent.measured_files += child.measured_files;
    if (child.languages) |langs| {
        if (parent.languages == null) parent.languages = .{ .object = .empty };
        for (langs.object.keys(), langs.object.values()) |name, count| {
            const slot = try parent.languages.?.object.getOrPut(arena, name);
            if (!slot.found_existing) slot.value_ptr.* = .{ .integer = 0 };
            slot.value_ptr.integer += count.integer;
        }
    }
}
