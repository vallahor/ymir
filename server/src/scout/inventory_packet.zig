//! Build the selected inventory page and preserve every root in its continuation.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Context = @import("followup.zig").Context;
const controls = @import("inventory_controls.zig");
const pages = @import("inventory_page.zig");
const external = @import("inventory_external.zig");
const local = @import("inventory_local.zig");
const Ready = struct { encoded: []const u8, text: []const u8 };
pub const Outcome = union(enum) { ready: Ready, failure: []const u8 };

pub fn blocked(
    arena: Allocator,
    tree: @import("tree.zig").Tree,
    roots: []const []const u8,
) Allocator.Error!?[]const u8 {
    for (roots) |root| {
        const reason = try tree.denied(arena, root);
        if (reason.len != 0) return try arena.print("scout blocked: {s}", .{reason});
        if (std.fs.path.isAbsolute(root) and tree.read_scope == null)
            return "external source requires read_scope";
    }
    return null;
}

pub fn make(
    arena: Allocator,
    ctx: *const Context,
    request: Value,
    roots: []const []const u8,
    options: controls.Options,
    settings: ?*const @import("../settings/languages.zig").Table,
    client: ?*@import("../lsp/client.zig").Client,
) Allocator.Error!Outcome {
    // Check before a filesystem cancellation can look like a missing root or an empty scan.
    ctx.io.checkCancel() catch |err| switch (err) {
        error.Canceled => {
            ctx.io.recancel();
            return .{ .failure = "scout cancelled" };
        },
    };
    const multi = request.object.get("paths") != null;
    const selected = if (multi) options.offset / controls.ROOT_STRIDE else 0;
    if (selected >= roots.len) return .{ .failure = "offset exceeds selected roots" };
    const names = try controls.entered_roots(arena, request);
    var opts = options;
    if (multi) opts.offset %= controls.ROOT_STRIDE;
    var sources: local.Sources = .{};
    const result = if (std.fs.path.isAbsolute(roots[selected]))
        try external.page(
            arena,
            ctx.tree,
            roots[selected],
            names[selected],
            opts,
            ctx.bounds.entries_max,
            external.BYTES_MAX,
        )
    else
        try local.page(
            arena,
            ctx,
            roots[selected],
            names[selected],
            opts,
            &sources,
            settings != null and opts.mode == .definitions,
        );
    var page = switch (result) {
        .failure => |reason| return .{ .failure = reason },
        .page => |p| p,
    };
    if (opts.mode == .definitions and !std.fs.path.isAbsolute(roots[selected])) {
        try @import("inventory_navigation.zig").append(
            arena,
            ctx.tree,
            &sources,
            settings,
            client,
            &page,
        );
        try pages.render(arena, &page);
        if (!try pages.fits(page, pages.FRAME_RESERVE)) {
            if (page.lsp) |entries| {
                const reduced = try arena.dupe(pages.Lsp, entries);
                for (reduced) |*entry| {
                    entry.definitions = null;
                    entry.detail = "detail omitted by output bound; status retained";
                    entry.recovery = "use lsp on this path for detail";
                }
                page.lsp = reduced;
                try pages.render(arena, &page);
            }
            if (!try pages.fits(page, pages.FRAME_RESERVE)) return .{
                .failure = "scout metadata exceeds output limit; narrow path/focus",
            };
        }
    }
    const encoded = try std.json.Stringify.valueAlloc(arena, page, pages.ENCODE);
    if (!multi) return bounded(page.text, encoded, ctx.bounds.packet_bytes_max, opts.json);
    var value = try decode(arena, encoded);
    try value.object.put(arena, "paths", request.object.get("paths").?);
    var body: std.Io.Writer.Allocating = .init(arena);
    const w = &body.writer;
    const start = std.mem.findLast(u8, page.text, "[more: scout ");
    if (start) |i| {
        const end = std.mem.findScalarPos(u8, page.text, i, '\n') orelse page.text.len - 1;
        w.writeAll(page.text[0..i]) catch return error.OutOfMemory;
        w.writeAll(page.text[end + 1 ..]) catch return error.OutOfMemory;
    } else w.writeAll(page.text) catch return error.OutOfMemory;
    var inventories: std.json.Array = .init(arena);
    for (roots, names, 0..) |root, name, i| {
        if (i == selected or !std.fs.path.isAbsolute(root)) continue;
        const extra = try external.page(
            arena,
            ctx.tree,
            root,
            name,
            .{ .limit = 8 },
            ctx.bounds.entries_max,
            external.BYTES_MAX,
        );
        const inv = switch (extra) {
            .page => |p| p,
            .failure => |reason| return .{ .failure = reason },
        };
        try inventories.append(try decode(
            arena,
            try std.json.Stringify.valueAlloc(
                arena,
                inv,
                pages.ENCODE,
            ),
        ));
        w.print("\n{s}", .{inv.text}) catch return error.OutOfMemory;
    }
    if (inventories.items.len > 0)
        try value.object.put(arena, "inventories", .{ .array = inventories });
    const more = page.more or selected + 1 < roots.len;
    try value.object.put(arena, "more", .{ .bool = more });
    if (more) {
        var next: Value = .{ .object = try request.object.clone(arena) };
        _ = next.object.orderedRemove("watch");
        _ = next.object.orderedRemove("json");
        const cursor = if (page.more)
            selected * controls.ROOT_STRIDE + page.next.offset
        else
            (selected + 1) * controls.ROOT_STRIDE;
        try next.object.put(arena, "offset", .{ .integer = cursor });
        try value.object.put(arena, "next", next);
        w.print("\n[multi-scope continuation: scout {f}]\n", .{std.json.fmt(next, .{})}) catch
            return error.OutOfMemory;
    } else _ = value.object.orderedRemove("next");
    const text = body.written();
    try value.object.put(arena, "text", .{ .string = text });
    return bounded(
        text,
        try std.json.Stringify.valueAlloc(
            arena,
            value,
            .{},
        ),
        ctx.bounds.packet_bytes_max,
        opts.json,
    );
}

fn bounded(text: []const u8, encoded: []const u8, max: u32, json: bool) Outcome {
    if (text.len > max or (json and encoded.len > max))
        return .{ .failure = "scout packet exceeds output bound; narrow scopes" };
    return .{ .ready = .{ .encoded = encoded, .text = text } };
}

fn decode(arena: Allocator, encoded: []const u8) Allocator.Error!Value {
    return std.json.parseFromSliceLeaky(Value, arena, encoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // Encoded by Stringify in this call.
    };
}
