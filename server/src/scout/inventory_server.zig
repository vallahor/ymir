//! Compare bounded server replies with measured source. Returned URIs do not grant a read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const lsp = @import("../lsp/client.zig");
const Client = lsp.Client;
const Table = @import("../settings/languages.zig").Table;
const Sources = @import("inventory_local.zig").Sources;
const page = @import("inventory_page.zig");
const Tree = @import("tree.zig").Tree;
const get = @import("query.zig").get;
const EDGES_MAX = 4;
const SYMBOLS_MAX = 4;
const NODES_MAX = 2048;
const DEPTH_MAX = 16;
const TARGETS_MAX = 8;
const EdgeKind = @FieldType(page.Relation, "kind");
const SKIP = "no selected source declaration or page relation limit reached; " ++
    "unqueried relations unknown";
const Frame = struct { nodes: []const Value, prefix: []const u8, next: u32 = 0 };

pub fn fill(
    arena: Allocator,
    client: *Client,
    settings: *const Table,
    doc: Client.ScoutDocument,
    sources: *const Sources,
    tree: Tree,
    row: page.Item,
    entry: *page.Lsp,
    edges: *std.ArrayList(page.Relation),
    deadline: u64,
) Allocator.Error!void {
    const seeds = row.symbols orelse &.{};
    const reply = try client.scout_locked(arena, settings, doc, .symbols, deadline);
    switch (reply) {
        .failed => |f| {
            entry.status = switch (f.status) {
                inline else => |v| @field(page.Status, @tagName(v)),
            };
            entry.detail = prefix(f.detail, 384);
            if (f.status == .busy) return;
        },
        .ready => |v| try select_symbols(arena, entry, doc.path, v.value, seeds, client, deadline),
    }
    if (seeds.len == 0 or edges.items.len == EDGES_MAX) {
        entry.relation_status = .skipped;
        entry.relation_detail = SKIP;
        return;
    }
    var rejected: usize = 0;
    var omitted: usize = 0;
    const begin = edges.items.len;
    const seed_max = @min(2, seeds.len);
    var status: page.Status = .empty;
    var detail: []const u8 = "no admitted relations in bounded LSP results; not proof of absence";
    seeds_loop: for (seeds[0..seed_max]) |seed| {
        const column = exact_column(doc.bytes, seed) orelse continue;
        const pos: @FieldType(Client.ScoutAction, "references") = .{
            .line = seed.line - 1,
            .character = column,
        };
        for ([_]EdgeKind{ .references, .definition }) |kind| {
            if (edges.items.len == EDGES_MAX) break :seeds_loop;
            const op: Client.ScoutAction = switch (kind) {
                .references => .{ .references = pos },
                .definition => .{ .definition = pos },
            };
            const result = try client.scout_locked(arena, settings, doc, op, deadline);
            const value = switch (result) {
                .ready => |v| v,
                .failed => |f| {
                    status = switch (f.status) {
                        inline else => |v| @field(page.Status, @tagName(v)),
                    };
                    detail = f.detail;
                    break :seeds_loop;
                },
            };
            const locations: []const Value = switch (value.value) {
                .array => |a| a.items,
                .object => &.{value.value},
                .null => &.{},
                else => {
                    status = .@"error";
                    detail = "unsupported relation response";
                    break :seeds_loop;
                },
            };
            for (locations, 0..) |loc, i| {
                if (client.options.clock.monotonic_ns() >= deadline) {
                    status = .timeout;
                    detail = "exploration deadline reached";
                    break :seeds_loop;
                }
                if (i >= TARGETS_MAX or edges.items.len == EDGES_MAX) {
                    omitted += locations.len - i;
                    break;
                }
                const edge = try location(arena, doc, loc, sources, tree, value.changed, .{
                    .path = row.path,
                    .line = seed.line,
                    .last = seed.line,
                    .column = column + 1,
                    .target_path = "",
                    .target_line = 0,
                    .target_last = 0,
                    .target_column = 0,
                    .kind = kind,
                }) orelse {
                    rejected += 1;
                    continue;
                };
                for (edges.items[begin..]) |old| {
                    if (std.meta.eql(old.kind, edge.kind) and old.line == edge.line and
                        old.column == edge.column and old.target_line == edge.target_line and
                        old.target_last == edge.target_last and
                        old.target_column == edge.target_column and
                        std.mem.eql(u8, old.target_path, edge.target_path)) break;
                } else try edges.append(arena, edge);
            }
            if (edges.items.len > begin) {
                status = .confirmed;
                detail = "LSP-confirmed bounded definition/reference " ++
                    "relations; not a complete call graph";
            }
        }
    }
    entry.relation_status = status;
    entry.relation_detail = try arena.print("{s}; rejected targets {d}; omitted returned " ++
        "targets " ++
        "{d}; bounds: 2 seeds, 4 requests, 8 " ++
        "targets/request, 4 edges; unqueried relations unknown; " ++
        "page limit omitted 0; targets outside scanned " ++
        "measured source files not admitted, remain unknown", .{
        detail,
        rejected,
        omitted,
    });
}

