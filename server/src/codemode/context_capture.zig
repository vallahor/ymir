//! Turns the `context` table of workflow.start into items that a run row can hold. A value whose
//! whole query is in the lazy plan store becomes its Lua text; any other value becomes its JSON.

const std = @import("std");
const eval = @import("../lua/eval.zig");
const value = @import("../lua/value.zig");
const json = @import("../lua/json.zig");
const data_helpers = @import("data_helpers.zig");
const lazy_collection = @import("lazy_collection.zig");
const workflow_context = @import("../subagent/workflow_context.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;
const Item = workflow_context.Item;
const NIL = value.NIL;

const USAGE = "workflow.start: context is a table of named values, as context={wake=symbols{...}}";
/// The longest Lua text of one query; a longer one (a large key list) goes as its value.
const SOURCE_BYTES_MAX: u32 = 8 << 10;
/// The longest JSON text of one value.
const VALUE_BYTES_MAX: u32 = 32 << 10;
const DEPTH_MAX: u32 = 16;

pub const Captured = struct {
    items: []const Item,
    /// One line on each item, for the result of workflow.start.
    receipt: []const u8,
};

/// Runs each value once, so that the caller sees an empty or failed one. A failure stays in its
/// item: only a wrong shape of `context` throws.
/// `root` is the checkout of the caller: a path below it becomes relative to each agent's own.
pub fn capture(ev: *Eval, context: Value, root: []const u8) LuaFailure!Captured {
    if (context.kind != .table) return eval.throw(ev, USAGE);
    const table = context.u.t;
    if (ev.o.tables.items(.lazy_plan)[@backingInt(table)] != 0) return eval.throw(ev, USAGE);
    var entries: std.ArrayList(struct { key: []const u8, val: Value }) = .empty;
    var it: json.Entries = .{};
    while (it.next(&ev.o, table)) |entry| {
        if (entry.k.kind != .string) return eval.throw(ev, USAGE);
        const key = try ev.arena.dupe(u8, value.as_str(&ev.o, entry.k));
        try entries.append(ev.arena, .{ .key = key, .val = entry.v });
    }
    var items: std.ArrayList(Item) = .empty;
    var receipt: std.ArrayList(u8) = .empty;
    try receipt.appendSlice(ev.arena, "context:");
    var used: usize = 0;
    for (entries.items) |entry| {
        try receipt.print(ev.arena, "\n  {s}: ", .{entry.key});
        var item = try capture_item(ev, entry.key, entry.val, root, &receipt);
        const size = (try workflow_context.encode(ev.arena, &.{item})).len;
        if (items.items.len == workflow_context.ITEMS_MAX) {
            // The text of the item ends its line: the limit goes after it.
            try receipt.print(ev.arena, "; not sent: at most {d} items", .{
                workflow_context.ITEMS_MAX,
            });
            continue;
        }
        if (used + size > workflow_context.DATA_BYTES_MAX) {
            try receipt.print(ev.arena, "; not sent: the context is over {d} bytes", .{
                workflow_context.DATA_BYTES_MAX,
            });
            item = .{ .key = entry.key, .note = "not sent: the context was too large" };
        }
        used += size;
        try items.append(ev.arena, item);
    }
    return .{ .items = items.items, .receipt = receipt.items };
}

fn capture_item(
    ev: *Eval,
    key: []const u8,
    v: Value,
    root: []const u8,
    receipt: *std.ArrayList(u8),
) LuaFailure!Item {
    const arena = ev.arena;
    // The text comes first: a run fills the table of the value with rows.
    const source = try source_of(ev, v, root);
    if (try force(ev, v)) |failure| {
        try receipt.print(arena, "failed: {s}", .{failure});
        if (source) |text| return .{ .key = key, .source = text };
        return .{ .key = key, .note = try arena.print("failed at the call: {s}", .{failure}) };
    }
    if (rows_of(ev, v)) |rows| {
        if (rows.len == 0) {
            try receipt.appendSlice(arena, "empty, ");
        } else {
            try receipt.print(arena, "{d} rows, ", .{rows.len});
        }
    }
    if (source) |text| {
        try receipt.appendSlice(arena, "runs again in each agent");
        return .{ .key = key, .source = text };
    }
    const kept = try value_text(ev, v);
    try receipt.appendSlice(arena, if (kept.text.len > 0) "as it is now" else "failed");
    if (kept.note.len > 0) try receipt.print(arena, "; {s}", .{kept.note});
    return .{ .key = key, .value = kept.text, .note = kept.note };
}

/// Runs a lazy value as `try(...)` does. The text of its failure, or null.
fn force(ev: *Eval, v: Value) LuaFailure!?[]const u8 {
    if (v.kind != .table) return null;
    {
        ev.protected += 1;
        defer ev.protected -= 1;
        eval.force_if_lazy(ev, v.u.t) catch |err| {
            if (err != error.LuaError or ev.unsupported) return err;
            const failure = try caught_text(ev);
            // A later effect would run the failed query again and then refuse the start.
            if (store_of(ev)) |store| retire(ev, store, v, 0);
            return failure;
        };
    }
    if (!value.is_soft_error(&ev.o, v) and !is_try_failure(&ev.o, v.u.t)) return null;
    const text = value.raw_get_str(&ev.o, v.u.t, "text");
    return if (text.kind == .string)
        try data_helpers.compact_error_text(ev.arena, value.as_str(&ev.o, text))
    else
        "the read failed";
}

/// The value of `try(...)` for an error. A failed run or check has ok=false too, but it has a
/// result to send and no `error`.
fn is_try_failure(o: *const value.Objects, table: TableId) bool {
    const ok = value.raw_get_str(o, table, "ok");
    return ok.kind == .bool and !ok.u.b and
        value.raw_get_str(o, table, "error").kind != .nil and
        value.raw_get_str(o, table, "rows").kind == .table;
}

fn caught_text(ev: *Eval) LuaFailure![]const u8 {
    const caught = ev.err;
    ev.err = NIL;
    if (caught.kind != .string) return "the query failed";
    return data_helpers.compact_error_text(ev.arena, value.as_str(&ev.o, caught));
}

/// Closes the plans that only the failed value `v` uses.
fn retire(ev: *Eval, store: *lazy_collection.Store, v: Value, depth: u32) void {
    if (v.kind != .table or depth == DEPTH_MAX) return;
    const tables = &ev.o.tables;
    var id = tables.items(.lazy_plan)[@backingInt(v.u.t)];
    if (id == 0) {
        var it: json.Entries = .{};
        while (it.next(&ev.o, v.u.t)) |entry| retire(ev, store, entry.v, depth + 1);
        return;
    }
    for (0..lazy_collection.MAX_CHAIN_DEPTH) |_| {
        const plan = store.get(id) orelse return;
        const at = @backingInt(plan.table_id);
        if (tables.items(.lazy_plan)[at] != 0) {
            tables.items(.lazy_plan)[at] = 0;
            tables.items(.soft_error)[at] = true;
            ev.lazy_pending -|= 1;
        }
        plan.state = .materialized;
        const step = switch (plan.kind) {
            .source => return,
            .chain => |chain| chain,
        };
        for (step.args) |arg| retire(ev, store, arg, depth + 1);
        const parent = store.get(step.parent_id) orelse return;
        parent.out_degree -|= 1;
        if (parent.out_degree > 0) return;
        id = step.parent_id;
    }
}

fn store_of(ev: *Eval) ?*lazy_collection.Store {
    return @ptrCast(@alignCast(ev.lazy_store orelse return null));
}

/// The rows of a Collection or the items of a list; null for any other value.
fn rows_of(ev: *Eval, v: Value) ?[]const Value {
    if (v.kind != .table) return null;
    const rows = value.raw_get_str(&ev.o, v.u.t, "rows");
    if (rows.kind == .table) return ev.o.tables.items(.arr)[@backingInt(rows.u.t)].items;
    if (json.is_object(&ev.o, v.u.t)) return null;
    return ev.o.tables.items(.arr)[@backingInt(v.u.t)].items;
}

const Kept = struct { text: []const u8, note: []const u8 = "" };

/// The JSON text of `v`, with the first rows or bytes when the whole is too long.
fn value_text(ev: *Eval, v: Value) LuaFailure!Kept {
    const arena = ev.arena;
    if (v.kind == .string and v.n > VALUE_BYTES_MAX / 2) {
        // A control byte or a quote takes more bytes in JSON, so half the limit is text.
        const shown = data_helpers.truncate_utf8(value.as_str(&ev.o, v), VALUE_BYTES_MAX / 2);
        const cut = try value.str_copy(&ev.o, arena, try arena.dupe(u8, shown));
        return .{
            .text = try encode(ev, cut) orelse return .{ .text = "", .note = "not JSON" },
            .note = try arena.print("cut: {d} of {d} bytes sent", .{ shown.len, v.n }),
        };
    }
    const rows = rows_of(ev, v);
    if (rows == null or rows.?.len == 0) {
        const text = try encode(ev, v) orelse
            return .{ .text = "", .note = "the value has no JSON form" };
        if (text.len > VALUE_BYTES_MAX) return .{
            .text = "",
            .note = try arena.print("not sent: {d} bytes, over {d}", .{
                text.len,
                VALUE_BYTES_MAX,
            }),
        };
        return .{ .text = text };
    }
    // `encode` can grow the table store: take the rows out of it.
    const own = try arena.dupe(Value, rows.?);
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (own, 0..) |row, i| {
        const text = try encode(ev, row) orelse
            return .{ .text = "", .note = "a row has no JSON form" };
        if (out.items.len + text.len + 2 > VALUE_BYTES_MAX) {
            try out.append(arena, ']');
            return .{
                .text = out.items,
                .note = try arena.print("cut: {d} of {d} rows sent", .{ i, own.len }),
            };
        }
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, text);
    }
    try out.append(arena, ']');
    return .{ .text = out.items };
}

