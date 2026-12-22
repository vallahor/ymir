//! Builds the `Next step:` call of a `query{}` error from the model's own arguments, so the
//! model sees its query again with only the wrong part changed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const file_query = @import("file_query.zig");
const TestScope = @import("test_scope.zig");

/// Nested tables deeper than this render as `{}`; query arguments are at most 4 deep.
const DEPTH_MAX: u32 = 8;

/// The clauses that name a column.
pub const Clause = enum { where, order, group, select };

/// Renders `files{...}`, `symbols{...}`, or `db{...}` from `obj`, in the model's key order.
pub fn render_call(arena: Allocator, obj: ObjectMap) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const from_str: []const u8 = if (obj.get("from")) |v|
        (if (v == .string) v.string else "")
    else
        "";
    const SymbolRoute = enum { symbols, refs, callers, imports, calls };
    if (std.mem.eql(u8, from_str, "files")) {
        w.writeAll("files") catch return error.OutOfMemory;
        try write_table_root(arena, w, obj, true, null);
    } else if (std.meta.stringToEnum(SymbolRoute, from_str)) |sym_kind| {
        w.writeAll("symbols") catch return error.OutOfMemory;
        const kind_override: ?[]const u8 = switch (sym_kind) {
            .symbols => null,
            .refs => "refs",
            .callers => "callers",
            .imports => "imports",
            .calls => "calls",
        };
        try write_table_root(arena, w, obj, true, kind_override);
    } else {
        w.writeAll("db") catch return error.OutOfMemory;
        try write_table_root(arena, w, obj, false, null);
    }
    return out.written();
}

fn write_table_root(
    arena: Allocator,
    w: *std.Io.Writer,
    obj: ObjectMap,
    omit_from: bool,
    kind_override: ?[]const u8,
) Allocator.Error!void {
    w.writeByte('{') catch return error.OutOfMemory;
    var first = true;
    if (kind_override) |kind| {
        w.writeAll("kind=") catch return error.OutOfMemory;
        try write_value(arena, w, .{ .string = kind }, 1);
        first = false;
    }
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) continue;
        const k = entry.key_ptr.*;
        if (omit_from and std.mem.eql(u8, k, "from")) continue;
        if (kind_override != null and std.mem.eql(u8, k, "kind")) continue;
        if (!first) w.writeAll(", ") catch return error.OutOfMemory;
        first = false;
        const out_key = if (!omit_from and std.mem.eql(u8, k, "db")) "target" else k;
        try write_key(arena, w, out_key);
        w.writeByte('=') catch return error.OutOfMemory;
        try write_value(arena, w, entry.value_ptr.*, 1);
    }
    w.writeByte('}') catch return error.OutOfMemory;
}

fn write_table(
    arena: Allocator,
    w: *std.Io.Writer,
    obj: ObjectMap,
    depth: u32,
) Allocator.Error!void {
    if (depth >= DEPTH_MAX) {
        w.writeAll("{}") catch return error.OutOfMemory;
        return;
    }
    w.writeByte('{') catch return error.OutOfMemory;
    var first = true;
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) continue;
        if (!first) w.writeAll(", ") catch return error.OutOfMemory;
        first = false;
        try write_key(arena, w, entry.key_ptr.*);
        w.writeByte('=') catch return error.OutOfMemory;
        try write_value(arena, w, entry.value_ptr.*, depth + 1);
    }
    w.writeByte('}') catch return error.OutOfMemory;
}

fn write_key(arena: Allocator, w: *std.Io.Writer, key: []const u8) Allocator.Error!void {
    if (is_identifier(key)) {
        w.writeAll(key) catch return error.OutOfMemory;
        return;
    }
    w.print("[{s}]", .{try file_query.quote_lua_string(arena, key)}) catch
        return error.OutOfMemory;
}