fn prefix(s: []const u8, max: usize) []const u8 {
    var n = @min(max, s.len);
    while (n != 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}
fn string(v: Value, name: []const u8) []const u8 {
    const x = get(v, name) orelse return "";
    return if (x == .string) x.string else "";
}
fn integer(v: Value, name: []const u8) ?u32 {
    const x = get(v, name) orelse return null;
    if (x != .integer or x.integer < 0 or x.integer >= std.math.maxInt(u32)) return null;
    return @intCast(x.integer);
}
fn exact_column(data: []const u8, seed: page.Symbol) ?u32 {
    if (seed.name.len == 0) return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    for (0..seed.line) |i| {
        const line = lines.next() orelse return null;
        if (i + 1 != seed.line) continue;
        const at = std.mem.find(u8, line, seed.name) orelse return null;
        return @intCast(std.unicode.calcUtf16LeLen(line[0..at]) catch return null);
    }
    return null;
}
fn location(
    arena: Allocator,
    doc: Client.ScoutDocument,
    v: Value,
    sources: *const Sources,
    tree: Tree,
    changed: []const []const u8,
    origin: page.Relation,
) Allocator.Error!?page.Relation {
    const uri = if (get(v, "uri") != null) string(v, "uri") else string(v, "targetUri");
    if (uri.len > 3 * 4096 or !std.mem.startsWith(u8, uri, "file:///")) return null;
    const path = try lsp.path_of(arena, uri) orelse return null;
    const rel = @import("tree.zig").relative(doc.root, path) orelse return null;
    if (path.len > 4096 or std.mem.count(u8, rel, "/") >= 64) return null;
    if (!sources.bytes.contains(rel)) return null;
    for (changed) |old| if (std.mem.eql(u8, old, uri)) return null;
    const local = try @import("inventory_rules.zig").join(arena, sources.base, rel);
    if ((try tree.denied(arena, local)).len != 0) return null;
    if (tree.kind(local) != .file) return null;
    if (@import("inventory_external.zig").size(tree, local)) |size| {
        if (size > 256 * 1024) return null;
    }
    const range = get(v, "range") orelse get(v, "targetSelectionRange") orelse return null;
    const start = get(range, "start") orelse return null;
    const end = get(range, "end") orelse return null;
    var e = origin;
    e.target_path = rel;
    e.target_line = 1 + (integer(start, "line") orelse return null);
    e.target_column = 1 + (integer(start, "character") orelse return null);
    e.target_last = 1 + (integer(end, "line") orelse return null);
    if (e.target_last < e.target_line) return null;
    if (std.mem.eql(u8, path, doc.path) and e.line == e.target_line and e.column == e.target_column)
        return null;
    return e;
}
fn select_symbols(
    arena: Allocator,
    entry: *page.Lsp,
    path: []const u8,
    v: Value,
    seeds: []const page.Symbol,
    client: *Client,
    deadline: u64,
) Allocator.Error!void {
    const uri = try lsp.uri_of(arena, path);
    var frames: [DEPTH_MAX]Frame = undefined;
    frames[0] = .{ .prefix = "", .nodes = switch (v) {
        .array => |a| a.items,
        .null => &.{},
        else => {
            entry.status = .@"error";
            entry.detail = "unsupported document symbols response";
            return;
        },
    } };
    var depth: u8 = 1;
    var left: u32 = NODES_MAX;
    var defs: std.ArrayList(page.ServerSymbol) = .empty;
    while (depth > 0 and left > 0 and defs.items.len < SYMBOLS_MAX) {
        if (client.options.clock.monotonic_ns() >= deadline) {
            entry.status = .timeout;
            entry.detail = "exploration deadline reached";
            return;
        }
        const f = &frames[depth - 1];
        if (f.next == f.nodes.len) {
            depth -= 1;
            continue;
        }
        const node = f.nodes[f.next];
        f.next += 1;
        left -= 1;
        const loc = get(node, "location") orelse .null;
        const source = string(loc, "uri");
        if (source.len > 0 and !std.mem.eql(u8, source, uri)) continue;
        const name = string(node, "name");
        const full = if (f.prefix.len == 0) name else try arena.print(
            "{s}.{s}",
            .{
                prefix(
                    f.prefix,
                    128,
                ),
                prefix(
                    name,
                    128,
                ),
            },
        );
        if (depth < DEPTH_MAX) if (get(node, "children")) |kids| if (kids == .array) {
            frames[depth] = .{ .nodes = kids.array.items, .prefix = full };
        };
        const top = depth == 1;
        if (depth < DEPTH_MAX) if (get(node, "children")) |kids| if (kids == .array) {
            depth += 1;
        };
        const span = get(node, "range") orelse get(loc, "range") orelse continue;
        const line = 1 + (integer(get(span, "start") orelse .null, "line") orelse continue);
        const last = 1 + (integer(get(span, "end") orelse .null, "line") orelse continue);
        if (name.len == 0 or last < line) continue;
        var matches = seeds.len == 0 and top;
        for (seeds) |seed| if (seed.line <= line and line <= seed.last and
            (std.mem.eql(u8, seed.name, name) or std.mem.eql(u8, seed.name, full)))
        {
            matches = true;
            break;
        };
        if (!matches) continue;
        for (defs.items) |d| {
            if (d.line == line and std.mem.eql(u8, d.name, full)) break;
        } else try defs.append(
            arena,
            .{
                .line = line,
                .last = last,
                .kind = lsp.symbol_kind_name(integer(
                    node,
                    "kind",
                ) orelse 0),
                .name = prefix(
                    full,
                    128,
                ),
            },
        );
    }
    entry.status = if (defs.items.len == 0)
        .empty
    else if (seeds.len == 0)
        .recovery
    else
        .confirmed;
    entry.detail = if (seeds.len == 0)
        "limited unranked LSP recovery: no source symbols selected; not task confirmations"
    else if (defs.items.len == 0)
        "selected source declarations absent from bounded LSP results; not proof of absence"
    else
        "LSP-confirmed selected source declarations; not a reference or call graph";
    if (left == 0) entry.detail = try arena.print(
        "{s}; symbol traversal limit reached",
        .{entry.detail},
    );
    if (defs.items.len > 0) {
        entry.definitions = defs.items;
        const q = std.json.fmt(path, .{});
        const n = defs.items[0].line;
        entry.recovery = try arena.print("Bounded relations only; use explicit navigation " ++
            "for more. " ++
            "lsp{{action=\"definition\",path={f},line={d}}}; " ++
            "lsp{{action=\"references\",path={f},line={d}}}", .{
            q,
            n,
            q,
            n,
        });
    }
}

// reference: src/agent_core/scout_lsp_test.odin:90
test "reference scout: LSP target admission precedes metadata" {
    const testing = std.testing;
    const PolicyGate = @import("../policy/gate.zig");
    const Policy = @import("../policy/layers.zig").Policy;
    const FakeClock = @import("../clock.zig").FakeClock;
    const Probe = struct {
        fn kind(context: *anyopaque, _: []const u8) ?@import("tree.zig").Kind {
            const count: *u32 = @ptrCast(@alignCast(context));
            count.* += 1;
            return .file;
        }
        fn scope(
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
        ) Allocator.Error![]const u8 {
            const gate: *PolicyGate = @ptrCast(@alignCast(context));
            return gate.scout_read_refusal(arena, path);
        }
        fn cancel(_: ?*anyopaque) std.Io.Cancelable!void {
            return error.Canceled;
        }
        fn recancel(_: ?*anyopaque) void {}
    };
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = root, .project = root });
    policy.mode = .read_only;
    var clock: FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var metadata: u32 = 0;
    const tree: Tree = .{
        .context = &metadata,
        .checkout = root,
        .vtable = &.{ .kind = Probe.kind, .read = undefined, .list = undefined },
        .read_scope = .{ .context = &gate, .check = Probe.scope },
    };
    var sources: Sources = .{};
    try sources.bytes.put(arena, "visible.odin", "");
    try sources.bytes.put(arena, ".ymir/session.db", "");
    const doc: Client.ScoutDocument = .{ .root = root, .path = root, .bytes = "" };
    const origin: page.Relation = .{
        .path = "visible.odin",
        .line = 1,
        .last = 1,
        .column = 1,
        .target_path = "",
        .target_line = 0,
        .target_last = 0,
        .target_column = 0,
        .kind = .references,
    };
    for ([_][]const u8{
        "ignored/secret.odin", "vendor/dependency.odin", "generated/code.odin",
        "unscanned.odin",      ".ymir/session.db",
    }) |rel| {
        const uri = try arena.print("file://{s}/{s}", .{ root, rel });
        const item = try std.json.parseFromSliceLeaky(Value, arena, try arena.print(
            "{{\"uri\":{f},\"range\":{{\"start\":{{\"line\":0,\"character\":0}}," ++
                "\"end\":{{\"line\":0,\"character\":1}}}}}}",
            .{std.json.fmt(uri, .{})},
        ), .{});
        try testing.expectEqual(null, try location(arena, doc, item, &sources, tree, &.{}, origin));
    }
    try testing.expectEqual(0, metadata);
    var hooks = testing.io.vtable.*;
    hooks.checkCancel = Probe.cancel;
    hooks.recancel = Probe.recancel;
    var client: Client = .init(.{
        .gpa = testing.allocator,
        .io = .{ .userdata = testing.io.userdata, .vtable = &hooks },
        .clock = clock.clock(),
        .workspace = root,
        .path_env = "",
        .servers = undefined,
        .admission = undefined,
    });
    const table: Table = .{};
    var selected: page.Page = .{
        .path = ".",
        .mode = .definitions,
        .stage = .inventory,
        .limit = 1,
        .items = &.{.{ .path = "visible.odin", .kind = .file, .measured_files = 1 }},
    };
    const navigation = @import("inventory_navigation.zig");
    try navigation.append(arena, tree, &sources, &table, &client, &selected);
    try testing.expectEqual(0, metadata);
    const entries = selected.lsp orelse return error.MissingLspEntries;
    try testing.expectEqual(1, entries.len);
    try testing.expectEqualStrings("cancelled", @tagName(entries[0].status));
    try testing.expectEqual(null, selected.relations);
}
