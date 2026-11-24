//! The stored scout operations. A recipe retains query definitions, not old source.
const std = @import("std");
const query = @import("query.zig");
const packet = @import("packet.zig");
const tree_module = @import("tree.zig");
const Finder = @import("finder.zig");
const Store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const get = query.get;
const string_of = query.string_of;
const eql = std.mem.eql;

pub const Context = struct {
    io: std.Io,
    tree: tree_module.Tree,
    finder: Finder,
    bounds: query.Bounds,
    semantic: ?query.Semantic,
    store: ?*Store,
    session: []const u8,
    library_roots: []const @import("../harness/library_roots.zig").Root,

    fn now(context: *const Context) i64 {
        return std.Io.Timestamp.now(context.io, .awake).toMilliseconds();
    }
};

pub const Outcome = union(enum) {
    failure: []const u8,
    stopped,
    ready: Ready,
};

pub const Ready = struct {
    result: query.Result,
    roots: []const []const u8,
    json: bool,
};

const RegistryControl = enum { path, paths, queries, run, investigation_id, view, json, watch };
const ExpandControl = enum { path, paths, expand, view, json, watch };
const ExpandField = enum { result_id, targets, op, offset, limit };
const operations = std.StaticStringMap(packet.Op).initComptime(.{
    .{ "body", .body }, .{ "references", .references }, .{ "occurrences", .occurrences },
});
const view_error = "view must be \"compact\" (identities; \"summary\" and \"paths\" " ++
    "are aliases) or \"full\" (bodies); narrow the listing with path or paths";

pub fn explicit_roots(request: Value) bool {
    return get(request, "path") != null or get(request, "paths") != null;
}

pub fn blocked_source(
    arena: Allocator,
    tree: tree_module.Tree,
    roots: []const []const u8,
) Allocator.Error!?[]const u8 {
    for (roots) |root| {
        const reason = try tree.denied(arena, root);
        if (reason.len != 0) return try arena.print("scout source blocked: {s}", .{reason});
        if (std.fs.path.isAbsolute(root) and tree.read_scope == null)
            return "external source requires read_scope";
    }
    return null;
}

pub fn blocked_selectors(
    arena: Allocator,
    tree: tree_module.Tree,
    queries: []const query.Query,
) Allocator.Error!?[]const u8 {
    for (queries) |spec| {
        if (spec.path.len > 0) {
            if ((try tree.denied(arena, spec.path)).len > 0) return "query path blocked";
        }
        if (spec.target.path.len > 0) {
            if ((try tree.denied(arena, spec.target.path)).len > 0) return "target path blocked";
        }
    }
    return null;
}

fn array(value: ?Value) ?[]const Value {
    const item = value orelse return null;
    return if (item == .array) item.array.items else null;
}

fn flag(value: ?Value) bool {
    const item = value orelse return false;
    return item == .bool and item.bool;
}

