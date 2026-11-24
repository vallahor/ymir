//! The scout tool: `tools.scout{path, queries}` runs scout queries over the project tree, and
//! `tools.scout{recall=id}` prints a stored result again with the freshness of its files.
//! A readable result starts with its evidence line: its recall id, kept for this session.
//! `ScoutCatalog` adds the tool to a tool catalog, so codemode calls it like any other tool.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const catalog_module = @import("../codemode/catalog.zig");
const tree_module = @import("tree.zig");
const Finder = @import("finder.zig");
const Store = @import("store.zig");
const query = @import("query.zig");
const render = @import("render.zig");
const followup = @import("followup.zig");
const retention = @import("retention.zig");
const packet_module = @import("packet.zig");
const LibraryRoots = @import("../harness/library_roots.zig");

const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

pub const NAME = "scout";

/// The fields a recall takes.
const RecallField = enum { recall, json };

pub const DESCRIPTION =
    \\Reads the project once and runs 1-8 queries over at most 4 roots: tools.scout{path="src",queries={{id="h",op="occurrences",pattern="retry"},{id="b",op="body",from="h"}},view="full"}.
    \\Ops: orient files symbols body occurrences references definition; pattern is literal; from= takes an earlier query's rows. Rows cite path:line. Each result has a recall id: tools.scout{recall="s3-ab"} prints it again without a rerun.
;

pub const SCHEMA =
    \\{"type":"object","properties":{"path":{"type":"string"},"paths":{"type":"array","items":{"type":"string"},"maxItems":4},"queries":{"type":"array","maxItems":8,"items":{"type":"object"}},"view":{"type":"string","enum":["compact","full"]},"json":{"type":"boolean"},"recall":{"type":"string"},"investigation_id":{"type":"string"},"run":{"type":"array","items":{"type":"string"},"maxItems":8},"expand":{"type":"object"}}}
;

pub const TOOL: Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .read,
    .fields = &.{ "path", "paths", "queries", "view", "json", "watch", "recall", "run", "investigation_id", "expand" },
};

/// The bytes a recall adds before the stored text at most: a stored text leaves this room.
const RECALL_FRAME_BYTES: u32 = 1024;
/// A scope or file-list label in an evidence or recall line is cut after this many bytes.
const LABEL_BYTES_MAX: u32 = 160;
const RERUN_CALL_BYTES_MAX: u32 = 512;
/// Changed files a recall names at most.
const CHANGED_MAX: u32 = 8;

