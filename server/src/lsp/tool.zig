//! The lsp tool: `tools.lsp{action, path, line?, symbol?, column?}` and the `lsp{}` helper ask
//! the file's language server for a definition, references, hover text, the document symbols or
//! the diagnostics (client.zig). Without a server one line says why and the definition finder
//! answers. `LspCatalog` adds the tool to a tool catalog, so codemode calls it like any other.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const languages = @import("../settings/languages.zig");
const client_module = @import("client.zig");
const config_module = @import("config.zig");
const query = @import("../scout/query.zig");

const Catalog = catalog_module.Catalog;
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;
const Client = client_module.Client;
const Kind = client_module.Kind;

pub const NAME = "lsp";

pub const DESCRIPTION = "Navigate before reading or editing: definition (docs, body at " ++
    "path:line), references (callers, uses), hover (types, docs), symbols (outline of path or project search by query), " ++
    "diagnostics (the server's errors and warnings of path). symbol: the name (its line with " ++
    "line=); without a symbol, line and column (1-based) give the place.";

pub const SCHEMA =
    "{\"type\":\"object\",\"required\":[\"action\"]," ++
    "\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"definition\",\"references\"," ++
    "\"hover\",\"symbols\",\"diagnostics\"]},\"path\":{\"type\":\"string\"}," ++
    "\"query\":{\"type\":\"string\",\"description\":\"symbols: project search\"}," ++
    "\"line\":{\"type\":\"integer\",\"description\":\"1-based (default: symbol's line)\"}," ++
    "\"symbol\":{\"type\":\"string\"},\"column\":{\"" ++
    "type\":\"integer\",\"description\":\"1-based," ++
    " without symbol\"},\"server\":{\"type\":\"string\",\"description\":\"when a result " ++
    "asks\"}}}";

pub const TOOL: Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .read,
    .fields = &.{ "action", "path", "line", "symbol", "column", "query", "server" },
};

const Args = struct {
    action: []const u8,
    path: []const u8 = "",
    query: []const u8 = "",
    line: u32 = 0,
    symbol: []const u8 = "",
    column: u32 = 0,
    server: []const u8 = "",
};

const USAGE = "lsp{action=\"definition\"|\"references\"|\"hover\"|\"symbols\"|\"diagnostics\", " ++
    "path=\"src/a.zig\", symbol=\"name\", line=12, column=5}";

/// Relation rows one scout question returns at most, and rows taken from one server answer.
const RELATIONS: u32 = 4;
const RELATION_TARGETS: u32 = 8;
/// The seed source of a relation question: its path bytes, its folders and its size at most.
const RELATION_PATH_BYTES_MAX: u32 = 4096;
const RELATION_PATH_DEPTH_MAX: u32 = 64;
const RELATION_FILE_BYTES_MAX: u32 = 256 * 1024;

