//! The scout tool: `tools.scout{path, queries}` runs scout queries over the project tree, and
//! `tools.scout{recall=id}` prints a stored result again with the freshness of its files.
//! A readable result starts with its evidence line: its recall id, kept for this session.
//! `ScoutCatalog` adds the tool to a tool catalog, so codemode calls it like any other tool.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const secret_mask = @import("../agent/secret_mask.zig");
const JsonValue = std.json.Value;
const catalog_module = @import("../codemode/catalog.zig");
const context_budget = @import("../codemode/context_budget.zig");
const tree_module = @import("tree.zig");
const Finder = @import("finder.zig");
const Store = @import("store.zig");
const query = @import("query.zig");
const render = @import("render.zig");
const followup = @import("followup.zig");
const retention = @import("retention.zig");
const packet_module = @import("packet.zig");
const LibraryRoots = @import("../harness/library_roots.zig");
const confine = @import("../search/confine.zig");
const platform_paths = @import("../platform/paths.zig");

const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

pub const NAME = "scout";

/// The fields a recall takes.
const RecallField = enum { recall, json };

pub const DESCRIPTION =
    "Named id/op queries. Nothing known yet: path=\".\" first. run saves an " ++
    "investigation_id; expand={result_id,targets,op}; recall=\"s3-ab\" reprints a result. " ++
    "IDs are session-local; structured=true gives data. signature('scout'): ops, recipes.";

pub const SCHEMA =
    "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"paths\":{\"type\":" ++
    "\"array\",\"items\":{\"type\":\"string\"}},\"queries\":{\"type\":\"array\",\"items\":{\"t" ++
    "ype\":\"object\"}},\"view\":{\"enum\":[\"compact\",\"full\"]},\"investigation_id\":{\"" ++
    "type\":\"string\"},\"run\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"expand" ++
    "\":{\"type\":\"object\"},\"recall\":{\"type\":\"string\"},\"pattern\":{\"type\":\"string" ++
    "\"},\"symbol\":{\"type\":\"string\"},\"watch\":{\"type\":\"boolean\"}}}";