/// Null when the value has no JSON form (a function, a cycle, too many nodes).
fn encode(ev: *Eval, v: Value) LuaFailure!?[]const u8 {
    ev.protected += 1;
    defer ev.protected -= 1;
    const text = json.encode(ev, &.{v}) catch |err| {
        if (err != error.LuaError or ev.unsupported) return err;
        ev.err = NIL;
        return null;
    };
    return try ev.arena.dupe(u8, text);
}

/// The Lua expression that makes `v` again, or null when the script holds a part of it.
fn source_of(ev: *Eval, v: Value, root: []const u8) LuaFailure!?[]const u8 {
    if (v.kind != .table) return null;
    var writer: SourceWriter = .{ .ev = ev, .store = store_of(ev), .root = root };
    const whole = if (writer.plan_of(v.u.t)) |plan|
        try writer.query(plan, 0)
    else
        try writer.file_read(v.u.t);
    if (!whole or writer.out.items.len > SOURCE_BYTES_MAX) return null;
    return writer.out.items;
}

/// The fields that the plan of a query can hold: those of a script, and the names that symbols{}
/// and grep{} give to some of them. A plan with any other field goes as its value.
const StoredField = enum {
    path,
    paths,
    glob,
    depth,
    lang,
    from,
    where,
    callee,
    callees,
    offset,
    pattern,
    patterns,
    regex,
    icase,
    extract,
    multiline,
    kinds,
    context,
    body,
    binary,
    huge,
};