pub const LspTool = struct {
    client: *Client,
    /// The language table of the session's settings; it must outlive the tool.
    table: *const languages.Table,

    /// One call: `args_json` as the model wrote it. `structured`: details hold the rows.
    pub fn call(
        tool: *LspTool,
        arena: Allocator,
        args_json: []const u8,
        structured: bool,
    ) Allocator.Error!Result {
        return tool.call_with(arena, args_json, .{ .structured = structured });
    }

    fn call_with(
        tool: *LspTool,
        arena: Allocator,
        args_json: []const u8,
        options: catalog_module.StartOptions,
    ) Allocator.Error!Result {
        const args = std.json.parseFromSliceLeaky(
            Args,
            arena,
            args_json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failure(
                try arena.print("lsp: the arguments do not fit ({t}); {s}", .{ err, USAGE }),
            ),
        };
        var result = try tool.respond(arena, args, options);
        // The first answer of a session names the servers (one line), so a later server= is a
        // known name.
        if (!tool.client.introduced.swap(true, .acq_rel)) {
            const client_options = tool.client.options;
            const line = try config_module.servers_line(
                arena,
                client_options.io,
                client_options.path_env,
                tool.table,
            );
            result.text = try arena.print("{s}\n({s})", .{ result.text, line });
        }
        return result;
    }

    fn respond(
        tool: *LspTool,
        arena: Allocator,
        args: Args,
        options: catalog_module.StartOptions,
    ) Allocator.Error!Result {
        const kind = std.meta.stringToEnum(Kind, args.action) orelse {
            return failure(
                try arena.print(
                    "lsp: action is definition, references, hover, symbols or diagnostics (not {f})",
                    .{std.json.fmt(args.action, .{})},
                ),
            );
        };
        if (args.path.len == 0 and kind == .diagnostics)
            return failure("lsp: diagnostics takes path (a file)");
        if (args.path.len == 0 and kind == .symbols and args.query.len == 0)
            return failure("lsp: a path is required; " ++ USAGE);
        const answer = try tool.client.ask(arena, tool.table, .{
            .kind = kind,
            .path = args.path,
            .query = args.query,
            .line = args.line,
            .symbol = args.symbol,
            .column = args.column,
            .server = args.server,
        });
        if (answer.failed) {
            var result = failure(answer.text);
            if (options.script) result.details_json = try navigation_facts(arena, answer);
            if (answer.fallback_path.len > 0) result.nav = try arena.print(
                "Syntax-only fallback: tools.read{{path={f},outline=true}} (bounded to this file). " ++
                    "This is not semantic references or passing diagnostics.",
                .{std.json.fmt(answer.fallback_path, .{})},
            );
            return result;
        }
        const details = if (options.structured) try std.json.Stringify.valueAlloc(arena, .{
            .text = answer.text,
            .source = @tagName(answer.source),
            .items = answer.items,
            .truncated = answer.truncated,
        }, .{}) else "";
        return .{
            .text = answer.text,
            .details_json = if (options.script and !options.structured)
                try navigation_facts(arena, answer)
            else
                details,
        };
    }

    const NavigationOutcome = enum { Found, Empty, Failed, Timeout };

    fn navigation_facts(arena: Allocator, answer: client_module.Answer) Allocator.Error![]const u8 {
        const outcome: NavigationOutcome = switch (answer.outcome) {
            .timeout => .Timeout,
            .unavailable, .startup, .failed => .Failed,
            .answered => if (answer.failed) .Failed else if (answer.items.len == 0)
                .Empty
            else
                .Found,
        };
        const Facts = struct {
            outcome: NavigationOutcome,
            count: usize,
            navigation: ?struct { items: []const client_module.Item, truncated: bool } = null,
        };
        return std.json.Stringify.valueAlloc(arena, Facts{
            .outcome = outcome,
            .count = if (outcome == .Found) answer.items.len else 0,
            .navigation = if (outcome == .Found)
                .{ .items = answer.items, .truncated = answer.truncated }
            else
                null,
        }, .{ .emit_null_optional_fields = false });
    }

    /// Scout's semantic seam over this tool's client.
    pub fn semantic(tool: *LspTool) query.Semantic {
        return .{ .context = tool, .relations = semantic_relations };
    }

    fn semantic_relations(
        context: *anyopaque,
        arena: Allocator,
        question: query.SemanticQuestion,
    ) Allocator.Error!query.SemanticAnswer {
        const tool: *LspTool = @ptrCast(@alignCast(context));
        // Before any language server IO: the cancel, then the deadline, then the source.
        if (question.cancelled) return .{
            .status = .cancelled,
            .detail = "scout cancelled before language server IO",
        };
        const within_ns = @min(
            query.SEMANTIC_WAIT_NS,
            question.deadline_ns orelse query.SEMANTIC_WAIT_NS,
        );
        if (within_ns == 0) return .{
            .status = .timeout,
            .detail = "scout deadline reached before language server IO",
        };
        if (!try tool.relation_source(arena, question)) return .{
            .status = .blocked,
            .detail = "source is not admitted bounded regular source",
        };
        const answer = try tool.client.ask(arena, tool.table, .{
            .kind = switch (question.relation) {
                .definition => .definition,
                .references => .references,
            },
            .path = question.path,
            .line = question.line,
            .symbol = question.name,
            .within_ns = within_ns,
            .route = .scout,
        });
        if (answer.source == .server and !answer.failed) {
            return relations_of(arena, question, answer.items);
        }
        // The no-server line, or the first line of a fallback or a failure, says why the
        // server did not answer.
        const end = std.mem.findScalar(u8, answer.text, '\n') orelse answer.text.len;
        const first = answer.text[0..end];
        const why = if (answer.miss.len > 0) answer.miss else if (answer.reason.len > 0)
            answer.reason
        else
            std.mem.trimEnd(
                u8,
                if (std.mem.startsWith(u8, first, "lsp: ")) first["lsp: ".len..] else first,
                ".",
            );
        return .{
            .status = switch (answer.outcome) {
                .answered, .failed => .@"error",
                .unavailable => .unavailable,
                .startup => .startup,
                .timeout => .timeout,
            },
            .detail = try relation_detail(arena, why, 0, 0),
            .partial = true,
        };
    }

    /// The seed's source is a clean path under the scan root, reached through folders only, and
    /// a regular file of at most RELATION_FILE_BYTES_MAX bytes.
    fn relation_source(
        tool: *LspTool,
        arena: Allocator,
        question: query.SemanticQuestion,
    ) Allocator.Error!bool {
        const io = tool.client.options.io;
        const workspace = tool.client.options.workspace;
        const root = try std.fs.path.resolve(arena, &.{ workspace, question.root });
        const path = try std.fs.path.join(arena, &.{ workspace, question.path });
        if (path.len > RELATION_PATH_BYTES_MAX) return false;
        if (!std.mem.eql(u8, try std.fs.path.resolve(arena, &.{path}), path)) return false;
        if (!std.mem.eql(u8, path, root)) {
            if (!std.mem.startsWith(u8, path, root)) return false;
            if (path.len == root.len or !std.fs.path.isSep(path[root.len])) return false;
        }
        var components: u32 = 0;
        for (1..path.len + 1) |end| {
            if (end != path.len and !std.fs.path.isSep(path[end])) continue;
            components += 1;
            if (components > RELATION_PATH_DEPTH_MAX) return false;
            const stat = std.Io.Dir.cwd().statFile(io, path[0..end], .{
                .follow_symlinks = false,
            }) catch return false;
            if (end < path.len) {
                if (stat.kind != .directory) return false;
            } else if (stat.kind != .file or stat.size > RELATION_FILE_BYTES_MAX) return false;
        }
        return true;
    }

    /// The server's locations as rows, within the relation bounds: from the question's offset,
    /// at most RELATION_TARGETS and at most min(limit, RELATIONS); the place asked about is
    /// not a row.
    fn relations_of(
        arena: Allocator,
        question: query.SemanticQuestion,
        items: []const client_module.Item,
    ) Allocator.Error!query.SemanticAnswer {
        const limit = @max(@min(question.limit, RELATIONS), 1);
        var rows: std.ArrayList(query.SemanticRow) = .empty;
        var rejected: u32 = 0;
        var omitted: u32 = 0;
        var more = false;
        var next: u32 = 0;
        const start = @min(question.offset, items.len);
        for (items[start..], start..) |item, n| {
            if (n - start >= RELATION_TARGETS or rows.items.len >= limit) {
                omitted = @intCast(items.len - n);
                more = true;
                next = @intCast(n);
                break;
            }
            if (std.mem.eql(u8, item.path, question.path) and item.line == question.line) {
                rejected += 1;
                continue;
            }
            const row: query.SemanticRow = .{
                .path = item.path,
                .first = item.line,
                .last = item.line,
            };
            var duplicate = false;
            for (rows.items) |old| duplicate = duplicate or
                (std.mem.eql(u8, old.path, row.path) and old.first == row.first);
            if (!duplicate) try rows.append(arena, row);
        }
        const found = rows.items.len > 0;
        return .{
            .status = if (found) .confirmed else .empty,
            .detail = try relation_detail(
                arena,
                if (found)
                    "LSP-confirmed bounded definition/reference relations; " ++
                        "not a complete call graph"
                else
                    "no admitted relations in bounded LSP results; not proof of absence",
                rejected,
                omitted,
            ),
            .rows = rows.items,
            .partial = rejected > 0 or omitted > 0,
            .more = more,
            .next = next,
        };
    }

    fn relation_detail(
        arena: Allocator,
        why: []const u8,
        rejected: u32,
        omitted: u32,
    ) Allocator.Error![]const u8 {
        return arena.print(
            "{s}; rejected targets {d}; omitted returned targets {d}; bounds: 2 seeds, " ++
                "4 requests, 8 targets/request, 4 edges; unqueried relations unknown",
            .{ why, rejected, omitted },
        );
    }
};