fn is_identifier(key: []const u8) bool {
    if (key.len == 0) return false;
    if (!(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) return false;
    for (key[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn write_value(
    arena: Allocator,
    w: *std.Io.Writer,
    value: Value,
    depth: u32,
) Allocator.Error!void {
    switch (value) {
        .null => w.writeAll("nil") catch return error.OutOfMemory,
        .bool => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        .integer => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| w.print("{d}", .{f}) catch return error.OutOfMemory,
        .number_string => |s| w.writeAll(s) catch return error.OutOfMemory,
        .string => |s| w.writeAll(try file_query.quote_lua_string(arena, s)) catch
            return error.OutOfMemory,
        .array => |arr| {
            if (depth >= DEPTH_MAX) {
                w.writeAll("{}") catch return error.OutOfMemory;
                return;
            }
            w.writeByte('{') catch return error.OutOfMemory;
            for (arr.items, 0..) |item, index| {
                if (index > 0) w.writeAll(", ") catch return error.OutOfMemory;
                try write_value(arena, w, item, depth + 1);
            }
            w.writeByte('}') catch return error.OutOfMemory;
        },
        .object => |map| try write_table(arena, w, map, depth),
    }
}

/// A copy of `obj` with `key` set to `value`; an existing key keeps its place.
pub fn with_arg(
    arena: Allocator,
    obj: ObjectMap,
    key: []const u8,
    value: Value,
) Allocator.Error!ObjectMap {
    var out = try obj.clone(arena);
    try out.put(arena, key, value);
    return out;
}

/// A copy of `obj` where the key `old` becomes `new` in the same place, or goes away when
/// `new` is null.
pub fn rename_arg(
    arena: Allocator,
    obj: ObjectMap,
    old: []const u8,
    new: ?[]const u8,
) Allocator.Error!ObjectMap {
    var out: ObjectMap = .empty;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, old)) {
            const name = new orelse continue;
            if (obj.get(name) != null) continue;
            try out.put(arena, name, entry.value_ptr.*);
        } else {
            try out.put(arena, key, entry.value_ptr.*);
        }
    }
    return out;
}

const OrderDirection = enum { asc, desc };

/// The column that an `order` item names: `-x`, `+x`, `x desc` and `x ASC` name `x`. The
/// result is a slice of `item`.
pub fn order_column(item: []const u8) []const u8 {
    const s = std.mem.trim(u8, item, " \t");
    if (s.len == 0) return s;
    if (s[0] == '-' or s[0] == '+') return std.mem.trim(u8, s[1..], " \t");
    const space = std.mem.findLastAny(u8, s, " \t") orelse return s;
    const tail = s[space + 1 ..];
    var lower: [4]u8 = undefined;
    if (tail.len > lower.len) return s;
    for (tail, lower[0..tail.len]) |c, *l| l.* = std.ascii.toLower(c);
    if (std.meta.stringToEnum(OrderDirection, lower[0..tail.len]) == null) return s;
    return std.mem.trimEnd(u8, s[0..space], " \t");
}

/// A copy of `obj` where column `name` in `clause` becomes `replacement`, or goes away when
/// `replacement` is null. An empty clause goes away.
pub fn fix_column(
    arena: Allocator,
    obj: ObjectMap,
    clause: Clause,
    name: []const u8,
    replacement: ?[]const u8,
) Allocator.Error!ObjectMap {
    const key = @tagName(clause);
    const value = obj.get(key) orelse return obj.clone(arena);
    const fixed: ?Value = switch (clause) {
        .where => blk: {
            if (value != .object) break :blk value;
            const where = try rename_arg(arena, value.object, name, replacement);
            break :blk if (where.count() == 0) null else .{ .object = where };
        },
        .order, .group, .select => blk: {
            switch (value) {
                .string => |s| {
                    if (std.mem.findScalar(u8, s, ',') != null) {
                        var items: std.json.Array = .empty;
                        var parts = std.mem.splitScalar(u8, s, ',');
                        while (parts.next()) |raw_part| {
                            const part = std.mem.trim(u8, raw_part, " \t");
                            if (part.len == 0) continue;
                            const item = try fix_list_item(arena, clause, part, name, replacement);
                            if (item) |text| try items.append(arena, .{ .string = text });
                        }
                        break :blk switch (items.items.len) {
                            0 => null,
                            1 => items.items[0],
                            else => .{ .array = items },
                        };
                    }
                    const item = try fix_list_item(arena, clause, s, name, replacement);
                    break :blk if (item) |text| .{ .string = text } else null;
                },
                .array => |arr| {
                    var items: std.json.Array = .empty;
                    for (arr.items) |entry| {
                        if (entry != .string) {
                            try items.append(arena, entry);
                            continue;
                        }
                        if (std.mem.findScalar(u8, entry.string, ',') != null) {
                            var parts = std.mem.splitScalar(u8, entry.string, ',');
                            while (parts.next()) |raw_part| {
                                const part = std.mem.trim(u8, raw_part, " \t");
                                if (part.len == 0) continue;
                                const item = try fix_list_item(
                                    arena,
                                    clause,
                                    part,
                                    name,
                                    replacement,
                                );
                                if (item) |text| try items.append(arena, .{ .string = text });
                            }
                            continue;
                        }
                        const item = try fix_list_item(
                            arena,
                            clause,
                            entry.string,
                            name,
                            replacement,
                        );
                        if (item) |text| try items.append(arena, .{ .string = text });
                    }
                    break :blk if (items.items.len == 0) null else .{ .array = items };
                },
                else => break :blk value,
            }
        },
    };
    if (fixed) |v| return with_arg(arena, obj, key, v);
    return rename_arg(arena, obj, key, null);
}

fn fix_list_item(
    arena: Allocator,
    clause: Clause,
    item: []const u8,
    name: []const u8,
    replacement: ?[]const u8,
) Allocator.Error!?[]const u8 {
    const column = if (clause == .order) order_column(item) else std.mem.trim(u8, item, " \t");
    if (!std.mem.eql(u8, column, name)) return item;
    const new = replacement orelse return null;
    const start = @intFromPtr(column.ptr) - @intFromPtr(item.ptr);
    return try std.mem.concat(arena, u8, &.{ item[0..start], new, item[start + column.len ..] });
}

/// A column that a clause names and the source does not have.
pub const ColumnFault = struct {
    clause: Clause,
    name: []const u8,
};

/// Column limits of the fault search: a query names few columns.
const NAMES_MAX: usize = 64;

/// The first column in `where`, `group` or `order` that is not in `valid`. `where_logic`
/// lists the `where` keys that are not columns; `order_extra` lists the names that only
/// `order` may use (the outputs of `group` and `agg`). `select` is not checked: an unknown
/// `select` column stays a note. With `dotted_is_relation`, a dotted name is a relation path
/// that the source checks itself.
pub fn find_unknown_column(
    obj: ObjectMap,
    valid: []const []const u8,
    where_logic: []const []const u8,
    order_extra: []const []const u8,
    dotted_is_relation: bool,
) ?ColumnFault {
    if (obj.get("where")) |where| if (where == .object) {
        if (find_unknown_where_col(where.object, valid, where_logic, dotted_is_relation, 0)) |fault| {
            return fault;
        }
    };
    for ([_]Clause{ .group, .order }) |clause| {
        const value = obj.get(@tagName(clause)) orelse continue;
        const items: []const Value = switch (value) {
            .string => (&value)[0..1],
            .array => |arr| arr.items[0..@min(arr.items.len, NAMES_MAX)],
            else => continue,
        };
        for (items) |item| {
            if (item != .string) continue;
            var parts = std.mem.splitScalar(u8, item.string, ',');
            while (parts.next()) |raw_part| {
                const name = if (clause == .order)
                    order_column(raw_part)
                else
                    std.mem.trim(u8, raw_part, " \t");
                if (name.len == 0 or contains(valid, name)) continue;
                if (dotted_is_relation and std.mem.findScalar(u8, name, '.') != null) continue;
                if (clause == .order and contains(order_extra, name)) continue;
                return .{ .clause = clause, .name = name };
            }
        }
    }
    return null;
}

fn find_unknown_where_col(
    where_obj: ObjectMap,
    valid: []const []const u8,
    where_logic: []const []const u8,
    dotted_is_relation: bool,
    depth: u8,
) ?ColumnFault {
    const depth_max: u8 = 8;
    if (depth >= depth_max) return null;
    var it = where_obj.iterator();
    var seen: usize = 0;
    while (it.next()) |entry| : (seen += 1) {
        if (seen >= NAMES_MAX) break;
        const key = entry.key_ptr.*;
        if (contains(where_logic, key)) {
            const val = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "any") and val == .array) {
                for (val.array.items) |sub| {
                    if (sub == .object) {
                        if (find_unknown_where_col(sub.object, valid, where_logic, dotted_is_relation, depth + 1)) |fault| {
                            return fault;
                        }
                    }
                }
            } else if (std.mem.eql(u8, key, "not") and val == .object) {
                if (find_unknown_where_col(val.object, valid, where_logic, dotted_is_relation, depth + 1)) |fault| {
                    return fault;
                }
            }
            continue;
        }
        if (contains(valid, key)) continue;
        if (dotted_is_relation and std.mem.findScalar(u8, key, '.') != null) continue;
        return .{ .clause = .where, .name = key };
    }
    return null;
}

fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

/// The keys of an `agg` object: the output columns that `order` may name.
pub fn agg_names(arena: Allocator, agg: ?Value) Allocator.Error![]const []const u8 {
    const value = agg orelse return &.{};
    if (value != .object) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = value.object.iterator();
    while (it.next()) |entry| try out.append(arena, entry.key_ptr.*);
    return out.items;
}

/// A fault in the model's query that the caller can fix in the model's own arguments.
pub const Fault = union(enum) {
    /// A `where`, `group` or `order` column that the rows do not have.
    unknown_column: struct { column: ColumnFault, valid: []const []const u8 },
    /// The table reads files and the query names none; the fix adds `path="."`.
    missing_path,
    /// A `where` operator that the rows do not know; the fix uses the close name, or drops it.
    unknown_operator: struct { column: []const u8, op: []const u8 },
    /// An argument of the wrong shape; the fix drops it.
    bad_arg: []const u8,
};

/// The error text for `fault` on `obj`: `what` names the fault, and the Next step is `obj`
/// with only the faulty part fixed.
pub fn fault_error(
    arena: Allocator,
    table: []const u8,
    obj: ObjectMap,
    what: []const u8,
    fault: Fault,
) Allocator.Error![]const u8 {
    switch (fault) {
        .unknown_column => |unknown| {
            return unknown_column_error(arena, table, obj, unknown.column, unknown.valid);
        },
        .missing_path => {
            const fixed = try with_arg(arena, obj, "path", .{ .string = "." });
            return std.fmt.allocPrint(arena, "Error: {s}\nNext step: {s}", .{
                what,
                try render_call(arena, fixed),
            });
        },
        .unknown_operator => |bad| {
            const fixed = try fix_operator(arena, obj, bad.column, bad.op, close_column(
                bad.op,
                file_query.WhereOp.ALL_NAMES,
            ));
            return std.fmt.allocPrint(arena, "Error: {s}\nNext step: {s}", .{
                what,
                try render_call(arena, fixed),
            });
        },
        .bad_arg => |key| {
            const fixed = try rename_arg(arena, obj, key, null);
            return std.fmt.allocPrint(arena, "Error: {s}\nNext step: {s}", .{
                what,
                try render_call(arena, fixed),
            });
        },
    }
}