pub const Scout = struct {
    io: std.Io,
    tree: tree_module.Tree,
    finder: Finder,
    /// The session's results; null: results get no recall id.
    store: ?*Store,
    /// The session the store checks a recall against.
    session: []const u8,
    bounds: query.Bounds = .{},
    /// The language server's references; null: syntax answers.
    semantic: ?query.Semantic = null,
    read_scope: ?tree_module.ReadScope = null,
    library_roots: ?*@import("../harness/library_roots.zig") = null,

    fn access_tree(scout: *const Scout) tree_module.Tree {
        var tree = scout.tree;
        tree.checkout = if (scout.store) |store| store.root else tree.checkout;
        tree.read_scope = scout.read_scope orelse tree.read_scope;
        return tree;
    }

    pub fn now_ms(scout: *const Scout) i64 {
        return std.Io.Timestamp.now(scout.io, .awake).toMilliseconds();
    }

    /// One call: `args_json` as the model wrote it. `structured`: details hold the packet.
    pub fn call(
        scout: *Scout,
        arena: Allocator,
        args_json: []const u8,
        structured: bool,
    ) Allocator.Error!Result {
        var request = std.json.parseFromSliceLeaky(
            JsonValue,
            arena,
            args_json,
            .{},
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure("scout arguments must be a JSON object"),
        };
        if (request == .object and request.object.get("recall") != null) return scout.recall(
            arena,
            request,
        );
        var tree = scout.access_tree();
        var dispatch: LibraryRoots.Dispatch = .{ .request = request };
        if (scout.library_roots) |roots| {
            dispatch = try roots.prepare(arena, request, .scout);
            if (dispatch.result) |result| return .{ .text = result.text, .failed = result.failed };
            request = dispatch.request;
            if (dispatch.used.items.len > 0) {
                tree.read_scope = dispatch.scope orelse tree.read_scope;
            }
        }
        const outcome = if (query.get(request, "investigation_id") != null or query.get(request, "run") != null)
            try followup.investigate(&scout.followup_context(tree), arena, request)
        else if (query.get(request, "expand") != null)
            try followup.expand(&scout.followup_context(tree), arena, request)
        else
            try scout.discover(arena, tree, request);
        const ready = switch (outcome) {
            .failure => |reason| return failure(reason),
            .stopped => return .{ .text = "scout watch stopped" },
            .ready => |made| made,
        };
        return scout.finish(arena, &dispatch, &ready, structured);
    }

    fn followup_context(scout: *const Scout, tree: tree_module.Tree) followup.Context {
        return .{
            .io = scout.io,
            .tree = tree,
            .finder = scout.finder,
            .bounds = scout.bounds,
            .semantic = scout.semantic,
            .store = scout.store,
            .session = scout.session,
        };
    }

    fn discover(
        scout: *Scout,
        arena: Allocator,
        tree: tree_module.Tree,
        request: JsonValue,
    ) Allocator.Error!followup.Outcome {
        const parsed = switch (try query.parse_request(arena, request, tree.checkout)) {
            .request => |valid| valid,
            .failure => |reason| return .{ .failure = reason },
        };
        if (try followup.blocked_source(arena, tree, parsed.roots)) |reason| return .{ .failure = reason };
        if (try followup.blocked_selectors(arena, tree, parsed.queries)) |reason| return .{ .failure = reason };
        var result = switch (try query.run(arena, tree, scout.finder, parsed, scout.bounds, scout.semantic)) {
            .packet => |made| made,
            .failure => |reason| return .{ .failure = reason },
        };
        if (scout.store) |store| {
            try retention.retain(store, arena, scout.io, scout.session, request, &result, scout.now_ms());
        }
        return .{ .ready = .{ .result = result, .roots = parsed.roots, .json = parsed.json } };
    }

    fn finish(
        scout: *Scout,
        arena: Allocator,
        dispatch: *const LibraryRoots.Dispatch,
        ready: *const followup.Ready,
        structured: bool,
    ) Allocator.Error!Result {
        const request = dispatch.request;
        const checkout = scout.access_tree().checkout;
        // Keep transient root diagnostics out of the retained rows and rerun recipe.
        var presentation = dispatch.*;
        presentation.problems = "";
        const result = &ready.result;
        const listing = if (result.packet.investigation) |meta| meta.mode == .listing else false;
        const expansion = query.get(request, "expand") != null;
        if (ready.json or listing or expansion or result.packet.investigation != null) {
            const encoded = try packet_module.details(arena, &result.packet, "");
            const bound = scout.bounds.packet_bytes_max *| @as(u32, if (ready.json or listing) 1 else 4);
            if (encoded.len > bound) {
                if (listing) return failure("investigation listing exceeds output bound");
                if (expansion) return failure("expansion output budget exhausted; select fewer targets");
                if (result.packet.investigation != null) return failure("investigation output bound; narrow query limits");
                return failure("scout output budget exhausted; narrow query limit");
            }
            if (ready.json) return scout_result(try dispatch.show(arena, checkout, .{
                .text = encoded,
                .details_json = if (structured) encoded else "",
            }));
        }
        const rendered = render.render(arena, &result.packet, request) catch |e| switch (e) {
            // An allocating writer fails only when it cannot grow.
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        };
        const rows = (try presentation.show(arena, checkout, .{ .text = rendered })).text;
        if (rows.len > scout.bounds.packet_bytes_max) return failure(
            "scout packet exceeds output bound; narrow queries",
        );
        const scope = try request_scope(arena, &presentation, checkout, ready.roots);
        const short = try scout.remember(arena, &presentation, ready, rows, scope);
        var text = rows;
        if (short.len > 0) {
            var out: std.Io.Writer.Allocating = .init(arena);
            const w = &out.writer;
            write_evidence(w, arena, short, scope) catch return error.OutOfMemory;
            w.writeAll(rows) catch return error.OutOfMemory;
            text = out.written();
        }
        const details = if (structured) try packet_module.details(
            arena,
            &result.packet,
            short,
        ) else "";
        var answer = try presentation.show(arena, checkout, .{
            .text = "",
            .details_json = details,
        });
        answer.text = text;
        if (presentation.used.items.len == 0) return scout_result(answer);
        return scout_result(try dispatch.with_problems(arena, answer));
    }

    /// Stores a readable result for recall; its short id, or "" when it is not stored.
    fn remember(
        scout: *Scout,
        arena: Allocator,
        presentation: *const LibraryRoots.Dispatch,
        ready: *const followup.Ready,
        rows: []const u8,
        scope: []const u8,
    ) Allocator.Error![]const u8 {
        const store = scout.store orelse return "";
        if (scout.session.len == 0) return "";
        if (rows.len + RECALL_FRAME_BYTES > scout.bounds.packet_bytes_max) return "";
        const result = &ready.result;
        const citations = try result.citations(arena) orelse return "";
        const result_id = if (result.packet.retention == .available)
            result.packet.retention.available.result_id
        else
            "";
        const investigation_id = if (result.packet.investigation) |meta| meta.id else "";
        const handle = if (result_id.len > 0 and std.mem.find(u8, rows, result_id) != null)
            result_id
        else
            investigation_id;
        const rooted = presentation.used.items.len > 0;
        if (rooted) {
            for (citations.paths.items) |*file| {
                file.display_path = try display_path(
                    arena,
                    store.root,
                    file.path,
                    presentation.used.items,
                );
            }
        }
        const recipe = if (handle.len == 0) "" else try request_json(arena, presentation.request);
        const encoded = (try presentation.show(arena, store.root, .{ .text = recipe })).text;
        const short = try store.put_evidence(arena, .{
            .session = scout.session,
            .scope = scope,
            .library_rooted = rooted,
            .text = rows,
            .files = citations.paths.items,
            .roots = ready.roots,
            .files_cut = citations.files_cut,
            .result_id = result_id,
            .handle = handle,
            .request_json = if (encoded.len <= Store.LABEL_BYTES_MAX) encoded else "",
        }, scout.now_ms());
        return short orelse "";
    }

    /// scout{recall=id}: the stored text, its scope and age, and whether its files changed.
    fn recall(scout: *Scout, arena: Allocator, request: JsonValue) Allocator.Error!Result {
        var it = request.object.iterator();
        while (it.next()) |entry| {
            if (std.meta.stringToEnum(RecallField, entry.key_ptr.*) == null) return failure(
                "recall takes only recall=<id>; rerun a query for fresh evidence",
            );
        }
        const short = switch (request.object.get("recall").?) {
            .string => |s| s,
            else => "",
        };
        if (short.len == 0) return failure("recall needs a scout id such as \"s3-ab\"");
        const store = scout.store orelse return failure(Store.Why.unknown.text());
        const got = try store.get(arena, scout.session, short, scout.now_ms());
        if (got.why != .found) return failure(got.why.text());
        const r = got.record;
        var tree = scout.access_tree();
        // A logical root is not a grant. Recheck the whole record under the current policy.
        if (r.library_rooted) {
            const roots = scout.library_roots orelse return failure(LIBRARY_RECALL_NEEDS_SCOPE);
            tree.read_scope = roots.scope orelse return failure(LIBRARY_RECALL_NEEDS_SCOPE);
        }
        for (r.roots) |path| {
            const reason = try tree.denied(arena, path);
            if (reason.len > 0) return failure(try arena.print("recall blocked: {s}", .{reason}));
            if (tree.read_scope == null and std.fs.path.isAbsolute(path))
                return failure("external source requires read_scope");
        }
        for (r.files) |file| {
            const reason = try tree.denied(arena, file.path);
            if (reason.len > 0) return failure(try arena.print("recall blocked: {s}", .{reason}));
            if (tree.read_scope == null and std.fs.path.isAbsolute(file.path))
                return failure("external source requires read_scope");
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        scout.write_recall(w, arena, r, got.age_ms) catch return error.OutOfMemory;
        const text = out.written();
        if (text.len > scout.bounds.packet_bytes_max) return failure(
            "recalled evidence exceeds output bound",
        );
        return .{ .text = text };
    }

    /// Adds a checked parent clone to this session and writes the receiver's freshness.
    pub fn receive_clone(
        scout: *Scout,
        w: *std.Io.Writer,
        arena: Allocator,
        r: Store.Record,
        refusal: ?[]const u8,
    ) (std.Io.Writer.Error || Allocator.Error)!void {
        if (refusal) |why| return w.print("scout clone {s} blocked: {s}\n", .{ r.short, why });
        var record = r;
        record.session = scout.session;
        record.root = if (scout.store) |store| store.root else "";
        const short = if (scout.store) |store| try store.put(
            arena,
            record,
            scout.now_ms(),
        ) else null;
        if (short) |id| {
            try w.print("Evidence {s} (scope: ", .{id});
            try write_label(w, arena, r.scope);
            try w.print(
                "; clone of parent {s}, not rerun). Recall: tools.scout{{recall={f}}}.\n",
                .{ r.short, std.json.fmt(id, .{}) },
            );
        } else {
            try w.print("Evidence clone of parent {s} (scope: ", .{r.short});
            try write_label(w, arena, r.scope);
            try w.writeAll("; not rerun; no recall id: store unavailable).\n");
        }
        try scout.write_source(w, arena, r);
        if (r.handle.len > 0) try write_expired(w, arena, r);
        return w.writeAll(r.text);
    }

    fn write_recall(
        scout: *Scout,
        w: *std.Io.Writer,
        arena: Allocator,
        r: Store.Record,
        age_ms: i64,
    ) (std.Io.Writer.Error || Allocator.Error)!void {
        try w.print("Evidence {s} recalled, not rerun (scope: ", .{r.short});
        try write_label(w, arena, r.scope);
        try w.print("; stored {d} min ago).\n", .{@divFloor(age_ms, 60_000)});
        try scout.write_source(w, arena, r);
        if (r.handle.len > 0) {
            if (scout.store) |store| {
                if (!store.live_handle(scout.session, r.handle, scout.now_ms())) {
                    try write_expired(w, arena, r);
                }
            }
        }
        return w.writeAll(r.text);
    }

    fn write_source(
        scout: *Scout,
        w: *std.Io.Writer,
        arena: Allocator,
        r: Store.Record,
    ) (std.Io.Writer.Error || Allocator.Error)!void {
        var checked: u32 = 0;
        var changed: std.ArrayList([]const u8) = .empty;
        var changed_count: u32 = 0;
        for (r.files) |file| {
            const version = file.version orelse continue;
            checked += 1;
            const read = try scout.tree.read(arena, file.path, scout.bounds.file_bytes_max);
            const fresh = !read.too_big and !read.missing and std.hash.Fnv1a_64.hash(
                read.data,
            ) == version;
            if (fresh) continue;
            changed_count += 1;
            if (changed.items.len < CHANGED_MAX) {
                const label = if (file.display_path.len > 0) file.display_path else file.path;
                try changed.append(arena, label);
            }
        }
        if (checked == 0) return w.writeAll(
            "Source: not tracked for this result (no cited files recorded); rerun the query " ++
                "to check freshness.\n",
        );
        const note = if (r.files_cut) try arena.print(
            "; only the first {d} cited files are tracked",
            .{checked},
        ) else "";
        if (changed_count == 0) return w.print(
            "Source: unchanged since ({d} {s} checked{s}).\n",
            .{ checked, if (checked == 1) "file" else "files", note },
        );
        try w.writeAll("Source: changed or unreadable since: ");
        try write_label(w, arena, try std.mem.join(arena, ", ", changed.items));
        if (changed_count > changed.items.len) try w.print(
            " (+{d} more)",
            .{changed_count - changed.items.len},
        );
        try w.print(
            "{s}. Rerun the query or read these files before citing them.\n",
            .{note},
        );
    }
};

fn write_expired(
    w: *std.Io.Writer,
    arena: Allocator,
    record: Store.Record,
) (std.Io.Writer.Error || Allocator.Error)!void {
    var rerun: []const u8 = "rerun the original query";
    if (record.request_json.len > 0) {
        const value = std.json.parseFromSliceLeaky(JsonValue, arena, record.request_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        };
        if (query.get(value, "expand") != null) {
            rerun = "rerun the discovery query, then expand";
        } else if (value == .object) {
            var call: std.Io.Writer.Allocating = .init(arena);
            try call.writer.writeAll("tools.scout");
            try render.lua_value(&call.writer, arena, value, 0);
            if (call.written().len <= RERUN_CALL_BYTES_MAX) rerun = call.written();
        }
    }
    try w.writeAll("Expired: handle ");
    try render.label(w, record.handle);
    try w.print(" in this text no longer works (handles last {d} min and a clone does not carry them); rerun for live ones: {s}\n", .{
        @divExact(Store.REGISTRY_TTL_MS, 60_000), rerun,
    });
}

fn failure(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

fn scout_result(result: @import("../harness/catalog.zig").Result) Result {
    return .{
        .text = result.text,
        .details_json = result.details_json,
        .failed = result.failed,
        .nav = result.nav,
    };
}

const LIBRARY_RECALL_NEEDS_SCOPE = "library evidence requires read authorization";

fn display_path(
    arena: Allocator,
    checkout: []const u8,
    path: []const u8,
    used: []const LibraryRoots.Root,
) Allocator.Error![]const u8 {
    if (used.len == 0 or path.len == 0) return path;
    const native = if (std.fs.path.isAbsolute(path))
        path
    else
        try tree_module.canonical(arena, checkout, path);
    for (used) |root| {
        const relative = LibraryRoots.relative(root.path, native) orelse continue;
        return arena.print("{s}:{s}", .{ root.name, relative });
    }
    return path;
}

/// The request's scope as one label: its roots joined.
fn request_scope(
    arena: Allocator,
    presentation: *const LibraryRoots.Dispatch,
    checkout: []const u8,
    roots: []const []const u8,
) Allocator.Error![]const u8 {
    const request = presentation.request;
    const used = presentation.used.items;
    if (query.string_of(query.get(request, "path"))) |path| {
        if (path.len > 0) return display_path(arena, checkout, path, used);
    }
    var labels: [query.ROOTS_MAX][]const u8 = undefined;
    if (query.get(request, "paths")) |paths| {
        if (paths == .array and paths.array.items.len <= labels.len) {
            for (paths.array.items, 0..) |value, index| {
                const path = query.string_of(value) orelse "";
                labels[index] = try display_path(arena, checkout, path, used);
            }
            return std.mem.join(arena, ", ", labels[0..paths.array.items.len]);
        }
    }
    assert(roots.len <= labels.len);
    for (roots, 0..) |path, index| {
        labels[index] = try display_path(arena, checkout, path, used);
    }
    return std.mem.join(arena, ", ", labels[0..roots.len]);
}

fn request_json(arena: Allocator, request: JsonValue) Allocator.Error![]const u8 {
    var copy: std.json.ObjectMap = .empty;
    for (request.object.keys(), request.object.values()) |key, value| {
        if (std.mem.eql(u8, key, "json") or std.mem.eql(u8, key, "watch")) continue;
        try copy.put(arena, key, value);
    }
    return std.json.Stringify.valueAlloc(arena, JsonValue{ .object = copy }, .{});
}

fn write_label(
    w: *std.Io.Writer,
    arena: Allocator,
    text: []const u8,
) (std.Io.Writer.Error || Allocator.Error)!void {
    var out: std.Io.Writer.Allocating = .init(arena);
    try render.label(&out.writer, text);
    const label = out.written();
    if (label.len <= LABEL_BYTES_MAX) return w.writeAll(label);
    var k: usize = LABEL_BYTES_MAX;
    while (k > 0 and (label[k] & 0xC0) == 0x80) k -= 1;
    try w.print("{s}…", .{label[0..k]});
}

fn write_evidence(
    w: *std.Io.Writer,
    arena: Allocator,
    short: []const u8,
    scope: []const u8,
) (std.Io.Writer.Error || Allocator.Error)!void {
    try w.print("Evidence {s} (", .{short});
    try write_label(w, arena, scope);
    try w.writeAll("); recall: tools.scout{recall=");
    try render.lua_string(w, short);
    try w.writeAll("}\n");
}

/// Calls in flight in a scout catalog at most; codemode waits for each call before the next.
const PENDING_MAX: u32 = 8;
/// Scout call ids carry this bit; the inner catalog's ids never do.
pub const SCOUT_BIT: u32 = 1 << 31;

/// A tool catalog plus the scout tool. A scout call runs when it starts; its result waits in a
/// slot until it is waited for.
pub const ScoutCatalog = struct {
    gpa: Allocator,
    inner: Catalog,
    scout: *Scout,
    tools: []const Tool,
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    pub fn init(gpa: Allocator, inner: Catalog, scout: *Scout) Allocator.Error!ScoutCatalog {
        const inner_tools = inner.list();
        const tools = try gpa.alloc(Tool, inner_tools.len + 1);
        @memcpy(tools[0..inner_tools.len], inner_tools);
        tools[inner_tools.len] = TOOL;
        var out: ScoutCatalog = .{
            .gpa = gpa,
            .inner = inner,
            .scout = scout,
            .tools = tools,
            .slots = undefined,
        };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    pub fn deinit(scout_catalog: *ScoutCatalog) void {
        for (&scout_catalog.slots) |*slot| slot.memory.deinit();
        scout_catalog.gpa.free(scout_catalog.tools);
        scout_catalog.* = undefined;
    }

    pub fn catalog(scout_catalog: *ScoutCatalog) Catalog {
        return .{ .context = scout_catalog, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const scout_catalog: *ScoutCatalog = @ptrCast(@alignCast(context));
        return scout_catalog.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        structured: bool,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const scout_catalog: *ScoutCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, NAME)) {
            const id = try scout_catalog.inner.start(name, args_json, structured, stop);
            assert(@backingInt(id) & SCOUT_BIT == 0);
            return id;
        }
        for (&scout_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            slot.result = if (stop.load(.acquire))
                failure("interrupted")
            else
                try scout_catalog.scout.call(slot.memory.allocator(), args_json, structured);
            slot.used = true;
            return @fromBackingInt(SCOUT_BIT | @as(u32, @intCast(index)));
        }
        return error.OutOfMemory;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const scout_catalog: *ScoutCatalog = @ptrCast(@alignCast(context));
        const raw: u32 = @backingInt(id);
        if (raw & SCOUT_BIT == 0) return scout_catalog.inner.wait(id, arena);
        const index = raw & ~SCOUT_BIT;
        assert(index < PENDING_MAX);
        const slot = &scout_catalog.slots[index];
        assert(slot.used);
        slot.used = false;
        return .{
            .text = try arena.dupe(u8, slot.result.text),
            .details_json = try arena.dupe(u8, slot.result.details_json),
            .failed = slot.result.failed,
        };
    }
};