/// The bounds of one scout question to the language server, after each detail that is not a
/// confirmation. Scout sends one seed and one request, so no target is rejected or omitted.
const SEMANTIC_BOUNDS = "; rejected targets 0; omitted returned targets 0; bounds: 2 seeds, " ++
    "4 requests, 8 targets/request, 4 edges; unqueried relations unknown";

fn failure(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

/// Calls in flight in an lsp catalog at most; codemode waits for each call before the next.
const PENDING_MAX: u32 = 8;
/// Lsp call ids carry this bit; the inner catalog's ids never do. Each catalog layer has its
/// own bit (the session catalog's test checks it).
pub const LSP_BIT: u32 = 1 << 27;

/// A tool catalog plus the lsp tool. An lsp call runs when it starts; its result waits in a
/// slot until it is waited for.
pub const LspCatalog = struct {
    gpa: Allocator,
    inner: Catalog,
    tool: *LspTool,
    tools: []const Tool,
    slots: [PENDING_MAX]Slot,

    const Slot = struct {
        used: bool = false,
        memory: std.heap.ArenaAllocator,
        result: Result = .{ .text = "" },
    };

    const VTABLE: Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    pub fn init(gpa: Allocator, inner: Catalog, tool: *LspTool) Allocator.Error!LspCatalog {
        const inner_tools = inner.list();
        const tools = try gpa.alloc(Tool, inner_tools.len + 1);
        @memcpy(tools[0..inner_tools.len], inner_tools);
        tools[inner_tools.len] = TOOL;
        var out: LspCatalog = .{
            .gpa = gpa,
            .inner = inner,
            .tool = tool,
            .tools = tools,
            .slots = undefined,
        };
        for (&out.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return out;
    }

    pub fn deinit(lsp_catalog: *LspCatalog) void {
        for (&lsp_catalog.slots) |*slot| slot.memory.deinit();
        lsp_catalog.gpa.free(lsp_catalog.tools);
        lsp_catalog.* = undefined;
    }

    pub fn catalog(lsp_catalog: *LspCatalog) Catalog {
        return .{ .context = lsp_catalog, .vtable = &VTABLE };
    }

    fn list(context: *anyopaque) []const Tool {
        const lsp_catalog: *LspCatalog = @ptrCast(@alignCast(context));
        return lsp_catalog.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const lsp_catalog: *LspCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, NAME)) {
            const id = try lsp_catalog.inner.start_with(name, args_json, options, stop);
            assert(@backingInt(id) & LSP_BIT == 0);
            return id;
        }
        for (&lsp_catalog.slots, 0..) |*slot, index| {
            if (slot.used) continue;
            _ = slot.memory.reset(.retain_capacity);
            slot.result = if (stop.load(.acquire))
                failure("interrupted")
            else
                try lsp_catalog.tool.call_with(slot.memory.allocator(), args_json, options);
            if (stop.load(.acquire)) slot.result.nav = "";
            slot.used = true;
            return @fromBackingInt(LSP_BIT | @as(u32, @intCast(index)));
        }
        return error.OutOfMemory;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const lsp_catalog: *LspCatalog = @ptrCast(@alignCast(context));
        const raw: u32 = @backingInt(id);
        if (raw & LSP_BIT == 0) return lsp_catalog.inner.wait(id, arena);
        const index = raw & ~LSP_BIT;
        assert(index < PENDING_MAX);
        const slot = &lsp_catalog.slots[index];
        assert(slot.used);
        slot.used = false;
        return .{
            .text = try arena.dupe(u8, slot.result.text),
            .details_json = try arena.dupe(u8, slot.result.details_json),
            .failed = slot.result.failed,
            .nav = try arena.dupe(u8, slot.result.nav),
        };
    }
};