/// A copy of `obj` where the operator `op` of `where[column]` becomes `replacement`, or goes
/// away when `replacement` is null. An empty condition and an empty `where` go away.
pub fn fix_operator(
    arena: Allocator,
    obj: ObjectMap,
    column: []const u8,
    op: []const u8,
    replacement: ?[]const u8,
) Allocator.Error!ObjectMap {
    const where = obj.get("where") orelse return obj.clone(arena);
    if (where != .object) return obj.clone(arena);
    const condition = where.object.get(column) orelse return obj.clone(arena);
    if (condition != .object) return obj.clone(arena);
    const fixed_condition = try rename_arg(arena, condition.object, op, replacement);
    const fixed_where = if (fixed_condition.count() == 0)
        try rename_arg(arena, where.object, column, null)
    else
        try with_arg(arena, where.object, column, .{ .object = fixed_condition });
    if (fixed_where.count() == 0) return rename_arg(arena, obj, "where", null);
    return with_arg(arena, obj, "where", .{ .object = fixed_where });
}

/// The error for a `from` that names no table of `label`, or no `from`: it names the valid
/// tables, and its Next step is `obj` with `from` set to the close name or to `fallback`.
pub fn unknown_source_error(
    arena: Allocator,
    label: []const u8,
    obj: ObjectMap,
    valid: []const []const u8,
    fallback: []const u8,
) Allocator.Error![]const u8 {
    const from = obj.get("from");
    const name: ?[]const u8 = if (from) |v| (if (v == .string) v.string else null) else null;
    const close = if (name) |n| file_query.suggest_closest_name(n, valid) else "";
    const target = if (close.len > 0) close else fallback;
    const fixed = try with_arg(arena, obj, "from", .{ .string = target });
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (from == null) {
        w.print("Error: {s}: missing \"from\" table; valid tables: ", .{label}) catch
            return error.OutOfMemory;
    } else if (name == null) {
        w.print("Error: {s}: \"from\" must be a string; valid tables: ", .{label}) catch
            return error.OutOfMemory;
    } else if (close.len > 0) {
        w.print("Error: {s}: unknown table \"{s}\"; did you mean \"{s}\"?", .{
            label,
            name.?,
            close,
        }) catch return error.OutOfMemory;
    } else {
        w.print("Error: {s}: unknown table \"{s}\"; valid tables: ", .{ label, name.? }) catch
            return error.OutOfMemory;
    }
    if (close.len == 0) {
        for (valid, 0..) |table, index| {
            if (index > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(table) catch return error.OutOfMemory;
        }
    }
    w.print("\nNext step: {s}", .{try render_call(arena, fixed)}) catch
        return error.OutOfMemory;
    return out.written();
}

/// A copy of `obj` without the argument `key` (a qid, or a bad `from`); with no `from` left,
/// `from` comes first and names `from_default`.
pub fn without_source(
    arena: Allocator,
    obj: ObjectMap,
    key: []const u8,
    from_default: []const u8,
) Allocator.Error!ObjectMap {
    const rest = try rename_arg(arena, obj, key, null);
    if (rest.get("from") != null) return rest;
    var out: ObjectMap = .empty;
    try out.put(arena, "from", .{ .string = from_default });
    var it = rest.iterator();
    while (it.next()) |entry| try out.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    return out;
}

/// `obj` with the string argument `key` replaced by its close valid name, or removed; null
/// when `key` is absent or already valid.
pub fn fix_enum_arg(
    arena: Allocator,
    obj: ObjectMap,
    key: []const u8,
    valid: []const []const u8,
) Allocator.Error!?ObjectMap {
    const value = obj.get(key) orelse return null;
    if (value == .string and contains(valid, value.string)) return null;
    const name = if (value == .string) value.string else "";
    if (close_column(name, valid)) |close| {
        return try with_arg(arena, obj, key, .{ .string = close });
    }
    return try rename_arg(arena, obj, key, null);
}

/// A column name that only a typo separates from `name`: one edit, or two in a name of
/// `TWO_EDITS_LEN_MIN` bytes or more. A weaker match is a guess, so the column is removed.
pub fn close_column(name: []const u8, valid: []const []const u8) ?[]const u8 {
    const close = file_query.suggest_closest_name(name, valid);
    if (close.len == 0) return null;
    const distance = file_query.edit_distance_ci(name, close);
    if (distance <= 1) return close;
    if (distance == 2 and name.len >= TWO_EDITS_LEN_MIN) return close;
    return null;
}

const TWO_EDITS_LEN_MIN = 6;

const NAME_COLUMN = "name";
const PATH_COLUMN = "path";

/// `obj` with the column `name` read from `path`, for a table that has `path` and no `name`:
/// a file name is the last part of its path. A plain `where` value becomes `contains`,
/// because no path is equal to a file name. Null when the fault is not that column.
fn path_for_name(
    arena: Allocator,
    obj: ObjectMap,
    fault: ColumnFault,
    valid: []const []const u8,
) Allocator.Error!?ObjectMap {
    if (!std.mem.eql(u8, fault.name, NAME_COLUMN)) return null;
    if (!contains(valid, PATH_COLUMN)) return null;
    const fixed = try fix_column(arena, obj, fault.clause, fault.name, PATH_COLUMN);
    if (fault.clause != .where) return fixed;
    const asked = obj.get("where") orelse return fixed;
    // A where that has `path` too keeps its own `path` filter.
    if (asked != .object or asked.object.get(PATH_COLUMN) != null) return fixed;
    const value = asked.object.get(NAME_COLUMN) orelse return fixed;
    if (value != .string) return fixed;
    var filter: ObjectMap = .empty;
    try filter.put(arena, "contains", value);
    const where = try rename_arg(arena, asked.object, NAME_COLUMN, PATH_COLUMN);
    return try with_arg(arena, fixed, "where", .{
        .object = try with_arg(arena, where, PATH_COLUMN, .{ .object = filter }),
    });
}

/// Suffixes of `<col>_<op>` in `where` that map directly to `where={<col>={<op>=val}}`.
const WHERE_OP_SUFFIXES = [_][]const u8{
    "not_starts_with",
    "not_icontains",
    "not_ends_with",
    "not_contains",
    "starts_with",
    "not_prefix",
    "not_suffix",
    "ends_with",
    "icontains",
    "not_like",
    "contains",
    "between",
    "not_in",
    "one_of",
    "any_of",
    "prefix",
    "suffix",
    "like",
    "null",
    "gte",
    "lte",
    "eq",
    "ne",
    "gt",
    "lt",
    "in",
};

/// `obj` with a flattened `<col>_<op>` key in `where` (such as `path_like` or `lines_gt`)
/// rewritten to nested operator form (`path={like=...}`, `lines={gt=...}`) when `<col>` is
/// a valid column. Null when `fault` is not a `<valid_col>_<where_op>` key in `where`.
fn split_column_op(
    arena: Allocator,
    obj: ObjectMap,
    fault: ColumnFault,
    valid: []const []const u8,
) Allocator.Error!?ObjectMap {
    if (fault.clause != .where) return null;
    const asked = obj.get("where") orelse return null;
    if (asked != .object) return null;
    const value = asked.object.get(fault.name) orelse return null;
    for (WHERE_OP_SUFFIXES) |op| {
        if (fault.name.len <= op.len + 1) continue;
        if (!std.mem.endsWith(u8, fault.name, op)) continue;
        const sep = fault.name.len - op.len - 1;
        if (fault.name[sep] != '_') continue;
        const col = fault.name[0..sep];
        if (!contains(valid, col)) continue;
        var filter: ObjectMap = .empty;
        if (asked.object.get(col)) |existing| {
            if (existing != .object) return null;
            var eit = existing.object.iterator();
            while (eit.next()) |e| try filter.put(arena, e.key_ptr.*, e.value_ptr.*);
        }
        try filter.put(arena, op, value);
        var where: ObjectMap = .empty;
        var wit = asked.object.iterator();
        var placed = false;
        while (wit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, fault.name)) {
                if (!placed) {
                    try where.put(arena, col, .{ .object = filter });
                    placed = true;
                }
                continue;
            }
            if (std.mem.eql(u8, e.key_ptr.*, col)) {
                if (!placed) {
                    try where.put(arena, col, .{ .object = filter });
                    placed = true;
                }
                continue;
            }
            try where.put(arena, e.key_ptr.*, e.value_ptr.*);
        }
        return try with_arg(arena, obj, "where", .{ .object = where });
    }
    return null;
}

