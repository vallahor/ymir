//! Distinguish a missing server from a lookup that has not run.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Table = @import("../settings/languages.zig").Table;
const config = @import("../lsp/config.zig");
const pages = @import("inventory_page.zig");
const Rules = @import("inventory_rules.zig");
const Tree = @import("tree.zig").Tree;
const FILES_MAX = 2;
const NO_TARGETS = "; rejected targets 0; omitted returned targets 0; bounds: 2 seeds, " ++
    "4 requests, 8 targets/request, 4 edges; unqueried relations unknown; page limit omitted 0; " ++
    "targets outside scanned measured source files not admitted, remain unknown";

pub fn append(
    arena: Allocator,
    tree: Tree,
    sources: *const @import("inventory_local.zig").Sources,
    table: ?*const Table,
    client: ?*@import("../lsp/client.zig").Client,
    page: *pages.Page,
) Allocator.Error!void {
    if (page.mode == .tree or page.items.len == 0) return;
    if (client) |receiver| {
        const io = receiver.options.io;
        io.checkCancel() catch |err| switch (err) {
            error.Canceled => {
                io.recancel();
                page.lsp = &.{.{ .status = .cancelled, .detail = "exploration cancelled" }};
                return;
            },
        };
    }
    const settings = table orelse {
        page.lsp = &.{.{
            .status = .unavailable,
            .detail = "no native LSP callback; lexical evidence only",
        }};
        return;
    };
    var entries: std.ArrayList(pages.Lsp) = .empty;
    var edges: std.ArrayList(pages.Relation) = .empty;
    const base = sources.base;
    const deadline = if (client) |c| c.options.clock.monotonic_ns() +| c.options.scout_ns else 0;
    const locked = if (client) |c| c.mutex.tryLock() else false;
    defer if (locked) client.?.mutex.unlock(client.?.options.io);
    for (page.items) |row| {
        if (row.kind != .file) continue;
        if (entries.items.len == FILES_MAX) break;
        const path = try Rules.join(arena, base, row.path);
        const full = try @import("tree.zig").canonical(arena, tree.checkout, path);
        const quoted = std.json.fmt(full, .{});
        var entry: pages.Lsp = .{
            .path = row.path,
            .status = .unavailable,
            .detail = "source was not admitted as readable text; LSP skipped",
            .recovery = try arena.print("read{{path={f},outline=true}}; retry " ++
                "lsp{{action=\"symbols\",path={f}}} after checking " ++
                "Settings → Code checks", .{
                quoted,
                quoted,
            }),
        };
        if (client != null and client.?.options.clock.monotonic_ns() >= deadline) {
            entry.status = .timeout;
            entry.detail = "exploration deadline reached";
        } else if (row.measured_files == 1) {
            if ((try tree.denied(arena, path)).len != 0 or tree.kind(path) != .file) {
                entry.status = .blocked;
                entry.detail = "source not admitted by scope/read policy or not " ++
                    "bounded regular source";
                try entries.append(arena, entry);
                continue;
            }
            if (client != null and !locked) {
                entry.status = .busy;
                entry.detail = "language server is in use; bounded scout did not wait";
                try entries.append(arena, entry);
                continue;
            }
            const configured = if (client) |receiver|
                try config.candidates_with_checks(
                    arena,
                    receiver.options.io,
                    receiver.options.checks_files,
                    settings,
                    path,
                )
            else
                try config.candidates(arena, settings, path);
            if (configured.len == 0) {
                entry.detail = "no configured language server for this file";
                entry.relation_status = if (row.symbols == null) .skipped else .unavailable;
                entry.relation_detail = if (row.symbols == null)
                    "no selected source declaration or page relation limit reached; " ++
                        "unqueried relations unknown"
                else
                    NO_TARGETS;
            } else if (client) |c| {
                if (sources.bytes.get(row.path)) |bytes| {
                    try @import("inventory_server.zig").fill(arena, c, settings, .{
                        .root = try @import("tree.zig").canonical(arena, tree.checkout, base),
                        .path = full,
                        .bytes = bytes,
                    }, sources, tree, row, &entry, &edges, deadline);
                } else {
                    entry.status = .blocked;
                    entry.detail = "source not admitted by scope/read policy or not " ++
                        "bounded regular source";
                }
            } else {
                entry.detail = "configured language server not queried; lexical evidence only";
            }
        }
        try entries.append(arena, entry);
    }
    if (entries.items.len != 0) page.lsp = entries.items;
    if (edges.items.len != 0) page.relations = edges.items;
}
