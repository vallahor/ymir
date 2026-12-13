//! Declarations and source excerpts from one measured file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Finder = @import("finder.zig");
const pages = @import("inventory_page.zig");
const UNKNOWN = "no recognized installed grammar for this path; no tree-sitter outline; " ++
    "use text/path navigation";
const SYMBOLS_MAX = 12;
const EXCERPTS_MAX = 3;
const EXCERPT_BYTES = 480;

pub fn fill(
    arena: Allocator,
    finder: Finder,
    row: *pages.Item,
    path: []const u8,
    data: []const u8,
    shown: []const u8,
) Allocator.Error!void {
    const outline = row.outline;
    row.outline = null;
    if (!finder.knows(path)) {
        row.@"error" = UNKNOWN;
        return;
    }
    const defs = try finder.defs_with_metadata(arena, path, data) orelse {
        row.@"error" = finder.missing_install(path) orelse finder.note(path) orelse UNKNOWN;
        return;
    };
    var kept: std.ArrayList(pages.Symbol) = .empty;
    for (defs) |d| {
        if (d.kind == .constant or d.kind == .variable) continue;
        if (d.depth > 0 and !(d.depth == 1 and d.kind == .method)) continue;
        if (kept.items.len == SYMBOLS_MAX) {
            row.more_symbols += 1;
            continue;
        }
        const signature = if (d.signature.len <= 160) d.signature else try arena.print(
            "{s}…",
            .{d.signature[0..160]},
        );
        var name = d.name;
        if (d.kind == .method and d.depth == 1 and d.parent.len > 0) {
            const prefix = try arena.print("{s}.", .{d.parent});
            if (!std.mem.startsWith(u8, name, prefix)) {
                name = try std.mem.concat(arena, u8, &.{ prefix, name });
            }
        }
        try kept.append(arena, .{
            .name = name,
            .kind = d.kind,
            .line = d.first,
            .last = d.last,
            .signature = signature,
        });
    }
    if (row.more_symbols > 0) row.outline = outline;
    if (kept.items.len == 0) return;
    row.symbols = kept.items;
    const lines = try @import("line_finder.zig").split_lines(arena, data);
    var evidence: std.ArrayList(pages.Evidence) = .empty;
    var roles: std.EnumSet(pages.Role) = .empty;
    for ([_]bool{ true, false }) |diverse| {
        next: for (kept.items) |sym| {
            if (evidence.items.len == EXCERPTS_MAX) break;
            if (sym.line == 0 or sym.line > lines.len) continue;
            const role = symbol_role(sym, row.path);
            if (diverse and roles.contains(role)) continue;
            for (evidence.items) |old| if (old.line == sym.line) continue :next;
            roles.insert(role);
            const last = @max(sym.line, @min(lines.len, sym.line + 4, sym.last));
            const excerpt = try std.mem.join(arena, "\n", lines[sym.line - 1 .. last]);
            const cut = excerpt.len > EXCERPT_BYTES;
            const bytes = excerpt[0..@min(EXCERPT_BYTES, excerpt.len)];
            try evidence.append(
                arena,
                .{
                    .text = bytes,
                    .line = sym.line,
                    .last = if (cut) sym.line + @as(u32, @intCast(std.mem.count(
                        u8,
                        bytes,
                        "\n",
                    ))) else @intCast(last),
                    .truncated = cut,
                    .basis = try arena.print(
                        "source; {t} role inferred",
                        .{role},
                    ),
                },
            );
        }
    }
    const first = kept.items[0];
    row.role = row.role orelse symbol_role(first, row.path);
    if (evidence.items.len == 0) return;
    row.evidence = evidence.items;
    row.description_basis = .grounded;
    row.description = try arena.print(
        "declares {t} {s} at {d}-{d}; {t} role inferred",
        .{
            first.kind,
            first.name,
            first.line,
            first.last,
            row.role.?,
        },
    );
    const first_line = evidence.items[0].line;
    row.next_read = try arena.print(
        "read{{path={f},lines={{{d},{d}}}}}",
        .{
            std.json.fmt(shown, .{}),
            first_line,
            first_line + 159,
        },
    );
}

fn symbol_role(s: pages.Symbol, path: []const u8) pages.Role {
    if (std.mem.startsWith(u8, s.name, "test_") or std.mem.find(u8, path, "test") != null)
        return .@"test";
    if (std.mem.eql(u8, s.name, "main") or std.mem.eql(u8, s.name, "init") or
        std.mem.startsWith(u8, s.name, "run_") or std.mem.startsWith(u8, s.name, "tool_") or
        std.mem.endsWith(u8, s.name, "_run") or std.mem.endsWith(u8, s.name, "_receive"))
        return .entry;
    return switch (s.kind) {
        .class, .@"struct", .interface, .type, .@"enum" => .type,
        .function,
        .method,
        .procedure,
        .constant,
        .@"test",
        .module,
        .macro,
        .heading,
        .@"union",
        .variable,
        .section,
        => .implementation,
    };
}