/// The error for `fault`: it names the valid columns, and its Next step is `obj` with
/// `<col>_<op>` rewritten to nested `{col={op=...}}`, replaced by a close name, read from
/// `path` when it is `name`, or removed.
pub fn unknown_column_error(
    arena: Allocator,
    table: []const u8,
    obj: ObjectMap,
    fault: ColumnFault,
    valid: []const []const u8,
) Allocator.Error![]const u8 {
    const fixed = try split_column_op(arena, obj, fault, valid) orelse
        if (close_column(fault.name, valid)) |close|
            try fix_column(arena, obj, fault.clause, fault.name, close)
        else
            try path_for_name(arena, obj, fault, valid) orelse
                try fix_column(arena, obj, fault.clause, fault.name, null);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("Error: query: unknown column \"{s}\" in {t} on {s}; valid columns: ", .{
        fault.name,
        fault.clause,
        table,
    }) catch return error.OutOfMemory;
    for (valid, 0..) |name, index| {
        if (index > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(name) catch return error.OutOfMemory;
    }
    // The same query without the condition would return what the condition left out.
    const removed: ?TestScope.RemovedColumn = if (has_name(valid, "path"))
        .of(fault.name)
    else
        null;
    const next = if (removed) |column|
        column.next_step(has_name(valid, TestScope.COLUMN))
    else
        try render_call(arena, fixed);
    w.print("\nNext step: {s}", .{next}) catch return error.OutOfMemory;
    return out.written();
}

fn has_name(names: []const []const u8, wanted: []const u8) bool {
    return for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) break true;
    } else false;
}