pub const TOOL: Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .read,
    .fields = &.{
        "path",
        "paths",
        "queries",
        "view",
        "investigation_id",
        "run",
        "expand",
        "recall",
        "pattern",
        "symbol",
        "watch",
    },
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
    watches: ?*Watches = null,
    secrets: ?*secret_mask.Known = null,
    /// The language server's references; null: syntax answers.
    semantic: ?query.Semantic = null,
    inventory_client: ?*@import("../lsp/client.zig").Client = null,
    inventory_settings: ?*const @import("../settings/languages.zig").Table = null,
    read_scope: ?tree_module.ReadScope = null,
    watch_scope: ?tree_module.ReadScope = null,
    library_roots: ?*LibraryRoots = null,
    searcher: ?*@import("../search/backends.zig") = null,

    pub fn access_tree(scout: *const Scout) tree_module.Tree {
        var tree = scout.tree;
        tree.checkout = if (scout.store) |store| store.root else tree.checkout;
        tree.read_scope = scout.read_scope orelse tree.read_scope;
        return tree;
    }

    pub fn now_ms(scout: *const Scout) i64 {
        return std.Io.Timestamp.now(scout.io, .awake).toMilliseconds();
    }

    /// Resolves effective bounds: when `scout.bounds` is at defaults and an active model
    /// `context_window` is scoped via `WindowGuard`, scales bounds dynamically from it.
    /// Explicit caller/test customizations to `scout.bounds` are preserved untouched.
    pub fn effective_bounds(scout: *const Scout) query.Bounds {
        const default_bounds: query.Bounds = .{};
        if (std.meta.eql(scout.bounds, default_bounds)) {
            if (context_budget.active()) |budget| {
                return query.Bounds.for_budget(budget);
            }
        }
        return scout.bounds;
    }

    /// One call: `args_json` as the model wrote it. `structured`: details hold the packet.
    pub fn call(
        scout: *Scout,
        arena: Allocator,
        args_json: []const u8,
        structured: bool,
    ) Allocator.Error!Result {
        var ticket: ?Watches.Registration = null;
        const result = try scout.execute(arena, args_json, structured, &ticket, .agent);
        if (ticket) |registration| try scout.watches.?.accept(&.{registration});
        return result;
    }

    pub fn execute(
        scout: *Scout,
        arena: Allocator,
        args_json: []const u8,
        structured: bool,
        ticket: ?*?Watches.Registration,
        receiver: enum { agent, subagent },
    ) Allocator.Error!Result {
        scout.io.checkCancel() catch |err| switch (err) {
            error.Canceled => {
                scout.io.recancel();
                return failure("scout cancelled");
            },
        };
        var request = std.json.parseFromSliceLeaky(
            JsonValue,
            arena,
            args_json,
            .{},
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure("scout arguments must be a JSON object"),
        };
        const explicit = query.get(request, "watch");
        const id = if (ticket != null and args_json.len <= Watches.QUERY_MAX and
            explicit != null and explicit.? == .bool)
            try Watches.key(arena, scout.access_tree().checkout, request)
        else
            null;
        if (id) |key| if (!explicit.?.bool) {
            if (scout.watches) |watches| watches.stop(key);
            return .{ .text = switch (receiver) {
                .agent => "Explore watch stopped.",
                .subagent => "scout watch stopped",
            } };
        };
        if (query.get(request, "recall")) |field| {
            if (field == .string) return scout.recall(arena, request);
        }
        if (request != .object) return failure("scout arguments must be an object");
        var access: CallTree = .init(scout.access_tree());
        defer access.deinit(scout.io);
        var dispatch: LibraryRoots.Dispatch = .{ .request = request };
        if (scout.library_roots) |roots| {
            dispatch = try roots.prepare(arena, request, .scout);
            if (dispatch.result) |result| return .{ .text = result.text, .failed = result.failed };
            request = dispatch.request;
        }
        const retained = try scout.retained_roots(arena, request);
        if (retained.len > 0) {
            const roots = scout.library_roots orelse
                return dispatch_failure(arena, &dispatch, LIBRARY_RECALL_NEEDS_SCOPE);
            access.use_full_policy(roots.scope orelse
                return dispatch_failure(arena, &dispatch, LIBRARY_RECALL_NEEDS_SCOPE));
            for (retained) |root| try add_library_root(arena, &dispatch, root);
        }
        // Scope follows the cleaned paths, not their spelling: `../`, case and drive forms.
        var scope_request = request;
        if (query.get(request, "path") == null and query.get(request, "paths") == null) {
            scope_request.object = try request.object.clone(arena);
            try scope_request.object.put(arena, "path", .{ .string = "." });
        }
        if (inventory_controls.blank_member(scope_request))
            return dispatch_failure(arena, &dispatch, "paths must contain nonempty strings");
        const parsed = try query.parse_roots(arena, scope_request, access.base.checkout);
        const cleaned = switch (parsed) {
            .request => |valid| valid.roots,
            .failure => |reason| return dispatch_failure(arena, &dispatch, reason),
        };
        const full_policy = dispatch.used.items.len > 0 or has_external(cleaned);
        const watching = if (explicit) |v| v == .bool and v.bool else false;
        if (watching and scout.watch_scope != null) {
            access.use_full_policy(scout.watch_scope);
        } else if (full_policy and access.full_scope == null) {
            access.use_full_policy(scout.full_read_scope());
        }
        // Admission before the stop, the controls and the route: the receiver's hard locks on
        // each root (a0301b53d:src/harness/scout_scopes.odin:45-58). The full read policy and
        // the external read scope apply later, on the pinned tree of the route.
        const admission = if (watching and scout.watch_scope != null)
            access.base
        else
            scout.access_tree();
        if (try admit(arena, admission, cleaned, dispatch.used.items)) |reason|
            return dispatch_failure(arena, &dispatch, reason);
        if (explicit) |watch| {
            if (watch == .bool and !watch.bool) return .{ .text = "scout watch stopped" };
        }
        if (request == .object and request.object.get("focus") != null) {
            return failure(FOCUS_REMOVED);
        }
        const route = try request_route(arena, request, has_external(cleaned));
        if (route == .failure) return failure(route.failure);
        if (!try access.pin_libraries(arena, dispatch.used.items)) {
            return dispatch_failure(arena, &dispatch, "scout library root unavailable");
        }
        if (access.base.read_scope != null) try access.pin_external(arena, cleaned);
        const context = scout.followup_context(access.view(), dispatch.used.items, full_policy);
        if (route == .inventory) {
            const opts = route.inventory;
            if (try inventory_packet.blocked(arena, context.tree, cleaned)) |reason|
                return dispatch_failure(arena, &dispatch, reason);
            const packet = switch (try inventory_packet.make(
                arena,
                &context,
                request,
                cleaned,
                opts,
                if (full_policy) null else scout.inventory_settings,
                if (full_policy) null else scout.inventory_client,
            )) {
                .failure => |reason| return dispatch_failure(arena, &dispatch, reason),
                .ready => |ready| ready,
            };
            const encoded = packet.encoded;
            const rows = if (opts.json) encoded else packet.text;
            var shown = rows;
            const bounds = scout.effective_bounds();
            const fits = rows.len + RECALL_FRAME_BYTES <= bounds.packet_bytes_max;
            const retain = !opts.json and !opts.watch and scout.session.len != 0 and fits;
            if (retain) if (scout.store) |store| {
                const scope = try request_scope(arena, &dispatch, context.tree.checkout, cleaned);
                if (try store.put_evidence(arena, .{
                    .text = rows,
                    .scope = scope,
                    .session = scout.session,
                    .roots = cleaned,
                    .library_rooted = dispatch.used.items.len != 0,
                    .library_roots = dispatch.used.items,
                }, scout.now_ms())) |short| {
                    var out: std.Io.Writer.Allocating = .init(arena);
                    write_evidence(&out.writer, arena, short, scope) catch return error.OutOfMemory;
                    out.writer.writeAll(rows) catch return error.OutOfMemory;
                    shown = out.written();
                }
            };
            var result = scout_result(try dispatch.with_problems(arena, .{
                .text = shown,
                .details_json = if (structured) encoded else "",
            }));
            if (opts.watch) {
                result.text = (try secret_mask.mask(arena, result.text, scout.secrets)).text;
                if (structured) result.details_json = (try secret_mask.mask_json(
                    arena,
                    result.details_json,
                    scout.secrets,
                )).text;
                if (id) |key| if (scout.watches != null) {
                    ticket.?.* = .{
                        .key = key,
                        .args = try arena.dupe(u8, args_json),
                        .json = opts.json,
                        .body = try watch_body(arena, opts.json, result.text),
                    };
                };
            }
            return result;
        }
        const outcome = switch (route) {
            .investigation => try followup.investigate(&context, arena, request),
            .expansion => try followup.expand(&context, arena, request),
            .composed => |composed| try scout.discover(arena, &context, composed),
            .inventory, .failure => unreachable,
        };
        const ready = switch (outcome) {
            .failure => |reason| return dispatch_failure(arena, &dispatch, reason),
            .stopped => return .{ .text = "scout watch stopped" },
            .ready => |made| made,
        };
        return scout.finish(arena, &dispatch, &ready, structured);
    }

    /// Recheck the gate before each replay; replay itself never registers a watch.
    pub fn refresh(
        scout: *Scout,
        arena: Allocator,
        gate: @import("../runner/agent.zig").Gate,
        stop: *std.atomic.Value(bool),
    ) Allocator.Error![]const []const u8 {
        var batch = try scout.stage(arena, gate, stop);
        defer batch.deinit();
        const notices = try arena.alloc([]const u8, batch.count);
        for (batch.changes[0..batch.count], notices) |*change, *out| {
            out.* = change.notice;
            batch.commit(change);
        }
        return notices;
    }

    pub fn stage(
        scout: *Scout,
        arena: Allocator,
        gate: @import("../runner/agent.zig").Gate,
        stop: *std.atomic.Value(bool),
    ) Allocator.Error!Watches.Batch {
        var batch: Watches.Batch = .{ .table = scout.watches };
        const w = batch.table orelse return batch;
        w.mutex.lockUncancelable(w.io);
        errdefer batch.deinit();
        for (w.items[0..w.count], 0..) |entry, index| {
            if (stop.load(.acquire)) break;
            switch (gate.check(.{
                .id = "scout-watch",
                .name = "scout",
                .args = entry.args,
                .stop = stop,
            })) {
                .allow => {},
                .deny, .ask => continue,
            }
            const result = try scout.execute(arena, entry.args, false, null, .agent);
            if (result.failed or stop.load(.acquire)) continue;
            const body = try watch_body(arena, entry.json, result.text);
            if (try w.changed(arena, index, body)) |change| {
                batch.changes[batch.count] = change;
                batch.count += 1;
                // The private lookup key can contain secrets absent from the masked body.
                const masked = try secret_mask.mask_watch(arena, change.notice, scout.secrets);
                batch.changes[batch.count - 1].notice = masked.text;
            }
        }
        return batch;
    }

    fn retained_roots(
        scout: *const Scout,
        arena: Allocator,
        request: JsonValue,
    ) Allocator.Error![]const LibraryRoots.Root {
        const store = scout.store orelse return &.{};
        const id = if (query.get(request, "investigation_id")) |value|
            query.string_of(value)
        else if (query.get(request, "expand")) |expansion|
            query.string_of(query.get(expansion, "result_id"))
        else
            null;
        return store.handle_roots(arena, scout.session, id orelse return &.{}, scout.now_ms());
    }

    /// The whole read policy for a path outside the checkout; Scout's own scope holds only
    /// the hard locks.
    fn full_read_scope(scout: *const Scout) ?tree_module.ReadScope {
        if (scout.library_roots) |roots| {
            if (roots.scope) |scope| return scope;
        }
        return scout.access_tree().read_scope;
    }

    fn followup_context(
        scout: *const Scout,
        tree: tree_module.Tree,
        library_roots: []const LibraryRoots.Root,
        full_policy: bool,
    ) followup.Context {
        return .{
            .io = scout.io,
            .tree = tree,
            .finder = scout.finder,
            .bounds = scout.effective_bounds(),
            // A language server opens by pathname, outside the operation's pinned handles.
            .semantic = if (full_policy) null else scout.semantic,
            .library_roots = library_roots,
            .store = scout.store,
            .session = scout.session,
        };
    }

    fn discover(
        scout: *Scout,
        arena: Allocator,
        context: *const followup.Context,
        request: JsonValue,
    ) Allocator.Error!followup.Outcome {
        const tree = context.tree;
        if (!request.object.contains("path") and !request.object.contains("paths"))
            return .{ .failure = "composed scout requires explicit path or paths" };
        if (request.object.get("view")) |view| {
            const name = query.string_of(view) orelse "";
            if (std.meta.stringToEnum(enum { compact, summary, paths, full }, name) == null) {
                return .{ .failure = try arena.print("view {f} is unknown: view must be " ++
                    "\"compact\" (identities; \"summary\" and " ++
                    "\"paths\" are aliases) or \"full\" " ++
                    "(bodies); narrow the listing with path or paths", .{std.json.fmt(
                    name,
                    .{},
                )}) };
            }
        }
        const parsed = switch (try query.parse_request(arena, request, tree.checkout)) {
            .request => |valid| valid,
            .failure => |reason| return .{ .failure = reason },
        };
        if (try followup.blocked_source(arena, tree, parsed.roots)) |reason|
            return .{ .failure = reason };
        if (try followup.blocked_selectors(arena, tree, parsed.queries)) |reason|
            return .{ .failure = reason };
        // A stop checks admission but reads no folder, ignore file or source.
        // This also applies to a missing source.
        if (query.get(request, "watch")) |watch| {
            if (watch == .bool and !watch.bool) return .stopped;
        }
        var result = switch (try query.run(
            arena,
            context.io,
            tree,
            scout.finder,
            parsed,
            scout.effective_bounds(),
            context.semantic,
        )) {
            .packet => |made| made,
            .failure => |reason| return .{ .failure = reason },
        };
        result.packet.retention = .{ .unavailable = "unavailable" };
        if (scout.store) |store| {
            try retention.retain(
                store,
                arena,
                scout.io,
                scout.session,
                request,
                &result,
                scout.now_ms(),
                context.library_roots,
            );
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
        const aliases: packet_module.PathAliases = .{
            .checkout = checkout,
            .roots = dispatch.used.items,
        };
        const result = &ready.result;
        const shown_packet = try packet_module.display_packet(arena, &result.packet, aliases);
        const shown_request = try render.display_request(arena, request, aliases);
        const listing = if (result.packet.investigation) |meta| meta.mode == .listing else false;
        if (ready.json or listing or result.packet.investigation != null or
            query.get(request, "expand") != null)
        {
            // The JSON packet names every path absolute, as the reference resolves its roots.
            const json_packet = try packet_module.display_packet(arena, &result.packet, .{
                .checkout = checkout,
                .roots = dispatch.used.items,
                .absolute = true,
            });
            const encoded = try packet_module.details(arena, &json_packet, null);
            const bounds = scout.effective_bounds();
            const bound = bounds.packet_bytes_max *| @as(u32, if (ready.json or listing) 1 else 4);
            if (encoded.len > bound) {
                const reason = if (listing)
                    "investigation listing exceeds output bound"
                else if (query.get(request, "expand") != null)
                    "expansion output budget exhausted; select fewer targets"
                else if (result.packet.investigation != null)
                    "investigation output bound; narrow query limits"
                else
                    "scout output budget exhausted; narrow query limit";
                return dispatch_failure(arena, dispatch, reason);
            }
            if (ready.json) return scout_result(try dispatch.with_problems(arena, .{
                .text = encoded,
                .details_json = if (structured) encoded else "",
            }));
        }
        const rows = render.render(arena, &shown_packet, shown_request, checkout) catch |e|
            switch (e) {
                // An allocating writer fails only when it cannot grow.
                error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
            };
        const bounds = scout.effective_bounds();
        if (rows.len > bounds.packet_bytes_max) return dispatch_failure(
            arena,
            dispatch,
            "scout packet exceeds output bound; narrow queries",
        );
        const scope = try request_scope(arena, dispatch, checkout, ready.roots);
        const short = try scout.remember(arena, dispatch, ready, rows, scope);
        var text = rows;
        if (short.len > 0) {
            var out: std.Io.Writer.Allocating = .init(arena);
            const w = &out.writer;
            write_evidence(w, arena, short, scope) catch return error.OutOfMemory;
            w.writeAll(rows) catch return error.OutOfMemory;
            text = out.written();
        }
        const details = if (structured)
            try packet_module.details(arena, &shown_packet, short)
        else
            "";
        // A diagnostic belongs to this call, not the retained evidence.
        return scout_result(try dispatch.with_problems(arena, .{
            .text = text,
            .details_json = details,
        }));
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
        if (rows.len + RECALL_FRAME_BYTES > scout.effective_bounds().packet_bytes_max) return "";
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
        const encoded = if (handle.len == 0) "" else try request_json(
            arena,
            try render.display_request(arena, presentation.request, .{
                .checkout = store.root,
                .roots = presentation.used.items,
            }),
        );
        const short = try store.put_evidence(arena, .{
            .session = scout.session,
            .scope = scope,
            .library_rooted = rooted,
            .library_roots = presentation.used.items,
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
        var access: CallTree = .init(scout.access_tree());
        defer access.deinit(scout.io);
        // A logical root is not a grant. Recheck the whole record under the current policy.
        if (r.library_rooted) {
            const roots = scout.library_roots orelse return failure(LIBRARY_RECALL_NEEDS_SCOPE);
            access.use_full_policy(roots.scope orelse return failure(LIBRARY_RECALL_NEEDS_SCOPE));
        } else if (has_external(r.roots)) {
            access.use_full_policy(scout.full_read_scope());
        }
        if (!try access.pin_libraries(arena, r.library_roots)) {
            return failure("scout library root unavailable");
        }
        if (access.base.read_scope != null) try access.pin_external(arena, r.roots);
        const tree = access.view();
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
        scout.write_recall(w, arena, r, tree, got.age_ms) catch return error.OutOfMemory;
        const text = out.written();
        if (text.len > scout.effective_bounds().packet_bytes_max) return failure(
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
        record.clone_parent = r.short;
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
        var access: CallTree = .init(scout.access_tree());
        defer access.deinit(scout.io);
        if (try access.pin_libraries(arena, r.library_roots)) {
            try access.pin_external(arena, r.roots);
            try scout.write_source(w, arena, r, access.view());
        } else {
            try w.writeAll("Source: library root unavailable; rerun to check freshness.\n");
        }
        if (r.handle.len > 0) try write_expired(w, arena, r);
        return w.writeAll(r.text);
    }

    fn write_recall(
        scout: *Scout,
        w: *std.Io.Writer,
        arena: Allocator,
        r: Store.Record,
        tree: tree_module.Tree,
        age_ms: i64,
    ) (std.Io.Writer.Error || Allocator.Error)!void {
        try w.print("Evidence {s} recalled, not rerun (scope: ", .{r.short});
        try write_label(w, arena, r.scope);
        try w.print("; stored {d} min ago", .{@divFloor(age_ms, 60_000)});
        if (r.clone_parent.len > 0) {
            try w.writeAll("; clone of parent ");
            try write_label(w, arena, r.clone_parent);
        }
        try w.writeAll(").\n");
        try scout.write_source(w, arena, r, tree);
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
        tree: tree_module.Tree,
    ) (std.Io.Writer.Error || Allocator.Error)!void {
        var checked: u32 = 0;
        var changed: std.ArrayList([]const u8) = .empty;
        var changed_count: u32 = 0;
        for (r.files) |file| {
            const version = file.version orelse continue;
            checked += 1;
            const read = try tree.read(arena, file.path, scout.effective_bounds().file_limit(true));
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

/// Owns only the extra root handles; the checkout handle belongs to the session.
/// Why the read scope of `tree` refuses one of `roots`; null: all admitted.
/// The admission checks a path as the model wrote it (a0301b53d:src/harness/scout_scopes.odin:
/// 45-58). A root under a used library root was written as `NAME:path`: the library read
/// policy on the route checks its real path, and an owner-only root can get a grant there.
fn admit(
    arena: Allocator,
    tree: tree_module.Tree,
    roots: []const []const u8,
    libraries: []const LibraryRoots.Root,
) Allocator.Error!?[]const u8 {
    for (roots) |root| {
        if (under_library(libraries, root)) continue;
        const reason = try tree.denied(arena, root);
        if (reason.len != 0) return try arena.print("scout blocked: {s}", .{reason});
    }
    return null;
}

fn under_library(libraries: []const LibraryRoots.Root, path: []const u8) bool {
    for (libraries) |library| {
        if (LibraryRoots.relative(library.path, path) != null) return true;
    }
    return false;
}

const CallTree = struct {
    base: tree_module.Tree,
    disk: ?tree_module.DiskTree,
    pins: std.ArrayList(tree_module.Pin) = .empty,
    /// The policy that `checked_read` applies to stored spellings; null: the base scope.
    full_scope: ?tree_module.ReadScope = null,

    const STORED_PATH_UNKNOWN = "the read policy cannot see this path's stored name";

    fn init(base: tree_module.Tree) CallTree {
        return .{ .base = base, .disk = base.disk_copy() };
    }

    fn deinit(access: *CallTree, io: std.Io) void {
        for (access.pins.items) |pin| pin.dir.close(io);
        access.* = undefined;
    }

    fn view(access: *CallTree) tree_module.Tree {
        const disk = if (access.disk) |*disk| disk else return access.base;
        disk.pins = access.pins.items;
        var result = disk.tree();
        result.checkout = access.base.checkout;
        result.read_scope = access.base.read_scope;
        return result;
    }

    fn pin_libraries(
        access: *CallTree,
        arena: Allocator,
        roots: []const LibraryRoots.Root,
    ) Allocator.Error!bool {
        const disk = access.disk orelse return true;
        const checkout = try tree_module.slash_path(arena, access.base.checkout);
        for (roots) |root| {
            const full = try tree_module.slash_path(arena, root.path);
            const relative = if (checkout.len > 0) tree_module.relative(checkout, full) else null;
            const prefix = if (relative) |tail| (if (tail.len == 0) "." else tail) else full;
            try access.pins.ensureUnusedCapacity(arena, 1);
            const dir = if (relative) |tail|
                confine.open_dir(disk.io, disk.root, tail) catch return false
            else
                confine.open_absolute_dir(disk.io, root.path) catch return false;
            access.pins.appendAssumeCapacity(.{ .prefix = prefix, .dir = dir });
        }
        return true;
    }

    /// The tree checks reads through `checked_read`. The call tree must not move after this.
    fn use_full_policy(access: *CallTree, scope: ?tree_module.ReadScope) void {
        access.full_scope = scope;
        access.base.read_scope = if (scope != null)
            .{ .context = access, .check = checked_read }
        else
            null;
    }

    /// The full policy sees the name the file system stores, read from an opened handle:
    /// a case variant of a denied path or a replaced root then gets the stored path's verdict.
    fn checked_read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error![]const u8 {
        const access: *const CallTree = @ptrCast(@alignCast(context));
        const scope = access.full_scope.?;
        const target = try access.stored_path(arena, path) orelse return STORED_PATH_UNKNOWN;
        // A grant card names scout, the tool that reads.
        return scope.tool_refusal(arena, .scout, target);
    }

    /// The final path of `path` (canonical, native) through the operation's handles. A missing
    /// entry keeps its lexical path: there are no bytes to read. Null: it opens but its final
    /// path is unknown.
    fn stored_path(
        access: *const CallTree,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!?[]const u8 {
        var disk = access.disk orelse return path;
        disk.pins = access.pins.items;
        const slash = try tree_module.slash_path(arena, path);
        const checkout = try tree_module.slash_path(arena, access.base.checkout);
        const inner = if (checkout.len > 0) tree_module.relative(checkout, slash) else null;
        const location = disk.locate(inner orelse slash) orelse return path;
        const opened = confine.open_entry(disk.io, location.dir, location.path) catch |err|
            switch (err) {
                error.Missing => return path,
                else => return null,
            };
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = switch (opened) {
            .file => |file| real: {
                defer file.close(disk.io);
                break :real file.realPath(disk.io, &buffer) catch return null;
            },
            .folder => |dir| real: {
                defer dir.close(disk.io);
                break :real dir.realPath(disk.io, &buffer) catch return null;
            },
        };
        return platform_paths.display_path(arena, .native, buffer[0..size]) catch |err|
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
    }

    fn pin_external(
        access: *CallTree,
        arena: Allocator,
        roots: []const []const u8,
    ) Allocator.Error!void {
        const disk = access.disk orelse return;
        paths: for (roots) |path| {
            if (!std.fs.path.isAbsolute(path)) continue;
            for (access.pins.items) |pin| {
                if (tree_module.relative(pin.prefix, path) != null) continue :paths;
            }
            try access.pins.ensureUnusedCapacity(arena, 1);
            const pinned: tree_module.Pin = if (confine.open_absolute_dir(disk.io, path)) |dir|
                .{ .prefix = path, .dir = dir }
            else |_| file: {
                const parent = std.fs.path.dirname(path) orelse continue;
                const dir = confine.open_absolute_dir(disk.io, parent) catch continue;
                break :file .{ .prefix = parent, .dir = dir };
            };
            access.pins.appendAssumeCapacity(pinned);
        }
    }
};

/// A plain scout made into a composed one, or why it cannot run.
pub const Watches = @import("watch.zig");
const inventory_controls = @import("inventory_controls.zig");
const inventory_packet = @import("inventory_packet.zig");
const Route = union(enum) {
    investigation,
    expansion,
    composed: JsonValue,
    inventory: inventory_controls.Options,
    failure: []const u8,
};

/// Select the route after admission. Only plain requests need an implicit query.
fn request_route(
    arena: Allocator,
    request: JsonValue,
    external: bool,
) Allocator.Error!Route {
    const object = request.object;
    if (object.contains("investigation_id") or object.contains("run")) return .investigation;
    if (object.contains("expand")) return .expansion;
    if (object.contains("queries")) return .{ .composed = request };
    if (object.get("mode")) |mode| {
        if (mode == .string and mode.string.len > 0) return inventory_request(arena, request);
    }
    const symbol = object.get("symbol");
    const pattern = object.get("pattern");
    if (symbol != null and pattern != null) {
        return .{ .failure = "use queries to combine symbol and pattern" };
    }
    var composed: std.json.ObjectMap = .empty;
    var it = object.iterator();
    while (it.next()) |entry| {
        try composed.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    if (object.get("path") == null and object.get("paths") == null) {
        try composed.put(arena, "path", .{ .string = "." });
    }
    _ = composed.orderedRemove("symbol");
    _ = composed.orderedRemove("pattern");
    if (symbol == null and pattern == null) {
        if (external) return inventory_request(arena, request);
        for ([_][]const u8{ "depth", "offset", "limit", "watch" }) |key| {
            if (object.contains(key)) return inventory_request(arena, request);
        }
    }
    var spec: std.json.ObjectMap = .empty;
    if (symbol) |value| {
        try spec.put(arena, "id", .{ .string = "symbols" });
        try spec.put(arena, "op", .{ .string = "symbols" });
        try spec.put(arena, "symbol", value);
    } else if (pattern) |value| {
        try spec.put(arena, "id", .{ .string = "occurrences" });
        try spec.put(arena, "op", .{ .string = "occurrences" });
        try spec.put(arena, "pattern", value);
    } else {
        try spec.put(arena, "id", .{ .string = "orientation" });
        try spec.put(arena, "op", .{ .string = "orient" });
    }
    var queries = std.json.Array.init(arena);
    try queries.append(.{ .object = spec });
    try composed.put(arena, "queries", .{ .array = queries });
    return .{ .composed = .{ .object = composed } };
}

fn inventory_request(arena: Allocator, request: JsonValue) Allocator.Error!Route {
    return switch (try @import("inventory_controls.zig").parse(arena, request)) {
        .failure => |reason| .{ .failure = reason },
        .ready => |opts| .{ .inventory = opts },
    };
}

fn has_external(roots: []const []const u8) bool {
    for (roots) |root| {
        if (std.fs.path.isAbsolute(root)) return true;
    }
    return false;
}

fn add_library_root(
    arena: Allocator,
    dispatch: *LibraryRoots.Dispatch,
    root: LibraryRoots.Root,
) Allocator.Error!void {
    for (dispatch.used.items) |used| {
        if (std.mem.eql(u8, used.path, root.path)) return;
    }
    const index = for (dispatch.used.items, 0..) |used, index| {
        if (root.path.len > used.path.len) break index;
    } else dispatch.used.items.len;
    try dispatch.used.insert(arena, index, root);
}

fn dispatch_failure(
    arena: Allocator,
    dispatch: *const LibraryRoots.Dispatch,
    reason: []const u8,
) Allocator.Error!Result {
    return scout_result(try dispatch.with_problems(arena, .{ .text = reason, .failed = true }));
}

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

fn watch_body(arena: Allocator, json: bool, text: []const u8) Allocator.Error![]const u8 {
    if (!json) return text;
    const page = std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text,
    };
    return query.string_of(query.get(page, "text")) orelse "";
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

/// The answer to the removed focus control: the calls that take its place.
const FOCUS_REMOVED = "focus is not supported; use tools.scout{path=\"src\",queries={{id=\"s\"," ++
    "op=\"symbols\",symbol=\"Name\"}}} or tools.scout{path=\"src\"} for orientation";

fn display_path(
    arena: Allocator,
    checkout: []const u8,
    path: []const u8,
    used: []const LibraryRoots.Root,
) Allocator.Error![]const u8 {
    const aliases: packet_module.PathAliases = .{ .checkout = checkout, .roots = used };
    return aliases.path(arena, path);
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
        ticket: ?Watches.Registration = null,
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
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const scout_catalog: *ScoutCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, NAME)) {
            const id = try scout_catalog.inner.start_with(name, args_json, options, stop);
            assert(@backingInt(id) & SCOUT_BIT == 0);
            return id;
        }
        for (&scout_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            slot.ticket = null;
            slot.result = if (stop.load(.acquire))
                failure("interrupted")
            else
                try scout_catalog.scout.execute(
                    slot.memory.allocator(),
                    args_json,
                    options.structured,
                    &slot.ticket,
                    .agent,
                );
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
        const result: Result = .{
            .text = try arena.dupe(u8, slot.result.text),
            .details_json = try arena.dupe(u8, slot.result.details_json),
            .failed = slot.result.failed,
        };
        if (slot.ticket) |registration| try scout_catalog.scout.watches.?.accept(&.{registration});
        return result;
    }
};

// reference: src/harness/scout_render_test.odin:113
test "ledger scout: render bound and status" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = tmp.dir };
    var find: @import("line_finder.zig").LineFinder = .{};
    var scout: Scout = .{
        .io = testing.io,
        .tree = disk.tree(),
        .finder = find.finder(),
        .store = null,
        .session = "",
    };
    var ready: followup.Ready = .{ .result = .{ .packet = .{} }, .roots = &.{}, .json = false };
    const dispatch: LibraryRoots.Dispatch = .{ .request = .null };
    const packet = &ready.result.packet;
    var query_result: packet_module.QueryResult = .{ .id = "q", .op = .body, .coverage = .lsp };
    const group = try query_result.group(arena, "a.odin");
    const huge = try arena.alloc(u8, query.PACKET_BYTES_MAX);
    @memset(huge, 'x');
    try group.ranges.append(arena, .{ .path = "a.odin", .first = 1, .last = 1, .text = huge });
    try packet.queries.append(arena, query_result);
    const bounded = try scout.finish(arena, &dispatch, &ready, false);
    try testing.expect(bounded.failed);
    try testing.expect(std.mem.find(u8, bounded.text, "exceeds output bound") != null);

    packet.queries.clearRetainingCapacity();
    try packet.queries.appendSlice(arena, &.{
        .{
            .id = "syntax",
            .op = .symbols,
            .status = .unavailable,
            .partial = true,
            .coverage = .lsp,
            .detail = "grammar unavailable; shared budget exhausted",
        },
        .{
            .id = "budget",
            .op = .body,
            .status = .budget_exhausted,
            .partial = true,
            .coverage = .lsp,
        },
    });
    const states = try scout.finish(arena, &dispatch, &ready, false);
    for ([_][]const u8{
        "unavailable; partial",      "grammar unavailable; shared budget exhausted",
        "budget_exhausted; partial",
    }) |expected| try testing.expect(std.mem.find(u8, states.text, expected) != null);

    const recipe = try std.json.parseFromSliceLeaky(JsonValue, arena,
        \\[{"id":"body","op":"body","path":"SECRET_PATH","symbol":"SECRET_SYMBOL",
        \\ "text":"SECRET_BODY"}]
    , .{});
    packet.queries.clearRetainingCapacity();
    packet.investigation = .{ .id = "scout:stored", .mode = .{ .listing = recipe.array.items } };
    const listing = try scout.finish(arena, &dispatch, &ready, false);
    try testing.expect(std.mem.find(u8, listing.text, "[stored; not executed]") != null);
    try testing.expect(std.mem.find(u8, listing.text, "SECRET") == null);
}

pub const repo_query = @import("repo_query.zig");
pub const file_query = @import("file_query.zig");
pub const dep_graph = @import("dep_graph.zig");
pub const git_query = @import("git_query.zig");

test {
    _ = repo_query;
    _ = file_query;
    _ = dep_graph;
    _ = git_query;
    _ = @import("repo_query_test.zig");
    _ = @import("repo_query_bench_test.zig");
    _ = @import("file_query_test.zig");
    _ = @import("dep_graph_test.zig");
    _ = @import("git_query_test.zig");
    _ = @import("../syntax/universal.zig");
    _ = @import("../syntax/universal_test.zig");
    _ = @import("../syntax/ast_query.zig");
}