const SourceWriter = struct {
    ev: *Eval,
    store: ?*lazy_collection.Store,
    root: []const u8,
    out: std.ArrayList(u8) = .empty,

    /// The plan of a table, also after the table got its rows.
    fn plan_of(w: *const SourceWriter, table: TableId) ?u32 {
        const store = w.store orelse return null;
        for (store.plans.items, 1..) |plan, id| {
            if (plan.table_id == table) return @intCast(id);
        }
        return null;
    }

    fn query(w: *SourceWriter, plan_id: u32, depth: u32) LuaFailure!bool {
        if (depth == DEPTH_MAX) return false;
        const store = w.store.?;
        var steps: [lazy_collection.MAX_CHAIN_DEPTH]u32 = undefined;
        var count: u32 = 0;
        var id = plan_id;
        const source = while (true) {
            switch (store.get(id).?.kind) {
                .source => |source| break source,
                .chain => |step| {
                    if (count == steps.len) return false;
                    steps[count] = id;
                    count += 1;
                    id = step.parent_id;
                },
            }
        };
        if (source.is_sql) return false;
        const helper: []const u8 = if (source.is_grep) "grep" else switch (source.helper) {
            .files => "files",
            .symbols => "symbols",
            else => return false,
        };
        try w.text(helper);
        try w.text("{");
        var more = false;
        var where = NIL;
        if (source.fields_table != .none) {
            var it: json.Entries = .{};
            while (it.next(&w.ev.o, source.fields_table)) |entry| {
                if (entry.k.kind != .string) return false;
                const key = value.as_str(&w.ev.o, entry.k);
                const field = std.meta.stringToEnum(StoredField, key) orelse return false;
                const public: []const u8 = switch (field) {
                    .offset => continue,
                    .where => {
                        where = entry.v;
                        continue;
                    },
                    .from => blk: {
                        if (source.is_grep) return false;
                        if (source.helper == .files) continue;
                        if (entry.v.kind != .string) return false;
                        // The definitions are the default kind.
                        if (std.mem.eql(u8, value.as_str(&w.ev.o, entry.v), "symbols")) continue;
                        break :blk "kind";
                    },
                    .callee, .callees => "name",
                    .paths => "path",
                    .patterns => "pattern",
                    else => key,
                };
                if (more) try w.text(", ");
                more = true;
                try w.name(public);
                const written = switch (field) {
                    .path, .paths => try w.path_literal(entry.v, depth + 1),
                    else => try w.literal(entry.v, depth + 1),
                };
                if (!written) return false;
            }
        }
        if (source.symbols_body) {
            try w.text(if (more) ", body=true" else "body=true");
            more = true;
        }
        if (source.symbols_context > 0) {
            if (more) try w.text(", ");
            try w.out.print(w.ev.arena, "context={d}", .{source.symbols_context});
        }
        try w.text("}");
        // A script gives an offset only with the qid of a page, which another session cannot read.
        if (source.symbols_offset > 0) return false;
        if (where.kind != .nil) {
            try w.text(":where(");
            if (!try w.literal(where, depth + 1)) return false;
            try w.text(")");
        }
        while (count > 0) {
            count -= 1;
            const step = store.get(steps[count]).?.kind.chain;
            try w.out.print(w.ev.arena, ":{t}(", .{step.method});
            for (step.args, 0..) |arg, i| {
                if (i > 0) try w.text(", ");
                if (!try w.literal(arg, depth + 1)) return false;
            }
            try w.text(")");
        }
        return true;
    }

    /// read{} runs at once and has no plan: its result names the file and the lines.
    fn file_read(w: *SourceWriter, table: TableId) LuaFailure!bool {
        const o = &w.ev.o;
        const path = value.raw_get_str(o, table, "path");
        if (path.kind == .string) {
            const lines = read_lines(o, table) orelse return w.file_ranges(table, path);
            try w.text("read{path=");
            try w.file_path(value.as_str(o, path));
            if (lines.first > 1 or lines.last < lines.total) {
                try w.out.print(w.ev.arena, ", lines={{{d}, {d}}}", .{ lines.first, lines.last });
            }
            try w.text("}");
            return true;
        }
        const items = value.raw_get_str(o, table, "items");
        if (items.kind != .table) return false;
        const rows = o.tables.items(.arr)[@backingInt(items.u.t)].items;
        if (rows.len == 0) return false;
        try w.text("read{path={");
        for (rows, 0..) |row, i| {
            if (row.kind != .table) return false;
            const lines = read_lines(o, row.u.t) orelse return false;
            if (lines.first > 1 or lines.last < lines.total) return false;
            const item_path = value.raw_get_str(o, row.u.t, "path");
            if (item_path.kind != .string) return false;
            if (i > 0) try w.text(", ");
            try w.file_path(value.as_str(o, item_path));
        }
        try w.text("}}");
        return true;
    }

    /// read{path=, lines={{1, 2}, {4, 5}}}: the result has an entry for each range.
    fn file_ranges(w: *SourceWriter, table: TableId, path: Value) LuaFailure!bool {
        const o = &w.ev.o;
        const entries = value.raw_get_str(o, table, "entries");
        if (entries.kind != .table) return false;
        const rows = o.tables.items(.arr)[@backingInt(entries.u.t)].items;
        if (rows.len == 0) return false;
        try w.text("read{path=");
        try w.file_path(value.as_str(o, path));
        try w.text(", lines={");
        for (rows, 0..) |row, i| {
            if (row.kind != .table) return false;
            const first = value.raw_get_str(o, row.u.t, "first");
            const last = value.raw_get_str(o, row.u.t, "last");
            if (first.kind != .int or last.kind != .int or first.u.i < 1) return false;
            if (i > 0) try w.text(", ");
            try w.out.print(w.ev.arena, "{{{d}, {d}}}", .{ first.u.i, last.u.i });
        }
        try w.text("}}");
        return true;
    }

    const Lines = struct { first: i64, last: i64, total: i64 };

    fn read_lines(o: *const value.Objects, table: TableId) ?Lines {
        if (value.raw_get_str(o, table, "content").kind != .string) return null;
        const first = value.raw_get_str(o, table, "first");
        const last = value.raw_get_str(o, table, "last");
        const total = value.raw_get_str(o, table, "total");
        if (first.kind != .int or last.kind != .int or total.kind != .int) return null;
        return .{ .first = first.u.i, .last = last.u.i, .total = total.u.i };
    }

    /// The path or the list of paths of a query.
    fn path_literal(w: *SourceWriter, v: Value, depth: u32) LuaFailure!bool {
        if (v.kind == .string) {
            try w.file_path(value.as_str(&w.ev.o, v));
            return true;
        }
        if (v.kind != .table or w.plan_of(v.u.t) != null) return w.literal(v, depth);
        const rows = w.ev.o.tables.items(.arr)[@backingInt(v.u.t)].items;
        for (rows) |row| if (row.kind != .string) return w.literal(v, depth);
        try w.text("{");
        for (rows, 0..) |row, i| {
            if (i > 0) try w.text(", ");
            try w.file_path(value.as_str(&w.ev.o, row));
        }
        try w.text("}");
        return true;
    }

    fn file_path(w: *SourceWriter, path: []const u8) std.mem.Allocator.Error!void {
        try w.string(try relative(w.ev.arena, path, w.root));
    }

    /// False when the value has no Lua text, as a function.
    fn literal(w: *SourceWriter, v: Value, depth: u32) LuaFailure!bool {
        if (depth == DEPTH_MAX or w.out.items.len > SOURCE_BYTES_MAX) return false;
        switch (v.kind) {
            .nil => try w.text("nil"),
            .bool => try w.text(if (v.u.b) "true" else "false"),
            .int => try w.out.print(w.ev.arena, "{d}", .{v.u.i}),
            .float => {
                if (!std.math.isFinite(v.u.f)) return false;
                try w.out.print(w.ev.arena, "{e}", .{v.u.f});
            },
            .string => try w.string(value.as_str(&w.ev.o, v)),
            .table => {
                if (w.plan_of(v.u.t)) |plan| return w.query(plan, depth + 1);
                if (value.is_soft_error(&w.ev.o, v)) return false;
                try w.text("{");
                var next: i64 = 1;
                var more = false;
                var it: json.Entries = .{};
                while (it.next(&w.ev.o, v.u.t)) |entry| {
                    if (more) try w.text(", ");
                    more = true;
                    switch (entry.k.kind) {
                        .string => try w.name(value.as_str(&w.ev.o, entry.k)),
                        .int => {
                            if (entry.k.u.i == next) {
                                next += 1;
                            } else {
                                try w.out.print(w.ev.arena, "[{d}]=", .{entry.k.u.i});
                            }
                        },
                        else => return false,
                    }
                    if (!try w.literal(entry.v, depth + 1)) return false;
                }
                try w.text("}");
            },
            else => return false,
        }
        return true;
    }

    fn text(w: *SourceWriter, bytes: []const u8) std.mem.Allocator.Error!void {
        try w.out.appendSlice(w.ev.arena, bytes);
    }

    /// `key=`, or `["key"]=` for a key that is not a Lua name.
    fn name(w: *SourceWriter, key: []const u8) std.mem.Allocator.Error!void {
        if (is_name(key)) {
            try w.text(key);
        } else {
            try w.text("[");
            try w.string(key);
            try w.text("]");
        }
        try w.text("=");
    }

    fn string(w: *SourceWriter, bytes: []const u8) std.mem.Allocator.Error!void {
        const arena = w.ev.arena;
        // Bytes of the Lua string store: the list below has its own storage.
        try w.out.append(arena, '"');
        for (bytes) |byte| switch (byte) {
            '"', '\\' => try w.out.appendSlice(arena, &.{ '\\', byte }),
            '\n' => try w.out.appendSlice(arena, "\\n"),
            0...9, 11...31, 127 => try w.out.print(arena, "\\{d:0>3}", .{byte}),
            else => try w.out.append(arena, byte),
        };
        try w.out.append(arena, '"');
    }
};