fn parse_json(arena: Allocator, encoded: []const u8) Allocator.Error!?Value {
    return std.json.parseFromSliceLeaky(Value, arena, encoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn make_request(
    arena: Allocator,
    roots: []const []const u8,
    specs: []const Value,
    view: ?Value,
) Allocator.Error!Value {
    var paths = std.json.Array.init(arena);
    for (roots) |root| try paths.append(.{ .string = root });
    var queries = std.json.Array.init(arena);
    try queries.appendSlice(specs);
    var request: std.json.ObjectMap = .empty;
    try request.put(arena, "paths", .{ .array = paths });
    try request.put(arena, "queries", .{ .array = queries });
    if (view) |value| try request.put(arena, "view", value);
    return .{ .object = request };
}

pub fn investigate(context: *const Context, arena: Allocator, request: Value) Allocator.Error!Outcome {
    if (!explicit_roots(request)) return .{ .failure = "investigation requires explicit path or paths" };
    for (request.object.keys()) |key| {
        if (std.meta.stringToEnum(RegistryControl, key) == null) return .{
            .failure = try arena.print("unknown investigation control: {s}", .{key}),
        };
    }
    const raw = get(request, "json");
    if (raw) |value| {
        if (value != .bool) return .{ .failure = "json must be boolean" };
    }
    if (get(request, "watch")) |watch| {
        if (watch == .bool and !watch.bool) return .stopped;
        return .{ .failure = "investigation watch is unsupported" };
    }
    const id = string_of(get(request, "investigation_id")) orelse "";
    if (get(request, "investigation_id") != null and id.len == 0) return .{
        .failure = "investigation_id must be nonempty",
    };
    const roots = switch (try query.parse_roots(arena, request, context.tree.checkout)) {
        .request => |parsed| parsed.roots,
        .failure => |reason| return .{ .failure = reason },
    };
    var spec_buffer: [query.QUERIES_MAX]Value = undefined;
    var specs: std.ArrayList(Value) = .initBuffer(&spec_buffer);
    if (id.len > 0) {
        const store = context.store orelse return .{
            .failure = "query retention unavailable; submit explicit queries",
        };
        if (context.session.len == 0) return .{
            .failure = "query retention unavailable; submit explicit queries",
        };
        const encoded = switch (try store.recipe(arena, context.session, id, context.now())) {
            .json => |text| text,
            .expired => return .{ .failure = "investigation expired; submit explicit queries" },
            .foreign => return .{ .failure = "investigation belongs to another session or checkout" },
        };
        const invalid = Outcome{ .failure = "invalid retained investigation; resubmit queries" };
        const old = try parse_json(arena, encoded) orelse return invalid;
        const saved = array(get(old, "paths")) orelse return invalid;
        if (saved.len != roots.len) return scopes_changed();
        for (saved, roots) |value, path| {
            const full = try tree_module.canonical(arena, context.tree.checkout, path);
            if (!eql(u8, string_of(value) orelse "", full)) return scopes_changed();
        }
        const original = array(get(old, "queries")) orelse return invalid;
        specs.appendSliceBounded(original) catch return invalid;
    }
    if (get(request, "queries")) |additions| {
        const added = array(additions) orelse return .{ .failure = "queries must be a bounded array" };
        if (added.len > query.QUERIES_MAX) return .{ .failure = "queries must be a bounded array" };
        if (merge_specs(&specs, added)) |reason| return .{ .failure = reason };
    }
    const full_roots = try arena.alloc([]const u8, roots.len);
    for (roots, full_roots) |root, *path| {
        path.* = try tree_module.canonical(arena, context.tree.checkout, root);
    }
    const combined = try make_request(arena, full_roots, specs.items, get(request, "view"));
    const parsed = switch (try query.parse_request(arena, combined, context.tree.checkout)) {
        .request => |valid| valid,
        .failure => |reason| return .{ .failure = reason },
    };
    const runs = array(get(request, "run")) orelse return .{ .failure = "run must name 0..8 queries" };
    if (runs.len > query.QUERIES_MAX) return .{ .failure = "run must name 0..8 queries" };
    const json = flag(raw);
    if (runs.len == 0) {
        if (id.len == 0) return .{ .failure = "listing requires an existing investigation_id" };
        if (get(request, "queries") != null) return .{ .failure = "listing cannot update query definitions" };
        if (try listing_denied(arena, context.tree, parsed)) |reason| return .{ .failure = reason };
        const result: query.Result = .{
            .packet = .{ .investigation = .{ .id = id, .mode = .{ .listing = try arena.dupe(Value, specs.items) } } },
        };
        return .{ .ready = .{ .result = result, .roots = roots, .json = json } };
    }
    return run_investigation(context, arena, .{
        .id = id,
        .roots = roots,
        .combined = combined,
        .specs = specs.items,
        .parsed = parsed,
        .runs = runs,
        .json = json,
    });
}

fn scopes_changed() Outcome {
    return .{ .failure = "investigation scopes changed; start a new investigation" };
}

fn merge_specs(specs: *std.ArrayList(Value), added: []const Value) ?[]const u8 {
    for (added, 0..) |spec, index| {
        const name = string_of(get(spec, "id")) orelse "";
        for (added[0..index]) |previous| {
            if (eql(u8, string_of(get(previous, "id")) orelse "", name)) return "duplicate query update";
        }
        for (specs.items) |*previous| {
            if (!eql(u8, string_of(get(previous.*, "id")) orelse "", name)) continue;
            previous.* = spec;
            break;
        } else specs.appendBounded(spec) catch return "investigation supports at most 8 queries";
    }
    return null;
}

fn listing_denied(arena: Allocator, tree: tree_module.Tree, request: query.Request) Allocator.Error!?[]const u8 {
    for (request.roots) |root| {
        if ((try tree.denied(arena, root)).len > 0) return "investigation listing blocked";
        if (std.fs.path.isAbsolute(root) and tree.read_scope == null)
            return "external listing requires read authorization";
    }
    if (try blocked_selectors(arena, tree, request.queries) != null) return "investigation listing blocked";
    return null;
}

const RegistryRun = struct {
    id: []const u8,
    roots: []const []const u8,
    combined: Value,
    specs: []const Value,
    parsed: query.Request,
    runs: []const Value,
    json: bool,
};

fn run_investigation(context: *const Context, arena: Allocator, run: RegistryRun) Allocator.Error!Outcome {
    const parsed = run.parsed;
    var named: std.bit_set.Static(query.QUERIES_MAX) = .empty;
    for (run.runs) |value| {
        const name = string_of(value) orelse return .{ .failure = "run entries must be query names" };
        for (parsed.queries, 0..) |spec, index| {
            if (!eql(u8, spec.id, name)) continue;
            named.set(index);
            break;
        } else return .{ .failure = "unknown query name; add its specification first" };
    }
    var closure = named;
    var reverse = parsed.queries.len;
    while (reverse > 0) {
        reverse -= 1;
        if (!closure.isSet(reverse) or parsed.queries[reverse].from.len == 0) continue;
        for (parsed.queries[0..reverse], 0..) |earlier, index| {
            if (eql(u8, earlier.id, parsed.queries[reverse].from)) closure.set(index);
        }
    }
    const encoded = try std.json.Stringify.valueAlloc(arena, run.combined, .{});
    if (encoded.len > Store.RECIPE_BYTES_MAX) return .{ .failure = "query registry exceeds 8 KiB" };
    const names = try arena.alloc([]const u8, parsed.queries.len);
    const executed = try arena.alloc([]const u8, closure.count());
    var selected_specs: [query.QUERIES_MAX]query.Query = undefined;
    var selected_indices: [query.QUERIES_MAX]usize = undefined;
    var count: usize = 0;
    for (parsed.queries, 0..) |spec, index| {
        names[index] = spec.id;
        if (!closure.isSet(index)) continue;
        selected_specs[count] = spec;
        selected_indices[count] = index;
        executed[count] = spec.id;
        count += 1;
    }
    var selected = parsed;
    selected.queries = selected_specs[0..count];
    if (try blocked_source(arena, context.tree, selected.roots)) |reason| return .{ .failure = reason };
    if (try blocked_selectors(arena, context.tree, selected.queries)) |reason| return .{ .failure = reason };
    var result = switch (try query.run(arena, context.tree, context.finder, selected, context.bounds, context.semantic)) {
        .packet => |made| made,
        .failure => |reason| return .{ .failure = reason },
    };
    var next_specs: std.ArrayList(Value) = .empty;
    var visible: usize = 0;
    for (result.packet.queries.items, selected_indices[0..count]) |found, index| {
        if (!named.isSet(index)) continue;
        result.packet.queries.items[visible] = found;
        visible += 1;
        if (found.more) try next_specs.append(arena, run.specs[index]);
    }
    result.packet.queries.shrinkRetainingCapacity(visible);
    result.packet.retention = .recipe;
    const retained_id, const reason = try save_registry(context, arena, run.id, encoded);
    result.packet.investigation = .{
        .id = retained_id,
        .refusal = reason,
        .mode = .{ .run = .{ .names = names, .executed = executed, .next_specs = next_specs.items } },
    };
    return .{ .ready = .{ .result = result, .roots = run.roots, .json = run.json } };
}

fn save_registry(context: *const Context, arena: Allocator, id: []const u8, encoded: []const u8) Allocator.Error!struct { []const u8, []const u8 } {
    if (id.len == 0) {
        const store = context.store orelse return .{ "", "retention unavailable" };
        if (context.session.len == 0) return .{ "", "retention unavailable" };
        if (context.session.len > Store.SESSION_BYTES_MAX or store.root.len > Store.LABEL_BYTES_MAX)
            return .{ "", "retention identity limit" };
        const handle = try store.new_handle(arena, context.io);
        _ = (try store.put(arena, .{
            .session = context.session,
            .investigation = .{ .id = handle, .recipe_json = encoded },
            .library_rooted = context.library_roots.len > 0,
            .library_roots = context.library_roots,
        }, context.now())) orelse return .{ "", "investigation evicted; resubmit queries" };
        return .{ handle, "" };
    }
    const store = context.store orelse return .{ "", "query retention unavailable" };
    if (try store.update_recipe(
        context.session,
        id,
        encoded,
        context.library_roots,
        context.now(),
    )) return .{ id, "" };
    return .{ "", "investigation expired; resubmit queries" };
}

pub fn expand(context: *const Context, arena: Allocator, request: Value) Allocator.Error!Outcome {
    for (request.object.keys()) |key| {
        if (std.meta.stringToEnum(ExpandControl, key) == null) return .{
            .failure = try arena.print("unknown expansion control: {s}", .{key}),
        };
    }
    if (!explicit_roots(request)) return .{ .failure = "expansion requires explicit roots" };
    const view = if (get(request, "view")) |value|
        query.VIEWS.get(string_of(value) orelse "") orelse return .{ .failure = view_error }
    else
        .compact;
    const raw = get(request, "json");
    if (raw) |value| {
        if (value != .bool) return .{ .failure = "json must be boolean" };
    }
    if (get(request, "watch")) |watch| {
        if (watch != .bool) return .{ .failure = "watch must be boolean" };
        if (watch.bool) return .{ .failure = "composed scout watch=true is unsupported" };
        return .stopped;
    }
    const expansion = get(request, "expand").?;
    if (expansion != .object) return .{ .failure = "expand must be an object" };
    for (expansion.object.keys()) |key| {
        if (std.meta.stringToEnum(ExpandField, key) == null) return .{
            .failure = try arena.print("unknown expand control: {s}", .{key}),
        };
    }
    const invalid_page = Outcome{ .failure = "invalid expansion offset/limit" };
    const offset = query.option(get(expansion, "offset"), 0, 0) orelse return invalid_page;
    const limit = query.option(get(expansion, "limit"), query.ROWS_MAX, 1) orelse return invalid_page;
    if (limit > query.ROWS_MAX) return invalid_page;
    const operation = operations.get(string_of(get(expansion, "op")) orelse "") orelse return .{
        .failure = "expand op must be body, references or occurrences",
    };
    const invalid_targets = Outcome{ .failure = "expand targets must contain 1..8 IDs" };
    const values = array(get(expansion, "targets")) orelse return invalid_targets;
    if (values.len == 0 or values.len > query.QUERIES_MAX) return invalid_targets;
    var ids: [query.QUERIES_MAX][]const u8 = undefined;
    for (values, 0..) |value, index| {
        const id = string_of(value) orelse "";
        if (id.len == 0) return .{ .failure = "expand target IDs must be nonempty strings" };
        ids[index] = id;
    }
    const roots = switch (try query.parse_roots(arena, request, context.tree.checkout)) {
        .request => |parsed| parsed.roots,
        .failure => |reason| return .{ .failure = reason },
    };
    if (try blocked_source(arena, context.tree, roots)) |reason| return .{ .failure = reason };
    const handle = string_of(get(expansion, "result_id")) orelse "";
    const unavailable = Outcome{ .failure = "retention unavailable; rerun scout discovery" };
    const store = context.store orelse return unavailable;
    if (context.session.len == 0) return unavailable;
    const targets = switch (try store.select_targets(arena, context.session, handle, ids[0..values.len], context.now())) {
        .targets => |selected| selected,
        .expired => return .{ .failure = "retained result unavailable or expired; rerun scout discovery" },
        .investigation => return .{ .failure = "investigation ID requires named query execution, not target expansion; rerun scout discovery" },
        .foreign => return .{ .failure = "retained result belongs to another session or worktree; rerun scout discovery" },
        .duplicate => return .{ .failure = "duplicate target ID; rerun scout discovery" },
        .unknown => return .{ .failure = "unknown target ID; rerun scout discovery" },
    };
    const parsed: query.Request = .{ .roots = roots, .queries = &.{}, .view = view, .json = flag(raw) };
    return run_expansion(context, arena, .{
        .parsed = parsed,
        .targets = targets,
        .operation = operation,
        .handle = handle,
        .offset = offset,
        .limit = limit,
    });
}

const Expansion = struct {
    parsed: query.Request,
    targets: []const Store.Target,
    operation: packet.Op,
    handle: []const u8,
    offset: u32,
    limit: u32,
};

fn run_expansion(context: *const Context, arena: Allocator, expansion: Expansion) Allocator.Error!Outcome {
    for (expansion.targets) |target| {
        if (!query.inside(target.path, expansion.parsed.roots)) return .{
            .failure = "retained target exceeds explicit roots; rerun discovery",
        };
        if ((try context.tree.denied(arena, target.path)).len > 0) return .{
            .failure = "retained target blocked; rerun discovery",
        };
    }
    var specs: [query.QUERIES_MAX]query.Query = undefined;
    for (expansion.targets, 0..) |target, index| {
        const stored = try parse_json(arena, target.recipe_json) orelse return .{
            .failure = "invalid retained query; rerun discovery",
        };
        const original_roots = switch (try query.parse_roots(arena, stored, context.tree.checkout)) {
            .request => |original| original.roots,
            .failure => return .{ .failure = "invalid retained roots; rerun discovery" },
        };
        for (expansion.parsed.roots) |root| {
            if (!query.inside(root, original_roots)) return .{
                .failure = "expansion cannot widen original roots; rerun discovery",
            };
        }
        const invalid = Outcome{ .failure = "invalid retained target; rerun discovery" };
        const original = switch (try query.parse_request(arena, stored, context.tree.checkout)) {
            .request => |normalized| normalized,
            .failure => return invalid,
        };
        if (original.queries.len != 1) return invalid;
        const spec = original.queries[0];
        if (spec.op != .body or !eql(u8, spec.path, target.path) or
            !eql(u8, spec.target.path, target.path) or !eql(u8, spec.target.name, spec.symbol) or
            spec.target.first == 0 or spec.from.len > 0) return invalid;
        specs[index] = spec;
        specs[index].id = try arena.print("expand_{d}", .{index + 1});
        specs[index].offset = expansion.offset;
        specs[index].limit = expansion.limit;
    }
    var request = expansion.parsed;
    request.queries = specs[0..expansion.targets.len];
    var result = switch (try query.run_expansion(arena, context.tree, context.finder, request, context.bounds, context.semantic, expansion.targets, expansion.operation)) {
        .packet => |made| made,
        .failure => |reason| return .{ .failure = reason },
    };
    result.packet.retention = .{ .available = .{ .result_id = expansion.handle } };
    return .{ .ready = .{ .result = result, .roots = request.roots, .json = request.json } };
}