test "query_next: render_call keeps the model's arguments and order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"files\",\"where\":{\"mtime\":{\"gt\":1},\"ext\":\"zig\"}," ++
            "\"order\":[\"-mtime\",\"path\"],\"format\":\"rows\",\"limit\":3}",
        .{},
    );
    try std.testing.expectEqualStrings(
        "files{where={mtime={gt=1}, ext=\"zig\"}, order={\"-mtime\", " ++
            "\"path\"}, format=\"rows\", limit=3}",
        try render_call(arena, parsed.object),
    );
    const no_where = try fix_column(arena, parsed.object, .where, "mtime", null);
    const no_order = try fix_column(arena, no_where, .order, "mtime", "bytes");
    try std.testing.expectEqualStrings(
        "files{where={ext=\"zig\"}, order={\"-bytes\", \"path\"}, " ++
            "format=\"rows\", limit=3}",
        try render_call(arena, no_order),
    );
}

test "query_next: unknown_column_error rewrites flattened <col>_<op> predicates" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid = &[_][]const u8{ "path", "lang", "bytes", "lines", "ext", "kind" };

    const like_parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"files\",\"where\":{\"path_like\":\"%bench%\"}}",
        .{},
    );
    const like_err = try unknown_column_error(
        arena,
        "files",
        like_parsed.object,
        .{ .clause = .where, .name = "path_like" },
        valid,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        like_err,
        "Next step: files{where={path={like=\"%bench%\"}}}",
    ) != null);

    const sw_parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"files\",\"where\":{\"path_starts_with\":\"tools/\",\"lines_gt\":50}}",
        .{},
    );
    const sw_err = try unknown_column_error(
        arena,
        "files",
        sw_parsed.object,
        .{ .clause = .where, .name = "path_starts_with" },
        valid,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        sw_err,
        "Next step: files{where={path={starts_with=\"tools/\"}, lines_gt=50}}",
    ) != null);

    // Merging when the column already has an operator object preserves both predicates.
    const merge_parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/\"},\"path_suffix\":\".zig\"}}",
        .{},
    );
    const merge_err = try unknown_column_error(
        arena,
        "files",
        merge_parsed.object,
        .{ .clause = .where, .name = "path_suffix" },
        valid,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        merge_err,
        "Next step: files{where={path={prefix=\"src/\", suffix=\".zig\"}}}",
    ) != null);
}
test "query_next: comma-separated group and order columns validate and fix per column" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid = &[_][]const u8{ "path", "line", "callee", "enclosing" };

    const ok_parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"calls\",\"group\":\"path,callee\",\"order\":\"-calls,path\"}",
        .{},
    );
    try std.testing.expectEqual(
        @as(?ColumnFault, null),
        find_unknown_column(ok_parsed.object, valid, &.{}, &.{"calls"}, false),
    );

    const bad_parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"calls\",\"group\":\"path,calle\"}",
        .{},
    );
    const fault = find_unknown_column(bad_parsed.object, valid, &.{}, &.{}, false) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(Clause.group, fault.clause);
    try std.testing.expectEqualStrings("calle", fault.name);
    const err_text = try unknown_column_error(arena, "calls", bad_parsed.object, fault, valid);
    try std.testing.expect(std.mem.find(
        u8,
        err_text,
        "group={\"path\", \"callee\"}",
    ) != null);
}