/// The state that all checkouts of a project share: another checkout has no copy of it.
const SHARED_FOLDER = ".ymir/local";

/// An absolute `path` below the checkout `root` as a path from that checkout. Any other path stays
/// as it is, and the read policy of the agent decides.
fn relative(
    arena: std.mem.Allocator,
    path: []const u8,
    root: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (root.len == 0 or !std.fs.path.isAbsolute(path)) return path;
    const top = try std.fs.path.resolveAlloc(arena, &.{root});
    const full = try std.fs.path.resolveAlloc(arena, &.{path});
    if (!std.mem.startsWith(u8, full, top)) return path;
    if (full.len == top.len) return ".";
    if (!std.fs.path.isSep(full[top.len])) return path;
    const rest = full[top.len + 1 ..];
    if (std.mem.startsWith(u8, rest, SHARED_FOLDER) and
        (rest.len == SHARED_FOLDER.len or std.fs.path.isSep(rest[SHARED_FOLDER.len]))) return path;
    return rest;
}

const KEYWORDS: std.StaticStringMap(void) = .initComptime(.{
    .{"and"},   .{"break"},    .{"do"},     .{"else"},   .{"elseif"}, .{"end"},   .{"false"},
    .{"for"},   .{"function"}, .{"goto"},   .{"if"},     .{"in"},     .{"local"}, .{"nil"},
    .{"not"},   .{"or"},       .{"repeat"}, .{"return"}, .{"then"},   .{"true"},  .{"until"},
    .{"while"},
});

fn is_name(key: []const u8) bool {
    if (key.len == 0 or std.ascii.isDigit(key[0])) return false;
    for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return !KEYWORDS.has(key);
}
