//! Row-polymorphic static schema & type checker for codemode functional collection pipelines.
//! Runs on the parsed Lua AST before any I/O or execution (wired from `static_check.check_from`).
//! Infers closed/open record schemas for built-in sources (`files{}`, `symbols{}`, `grep{}`)
//! across local bindings and method chains (`:filter`, `:reject`, `:pick`, `:agg`, `:sort_by`,
//! `:top`, `:count_by`, `:group_by`, `:uniq`, `:sum`, `:stats`, `:min_by`, `:max_by`, `:map`,
//! `:index_by`, `:join_by`, `:left_join`, `:semi_join`, `:anti_join`, `:first`, `:last`,
//! `:count`, `:any`, `:every`, `:none`, `:partition`), catching unknown columns, invalid filter
//! operators, and obvious type mismatches in <0.2 ms before any disk scan runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const data_helpers = @import("data_helpers.zig");
const name_check = @import("name_check.zig");
const surface = @import("surface.zig");
const TestScope = @import("../scout/test_scope.zig");
const def_kind = @import("../scout/def_kind.zig");

const DEPTH_MAX: u32 = 32;
const COLS_MAX: usize = 64;

pub const ColType = enum(u8) {
    str,
    int,
    bool,
    any,
};

pub const ColDef = struct {
    name: []const u8,
    ty: ColType,
};

pub const RowSchema = union(enum) {
    closed: []const ColDef,
    open: []const ColDef,
    scalar: ColType,
    unknown,

    fn find_col(self: RowSchema, name: []const u8) ?ColDef {
        const cols = switch (self) {
            .closed, .open => |c| c,
            else => return null,
        };
        for (cols) |col| {
            if (std.mem.eql(u8, col.name, name)) return col;
        }
        return null;
    }

    fn closed_cols(self: RowSchema) ?[]const ColDef {
        return switch (self) {
            .closed => |c| c,
            else => null,
        };
    }
};

const FILES_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "lang", .ty = .str },
    .{ .name = "bytes", .ty = .int },
    .{ .name = "lines", .ty = .int },
    .{ .name = "ext", .ty = .str },
    .{ .name = "frecency", .ty = .int },
    .{ .name = "mtime", .ty = .int },
    .{ .name = "kind", .ty = .str },
    .{ .name = "ignored", .ty = .bool },
    .{ .name = "tree_size", .ty = .int },
    .{ .name = "depth", .ty = .int },
    .{ .name = "target", .ty = .str },
    .{ .name = "name", .ty = .str },
    .{ .name = "dir", .ty = .str },
};

const PROCS_COLS = [_]ColDef{
    .{ .name = "pid", .ty = .int },
    .{ .name = "ppid", .ty = .int },
    .{ .name = "pgid", .ty = .int },
    .{ .name = "state", .ty = .str },
    .{ .name = "etime", .ty = .str },
    .{ .name = "name", .ty = .str },
    .{ .name = "cmd", .ty = .str },
    .{ .name = "job", .ty = .str },
    .{ .name = "owned", .ty = .bool },
    .{ .name = "rss_kb", .ty = .int },
};

const ENUMERATE_COLS = [_]ColDef{
    .{ .name = "index", .ty = .int },
    .{ .name = "value", .ty = .any },
};

const DEFS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "end_line", .ty = .int },
    .{ .name = "name", .ty = .str },
    .{ .name = "kind", .ty = .str },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "signature", .ty = .str },
    .{ .name = "text", .ty = .str },
    .{ .name = "body", .ty = .str },
    .{ .name = "lines", .ty = .int },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "dir", .ty = .str },
};

const CALLS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "callee", .ty = .str },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "enclosing_type", .ty = .str },
    .{ .name = "text", .ty = .str },
    .{ .name = "leaf", .ty = .str },
    .{ .name = "receiver", .ty = .str },
    .{ .name = "resolved_callee", .ty = .str },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "dir", .ty = .str },
    .{ .name = "is_external", .ty = .bool },
    .{ .name = "resolved_path", .ty = .str },
};
/// `symbols{kind="calls", into=...}`.
const CALLS_INTO_COLS = CALLS_COLS ++ [_]ColDef{
    .{ .name = "target", .ty = .str },
    .{ .name = "via", .ty = .str },
    .{ .name = "target_path", .ty = .str },
    .{ .name = "target_kind", .ty = .str },
    .{ .name = "target_line", .ty = .int },
};

const REFS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "name", .ty = .str },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "enclosing_type", .ty = .str },
    .{ .name = "kind", .ty = .str },
    .{ .name = "text", .ty = .str },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "dir", .ty = .str },
};
/// `symbols{kind="refs", into=...}`.
const REFS_INTO_COLS = REFS_COLS ++ [_]ColDef{
    .{ .name = "target", .ty = .str },
    .{ .name = "via", .ty = .str },
    .{ .name = "target_path", .ty = .str },
    .{ .name = "target_kind", .ty = .str },
    .{ .name = "target_line", .ty = .int },
};

const IMPORTS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "target", .ty = .str },
    .{ .name = "alias", .ty = .str },
    .{ .name = "kind", .ty = .str },
    .{ .name = "resolved_path", .ty = .str },
    .{ .name = "module", .ty = .str },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "dir", .ty = .str },
    .{ .name = "resolved_dir", .ty = .str },
    .{ .name = "is_external", .ty = .bool },
};

const CALLERS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "callee", .ty = .str },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "snippet", .ty = .str },
    .{ .name = "text", .ty = .str },
    .{ .name = "dir", .ty = .str },
};
/// `symbols{kind="callers", into=...}`.
const CALLERS_INTO_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "enclosing_type", .ty = .str },
    .{ .name = "callee", .ty = .str },
    .{ .name = "target", .ty = .str },
    .{ .name = "via", .ty = .str },
    .{ .name = "target_path", .ty = .str },
    .{ .name = "target_kind", .ty = .str },
    .{ .name = "target_line", .ty = .int },
    .{ .name = "test_block", .ty = .bool },
    .{ .name = "text", .ty = .str },
    .{ .name = "dir", .ty = .str },
};

const GREP_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "line", .ty = .int },
    .{ .name = "col", .ty = .int },
    .{ .name = "text", .ty = .str },
    .{ .name = "match", .ty = .str },
    .{ .name = "cap1", .ty = .str },
    .{ .name = "cap2", .ty = .str },
    .{ .name = "cap3", .ty = .str },
    .{ .name = "cap4", .ty = .str },
    .{ .name = "cap5", .ty = .str },
    .{ .name = "cap6", .ty = .str },
    .{ .name = "cap7", .ty = .str },
    .{ .name = "cap8", .ty = .str },
    .{ .name = "cap9", .ty = .str },
    .{ .name = "captures", .ty = .any },
    .{ .name = "end_line", .ty = .int },
    .{ .name = "enclosing", .ty = .str },
    .{ .name = "enclosing_type", .ty = .str },
    .{ .name = "body", .ty = .str },
    .{ .name = "dir", .ty = .str },
    .{ .name = "test_block", .ty = .bool },
};

const SECTIONS_COLS = [_]ColDef{
    .{ .name = "path", .ty = .str },
    .{ .name = "dir", .ty = .str },
    .{ .name = "index", .ty = .int },
    .{ .name = "line", .ty = .int },
    .{ .name = "end_line", .ty = .int },
    .{ .name = "header", .ty = .str },
    .{ .name = "body", .ty = .str },
    .{ .name = "lines", .ty = .int },
    .{ .name = "bytes", .ty = .int },
};

const TOP_COLS = [_]ColDef{
    .{ .name = "key", .ty = .any },
    .{ .name = "count", .ty = .int },
};

const ENTRIES_COLS = [_]ColDef{
    .{ .name = "key", .ty = .any },
    .{ .name = "value", .ty = .any },
};

const Checker = struct {
    arena: Allocator,
    tree: *const Ast,
    defined: *const name_check.Defined,
    protected: []const bool,
    var_schemas: []RowSchema,
    reassigned: []bool,
    checked: []bool,
    problems: *std.ArrayList([]const u8),

    fn report(self: *Checker, line: i32, msg: []const u8) Allocator.Error!void {
        const l: u32 = @intCast(@max(line, 1));
        const full = try self.arena.print("[string \"codemode\"]:{d}: {s}", .{ l, msg });
        try self.problems.append(self.arena, full);
    }

    fn strip_paren(self: *const Checker, id: NodeId) NodeId {
        var cur = id;
        var steps: u32 = 0;
        while (cur != 0 and steps < DEPTH_MAX) : (steps += 1) {
            const n = self.tree.full(cur);
            if (n.kind != .paren) break;
            cur = n.a;
        }
        return cur;
    }

    fn literal_str(self: *const Checker, id: NodeId) ?[]const u8 {
        const cur = self.strip_paren(id);
        if (cur == 0) return null;
        const n = self.tree.full(cur);
        if (n.kind != .string) return null;
        return self.tree.str_text(@intCast(n.v));
    }

    fn table_field(self: *const Checker, tbl_id: NodeId, want: []const u8) ?NodeId {
        const cur = self.strip_paren(tbl_id);
        if (cur == 0) return null;
        const n = self.tree.full(cur);
        if (n.kind != .table) return null;
        const vals = self.tree.span_ids(n.list);
        const keys = self.tree.span_ids(n.list2);
        var found: ?NodeId = null;
        for (vals, keys) |vid, kid| {
            if (kid == 0) continue;
            const k = self.literal_str(kid) orelse continue;
            if (std.mem.eql(u8, k, want)) found = vid;
        }
        return found;
    }

    fn literal_str_list(self: *Checker, id: NodeId) Allocator.Error!?[]const []const u8 {
        const cur = self.strip_paren(id);
        if (cur == 0) return null;
        const n = self.tree.full(cur);
        if (n.kind == .string) {
            const one = try self.arena.alloc([]const u8, 1);
            one[0] = self.tree.str_text(@intCast(n.v));
            return one;
        }
        if (n.kind != .table) return null;
        const vals = self.tree.span_ids(n.list);
        const keys = self.tree.span_ids(n.list2);
        var out: std.ArrayList([]const u8) = .empty;
        for (vals, keys) |vid, kid| {
            if (kid != 0) return null;
            const s = self.literal_str(vid) orelse return null;
            if (out.items.len >= COLS_MAX) return null;
            try out.append(self.arena, s);
        }
        return out.items;
    }

    fn source_schema(self: *Checker, call_id: NodeId) Allocator.Error!RowSchema {
        const node = self.tree.full(call_id);
        const callee = self.tree.full(node.a);
        if (callee.kind != .global or callee.a != 0) return .unknown;
        const name = self.tree.name_text(callee.name);
        if (self.defined.has(name)) return .unknown;

        const args = self.tree.span_ids(node.list);
        const arg0: NodeId = if (args.len > 0) self.strip_paren(args[0]) else 0;

        // Check for schema=true or count=true which change output shape.
        if (arg0 != 0) {
            if (self.table_field(arg0, "schema")) |sv| {
                if (self.tree.full(self.strip_paren(sv)).kind == .true) return .unknown;
            }
            if (self.table_field(arg0, "continue") != null) return .unknown;
        }

        var base: RowSchema = .unknown;
        if (std.mem.eql(u8, name, "files")) {
            base = .{ .closed = &FILES_COLS };
        } else if (std.mem.eql(u8, name, "symbols")) {
            const kind_node = if (arg0 != 0) self.table_field(arg0, "kind") else null;
            if (kind_node == null) {
                base = .{ .closed = &DEFS_COLS };
            } else if (self.literal_str(kind_node.?)) |ks| {
                if (std.mem.eql(u8, ks, "defs") or def_kind.is_kind_name(ks)) {
                    base = .{ .closed = &DEFS_COLS };
                } else if (std.mem.eql(u8, ks, "calls")) {
                    base = if (self.table_field(arg0, "into") != null)
                        .{ .closed = &CALLS_INTO_COLS }
                    else
                        .{ .closed = &CALLS_COLS };
                } else if (std.mem.eql(u8, ks, "refs")) {
                    base = if (self.table_field(arg0, "into") != null)
                        .{ .closed = &REFS_INTO_COLS }
                    else
                        .{ .closed = &REFS_COLS };
                } else if (std.mem.eql(u8, ks, "imports")) {
                    base = .{ .closed = &IMPORTS_COLS };
                } else if (std.mem.eql(u8, ks, "callers")) {
                    base = if (self.table_field(arg0, "into") != null)
                        .{ .closed = &CALLERS_INTO_COLS }
                    else
                        .{ .closed = &CALLERS_COLS };
                } else {
                    return .unknown;
                }
            } else {
                return .unknown;
            }
        } else if (std.mem.eql(u8, name, "grep")) {
            if (arg0 != 0) {
                if (self.table_field(arg0, "pattern")) |pv| {
                    if (self.literal_str(pv)) |pat| {
                        if (std.mem.find(u8, pat, "(?<") != null) {
                            base = .{ .open = &GREP_COLS };
                        } else {
                            base = .{ .closed = &GREP_COLS };
                        }
                    } else {
                        base = .{ .open = &GREP_COLS };
                    }
                } else {
                    base = .{ .closed = &GREP_COLS };
                }
            } else {
                base = .{ .closed = &GREP_COLS };
            }
        } else if (std.mem.eql(u8, name, "procs")) {
            base = .{ .closed = &PROCS_COLS };
        } else if (std.mem.eql(u8, name, "db")) {
            if (arg0 != 0) {
                if (self.table_field(arg0, "from")) |fv| {
                    if (self.literal_str(fv)) |fs| {
                        if (std.mem.eql(u8, fs, "procs")) {
                            base = .{ .closed = &PROCS_COLS };
                        } else return .unknown;
                    } else return .unknown;
                } else return .unknown;
            } else return .unknown;
        } else {
            return .unknown;
        }
        return base;
    }

    fn project_schema(self: *Checker, base: RowSchema, cols: []const []const u8) Allocator.Error!RowSchema {
        var out: std.ArrayList(ColDef) = .empty;
        for (cols) |cname| {
            const ty: ColType = if (base.find_col(cname)) |c| c.ty else .any;
            try out.append(self.arena, .{ .name = cname, .ty = ty });
        }
        return .{ .closed = out.items };
    }

    fn infer(self: *Checker, id: NodeId, depth: u32) Allocator.Error!RowSchema {
        if (id == 0 or depth >= DEPTH_MAX) return .unknown;
        const cur = self.strip_paren(id);
        if (cur == 0) return .unknown;
        const n = self.tree.full(cur);
        switch (n.kind) {
            .local => {
                const vid: usize = @intCast(n.v);
                if (vid < self.var_schemas.len and !self.reassigned[vid]) {
                    return self.var_schemas[vid];
                }
                return .unknown;
            },
            .call => return self.source_schema(cur),
            .method_call => return self.check_method(cur, depth),
            else => return .unknown,
        }
    }

    /// Reports a removed column that a callback reads from its row. The row gives nil there, so
    /// the callback would keep or drop every row.
    fn check_callbacks(
        self: *Checker,
        schema: RowSchema,
        method: []const u8,
        args: []const NodeId,
    ) Allocator.Error!void {
        if (schema.closed_cols() == null) return;
        const row_index: usize = if (std.mem.eql(u8, method, "reduce")) 1 else 0;
        for (args) |arg| {
            const node = self.tree.full(self.strip_paren(arg));
            switch (node.kind) {
                .function => try self.check_callback(schema, method, node, row_index),
                .table => for (self.tree.span_ids(node.list)) |item| {
                    const column = self.tree.full(self.strip_paren(item));
                    if (column.kind == .function)
                        try self.check_callback(schema, method, column, 0);
                },
                else => {},
            }
        }
    }

    fn check_callback(
        self: *Checker,
        schema: RowSchema,
        method: []const u8,
        function: ast_module.Full,
        row_index: usize,
    ) Allocator.Error!void {
        const params = self.tree.span_ids(self.tree.protos.items[@intCast(function.v)].params);
        if (row_index >= params.len) return;
        for (self.tree.nodes.items(.kind), 0..) |kind, id| {
            if (kind != .index) continue;
            const index = self.tree.full(@intCast(id));
            if (index.v == 0) continue;
            const row = self.tree.full(self.strip_paren(index.a));
            if (row.kind != .local or row.v != params[row_index]) continue;
            const next = removed_column(schema, self.tree.str_text(@intCast(index.v))) orelse
                continue;
            try self.report(index.line, try self.arena.print("{s}: {s}", .{ method, next }));
        }
    }

    fn check_method(self: *Checker, id: NodeId, depth: u32) Allocator.Error!RowSchema {
        const node = self.tree.full(id);
        const recv_schema = try self.infer(node.a, depth + 1);
        const mname = self.tree.name_text(node.name);
        const args = self.tree.span_ids(node.list);
        const do_report = !self.protected[id] and !self.checked[id];
        if (id < self.checked.len) self.checked[id] = true;
        if (do_report) try self.check_callbacks(recv_schema, mname, args);

        const HelperMethod = enum {
            where,
            filter,
            reject,
            partition,
            first,
            last,
            count,
            any,
            every,
            none,
            having,
            sort_by,
            order_by,
            group_by,
            uniq,
            distinct,
            sum,
            stats,
            top,
            count_by,
            min_by,
            max_by,
            select,
            rename,
            pick,
            pluck,
            map,
            index_by,
            agg,
            take,
            limit,
            drop,
            offset,
            reverse,
            compact,
            entries,
            enumerate,
            where_any,
            extend,
            concat,
            union_all,
            @"union",
            join_by,
            inner_join,
            left_join,
            semi_join,
            intersect,
            anti_join,
            except,
            top_per,
            window,
            extract,
            sections,
            parse_files,
        };
        const hm = std.meta.stringToEnum(HelperMethod, mname) orelse return .unknown;

        switch (hm) {
            .where, .having, .filter, .reject, .partition, .first, .last, .count, .any, .every, .none => {
                if (args.len >= 1 and do_report) {
                    try self.check_predicate(recv_schema, args[0], mname, node.line);
                }
                return switch (hm) {
                    .where, .having, .filter, .reject => recv_schema,
                    else => .unknown,
                };
            },
            .where_any => {
                if (args.len >= 1 and do_report) {
                    const pcur = self.strip_paren(args[0]);
                    if (pcur != 0 and self.tree.full(pcur).kind == .table) {
                        const pvals = self.tree.span_ids(self.tree.full(pcur).list);
                        for (pvals) |pv| {
                            try self.check_predicate(recv_schema, pv, mname, node.line);
                        }
                    }
                }
                return recv_schema;
            },
            .extend => {
                if (args.len == 0) return recv_schema;
                const ecur = self.strip_paren(args[0]);
                if (ecur == 0) return recv_schema;
                const en = self.tree.full(ecur);
                if (en.kind != .table) return .unknown;
                const base_cols = switch (recv_schema) {
                    .closed, .open => |c| c,
                    else => return .unknown,
                };
                var out: std.ArrayList(ColDef) = .empty;
                try out.appendSlice(self.arena, base_cols);
                const vals = self.tree.span_ids(en.list);
                const keys = self.tree.span_ids(en.list2);
                for (vals, keys) |vid, kid| {
                    if (kid == 0) continue;
                    const cname = self.literal_str(kid) orelse continue;
                    const vn = self.tree.full(self.strip_paren(vid));
                    const cty: ColType = switch (vn.kind) {
                        .string => .str,
                        .int, .float => .int,
                        .true, .false => .bool,
                        else => .any,
                    };
                    var replaced = false;
                    for (out.items) |*existing| {
                        if (std.mem.eql(u8, existing.name, cname)) {
                            existing.ty = cty;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced and out.items.len < COLS_MAX) {
                        try out.append(self.arena, .{ .name = cname, .ty = cty });
                    }
                }
                return switch (recv_schema) {
                    .closed => .{ .closed = out.items },
                    .open => .{ .open = out.items },
                    else => .unknown,
                };
            },
            .concat, .union_all, .@"union" => {
                if (args.len == 0) return recv_schema;
                const rhs_schema = try self.infer(args[0], depth + 1);
                if (recv_schema == .unknown) return rhs_schema;
                if (rhs_schema == .unknown) return recv_schema;
                const lc = recv_schema.closed_cols() orelse return recv_schema;
                const rc = rhs_schema.closed_cols() orelse return recv_schema;
                var merged: std.ArrayList(ColDef) = .empty;
                try merged.appendSlice(self.arena, lc);
                for (rc) |c| {
                    if (recv_schema.find_col(c.name) == null and merged.items.len < COLS_MAX) {
                        try merged.append(self.arena, c);
                    }
                }
                return .{ .closed = merged.items };
            },
            .sort_by, .order_by => {
                if (args.len >= 1 and do_report) {
                    if (self.literal_str(args[0])) |raw| {
                        const col = if (raw.len > 1 and raw[0] == '-') raw[1..] else raw;
                        _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                    } else if (self.tree.full(args[0]).kind == .table) {
                        const tn = self.tree.full(args[0]);
                        const tvals = self.tree.span_ids(tn.list);
                        const tkeys = self.tree.span_ids(tn.list2);
                        for (tvals, tkeys) |vid, kid| {
                            if (kid != 0) continue;
                            if (self.literal_str(vid)) |raw| {
                                const col = if (raw.len > 1 and raw[0] == '-') raw[1..] else raw;
                                _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                            }
                        }
                    }
                }
                return recv_schema;
            },
            .group_by, .uniq, .distinct, .min_by, .max_by => {
                if (args.len >= 1 and do_report) {
                    if (self.literal_str(args[0])) |col| {
                        _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                    }
                }
                return if (hm == .uniq or hm == .distinct) recv_schema else .unknown;
            },
            .sum, .stats => {
                if (args.len >= 1 and do_report) {
                    if (self.literal_str(args[0])) |col| {
                        if (try self.check_col_exists(recv_schema, col, mname, node.line)) |cdef| {
                            if (cdef.ty == .str or cdef.ty == .bool) {
                                const msg = try self.arena.print(
                                    "{s}: column \"{s}\" has type {t}, expected numeric",
                                    .{ mname, col, cdef.ty },
                                );
                                try self.report(node.line, msg);
                            }
                        }
                    }
                }
                return .unknown;
            },
            .top, .count_by => {
                if (args.len >= 1 and do_report) {
                    if (self.literal_str(args[0])) |col| {
                        _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                    }
                }
                return .{ .closed = &TOP_COLS };
            },
            .select, .pick => {
                if (args.len == 0) return .unknown;
                var picked: std.ArrayList([]const u8) = .empty;
                if (self.literal_str(args[0]) != null) {
                    for (args) |aid| {
                        if (self.literal_str(aid)) |s| {
                            try picked.append(self.arena, s);
                        } else break;
                    }
                } else if (try self.literal_str_list(args[0])) |list| {
                    try picked.appendSlice(self.arena, list);
                } else {
                    return .unknown;
                }
                if (do_report) {
                    for (picked.items) |col| {
                        _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                    }
                }
                return self.project_schema(recv_schema, picked.items);
            },
            .map, .pluck => {
                if (args.len >= 1) {
                    if (self.literal_str(args[0])) |col| {
                        if (do_report) {
                            if (try self.check_col_exists(recv_schema, col, mname, node.line)) |cdef| {
                                return .{ .scalar = cdef.ty };
                            }
                        } else if (recv_schema.find_col(col)) |cdef| {
                            return .{ .scalar = cdef.ty };
                        }
                    }
                }
                return .unknown;
            },
            .index_by => {
                if (args.len >= 1 and do_report) {
                    if (self.literal_str(args[0])) |col| {
                        _ = try self.check_col_exists(recv_schema, col, mname, node.line);
                    }
                    if (args.len >= 2) {
                        if (self.literal_str(args[1])) |vcol| {
                            _ = try self.check_col_exists(recv_schema, vcol, mname, node.line);
                        }
                    }
                }
                return .unknown;
            },
            .agg => {
                if (args.len == 0) return .unknown;
                const arg0 = self.strip_paren(args[0]);
                const arg1: NodeId = if (args.len >= 2) self.strip_paren(args[1]) else 0;
                // A second argument that is no literal (`cols`) can hold the aggregations or the
                // order. After a list, which names no aggregation, it holds the aggregations.
                const two = arg0 != 0 and arg1 != 0;
                const open = two and switch (self.tree.full(arg1).kind) {
                    .table, .string, .nil => false,
                    else => true,
                };
                if (open and self.has_named_entry(self.tree.full(arg0))) return .unknown;
                const multi_group = two and self.tree.full(arg0).kind == .table and
                    (open or self.tree.full(arg1).kind == .table);
                const ungrouped = arg0 != 0 and self.tree.full(arg0).kind == .table and !multi_group;
                const grp_id: NodeId = if (ungrouped) 0 else arg0;
                const spec_id: NodeId = if (ungrouped) arg0 else arg1;
                const ord_idx: usize = if (ungrouped) 1 else 2;
                const ord_id: NodeId = if (args.len > ord_idx) args[ord_idx] else 0;
                const out_schema = try self.derive_agg_schema(recv_schema, grp_id, spec_id, do_report, node.line);
                if (ord_id != 0 and do_report) {
                    if (self.literal_str(ord_id)) |raw_ord| {
                        const ord_col = if (raw_ord.len > 1 and raw_ord[0] == '-') raw_ord[1..] else raw_ord;
                        _ = try self.check_col_exists(out_schema, ord_col, "agg(order)", node.line);
                    }
                }
                return out_schema;
            },
            .take, .limit, .drop, .offset, .reverse, .compact, .top_per => return recv_schema,
            .rename, .window, .extract, .parse_files => return .unknown,
            .sections => return .{ .closed = &SECTIONS_COLS },
            .entries => return .{ .closed = &ENTRIES_COLS },
            .enumerate => return .{ .closed = &ENUMERATE_COLS },
            .join_by, .inner_join, .left_join, .semi_join, .intersect, .anti_join, .except => {
                if (args.len < 2) return .unknown;
                const rhs_schema = try self.infer(args[0], depth + 1);
                if (args.len >= 2 and do_report) {
                    if (self.literal_str(args[1])) |lk| {
                        _ = try self.check_col_exists(recv_schema, lk, mname, node.line);
                        const rk = if (args.len >= 3) self.literal_str(args[2]) else lk;
                        if (rk) |right_col| {
                            if (rhs_schema != .scalar) {
                                _ = try self.check_col_exists(rhs_schema, right_col, mname, node.line);
                            }
                        }
                    }
                }
                if (hm == .semi_join or hm == .intersect or hm == .anti_join or hm == .except) return recv_schema;
                if (self.literal_str(args[1]) == null or (args.len >= 3 and self.literal_str(args[2]) == null) or args.len >= 4) {
                    return .unknown;
                }
                const lc = recv_schema.closed_cols() orelse return .unknown;
                const rc = rhs_schema.closed_cols() orelse return .unknown;
                var merged: std.ArrayList(ColDef) = .empty;
                try merged.appendSlice(self.arena, lc);
                for (rc) |c| {
                    if (recv_schema.find_col(c.name) == null and merged.items.len < COLS_MAX) {
                        try merged.append(self.arena, c);
                    }
                }
                return .{ .closed = merged.items };
            },
        }
    }

    fn has_named_entry(self: *Checker, node: ast_module.Full) bool {
        if (node.kind != .table) return false;
        for (self.tree.span_ids(node.list2)) |kid| if (kid != 0) return true;
        return false;
    }

    fn derive_agg_schema(
        self: *Checker,
        base: RowSchema,
        grp_id: NodeId,
        spec_id: NodeId,
        do_report: bool,
        line: i32,
    ) Allocator.Error!RowSchema {
        var out: std.ArrayList(ColDef) = .empty;
        if (grp_id != 0) {
            const gcur = self.strip_paren(grp_id);
            const gn = self.tree.full(gcur);
            if (gn.kind == .function) {
                try out.append(self.arena, .{ .name = "key", .ty = .any });
            } else if (self.has_named_entry(gn)) {
                const gkeys = self.tree.span_ids(gn.list2);
                const gvals = self.tree.span_ids(gn.list);
                for (gvals, gkeys) |vid, kid| {
                    const col = self.literal_str(vid);
                    const alias = if (kid != 0) self.literal_str(kid) else col;
                    const name = alias orelse return .unknown;
                    const cdef = if (col) |c|
                        if (do_report)
                            try self.check_col_exists(base, c, "agg", line)
                        else
                            base.find_col(c)
                    else
                        null;
                    const ty = if (cdef) |c| c.ty else .any;
                    try out.append(self.arena, .{ .name = name, .ty = ty });
                }
            } else if (try self.literal_str_list(grp_id)) |gcols| {
                for (gcols) |gc| {
                    const cdef = if (do_report)
                        try self.check_col_exists(base, gc, "agg", line)
                    else
                        base.find_col(gc);
                    try out.append(self.arena, .{ .name = gc, .ty = if (cdef) |c| c.ty else .any });
                }
            } else if (gn.kind != .nil) {
                return .unknown;
            }
        }
        if (spec_id == 0) return .unknown;
        const sn = self.tree.full(self.strip_paren(spec_id));
        if (sn.kind != .table) return .unknown;
        const vals = self.tree.span_ids(sn.list);
        const keys = self.tree.span_ids(sn.list2);
        for (vals, keys) |vid, kid| {
            const alias = if (kid != 0) self.literal_str(kid) else null;
            const expr = self.literal_str(vid);
            var out_ty: ColType = .any;
            if (expr) |e| {
                out_ty = try self.check_agg_expr(base, e, do_report, line);
            }
            if (alias) |a| {
                if (out.items.len < COLS_MAX) {
                    try out.append(self.arena, .{ .name = a, .ty = out_ty });
                }
            }
        }
        return .{ .closed = out.items };
    }

    fn check_agg_expr(
        self: *Checker,
        base: RowSchema,
        expr: []const u8,
        do_report: bool,
        line: i32,
    ) Allocator.Error!ColType {
        const trimmed = std.mem.trim(u8, expr, " \t");
        if (std.mem.eql(u8, trimmed, "count") or std.mem.eql(u8, trimmed, "count(*)")) return .int;
        const open_p = std.mem.findScalar(u8, trimmed, '(') orelse {
            if (do_report) {
                const msg = try self.arena.print(
                    "agg: unknown aggregation \"{s}\" (use count, count_if(col), count_distinct(col), count_distinct_if(col, expr), sum(col), avg(col), min(col), max(col), first(col))",
                    .{trimmed},
                );
                try self.report(line, msg);
            }
            return .any;
        };
        if (trimmed[trimmed.len - 1] != ')') return .any;
        const op_name = std.mem.trim(u8, trimmed[0..open_p], " \t");
        const col_name = std.mem.trim(u8, trimmed[open_p + 1 .. trimmed.len - 1], " \t");
        const AggFn = enum {
            count,
            count_if,
            count_distinct,
            count_distinct_if,
            sum,
            avg,
            min,
            max,
            first,
            collect,
            collect_distinct,
        };
        const agg_fn = std.meta.stringToEnum(AggFn, op_name) orelse {
            if (do_report) {
                const msg = try self.arena.print(
                    "agg: unknown function \"{s}\" in \"{s}\" (valid: count, count_if, count_distinct, count_distinct_if, sum, avg, min, max, first, collect, collect_distinct)",
                    .{ op_name, trimmed },
                );
                try self.report(line, msg);
            }
            return .any;
        };
        if (agg_fn == .count_if) {
            if (data_helpers.parse_count_if_compound(col_name)) |ci| {
                if (do_report) {
                    for (ci.clauses[0..ci.len]) |cl| {
                        for (cl.atoms[0..cl.len]) |at| {
                            if (at.field.len > 0) {
                                _ = try self.check_col_exists(base, at.field, "agg", line);
                            }
                        }
                    }
                }
            }
            return .int;
        }
        if (agg_fn == .count_distinct_if) {
            if (std.mem.findScalar(u8, col_name, ',')) |cm| {
                const distinct_col = std.mem.trim(u8, col_name[0..cm], " \t");
                const cond_raw = std.mem.trim(u8, col_name[cm + 1 ..], " \t");
                if (do_report and distinct_col.len > 0 and !std.mem.eql(u8, distinct_col, "*")) {
                    _ = try self.check_col_exists(base, distinct_col, "agg", line);
                }
                if (data_helpers.parse_count_if_compound(cond_raw)) |ci| {
                    if (do_report) {
                        for (ci.clauses[0..ci.len]) |cl| {
                            for (cl.atoms[0..cl.len]) |at| {
                                if (at.field.len > 0) {
                                    _ = try self.check_col_exists(base, at.field, "agg", line);
                                }
                            }
                        }
                    }
                }
            }
            return .int;
        }
        const base_col_name = if ((agg_fn == .collect or agg_fn == .collect_distinct)) blk: {
            if (std.mem.findScalar(u8, col_name, ',')) |cm| {
                break :blk std.mem.trim(u8, col_name[0..cm], " \t");
            }
            break :blk col_name;
        } else col_name;
        if (base_col_name.len > 0 and !std.mem.eql(u8, base_col_name, "*") and do_report) {
            if (try self.check_col_exists(base, base_col_name, "agg", line)) |cdef| {
                if ((agg_fn == .sum or agg_fn == .avg) and (cdef.ty == .str or cdef.ty == .bool)) {
                    const msg = try self.arena.print(
                        "agg: {s}({s}) requires a numeric column, but \"{s}\" has type {t}",
                        .{ op_name, base_col_name, base_col_name, cdef.ty },
                    );
                    try self.report(line, msg);
                }
            }
        }
        return switch (agg_fn) {
            .count, .count_if, .count_distinct, .count_distinct_if, .sum, .avg => .int,
            .min, .max, .first => if (base.find_col(base_col_name)) |c| c.ty else .any,
            .collect, .collect_distinct => .any,
        };
    }

    fn check_predicate(
        self: *Checker,
        schema: RowSchema,
        pred_id: NodeId,
        method: []const u8,
        line: i32,
    ) Allocator.Error!void {
        const cur = self.strip_paren(pred_id);
        if (cur == 0) return;
        const n = self.tree.full(cur);
        if (n.kind == .string) {
            const col = self.tree.str_text(@intCast(n.v));
            _ = try self.check_col_exists(schema, col, method, line);
            return;
        }
        if (n.kind != .table) return;
        const cols = schema.closed_cols() orelse return;
        _ = cols;
        const vals = self.tree.span_ids(n.list);
        const keys = self.tree.span_ids(n.list2);
        // Check if this is a bare scalar-op table (only valid on scalar collections).
        var all_ops = vals.len > 0;
        for (keys) |kid| {
            if (kid == 0) {
                all_ops = false;
                break;
            }
            const k = self.literal_str(kid) orelse {
                all_ops = false;
                break;
            };
            if (std.meta.stringToEnum(data_helpers.FilterOp, k) == null or schema.find_col(k) != null) {
                all_ops = false;
                break;
            }
        }
        if (all_ops and schema == .scalar) return;

        for (vals, keys) |vid, kid| {
            if (kid == 0) continue;
            const col = self.literal_str(kid) orelse continue;
            if (std.mem.eql(u8, col, "any") or std.mem.eql(u8, col, "not_") or
                std.mem.eql(u8, col, "none") or std.mem.eql(u8, col, "not")) continue;
            if (std.mem.findScalar(u8, col, '.') != null) continue;
            const cdef = (try self.check_col_exists(schema, col, method, line)) orelse continue;
            try self.check_col_predicate_val(cdef, vid, method, line);
        }
    }

    fn check_col_predicate_val(
        self: *Checker,
        col: ColDef,
        val_id: NodeId,
        method: []const u8,
        line: i32,
    ) Allocator.Error!void {
        const cur = self.strip_paren(val_id);
        if (cur == 0) return;
        const n = self.tree.full(cur);
        switch (n.kind) {
            .string => if (col.ty == .int or col.ty == .bool) {
                const msg = try self.arena.print(
                    "{s}: column \"{s}\" has type {t}, got string literal",
                    .{ method, col.name, col.ty },
                );
                try self.report(line, msg);
            },
            .int, .float => if (col.ty == .str or col.ty == .bool) {
                const msg = try self.arena.print(
                    "{s}: column \"{s}\" has type {t}, got number literal",
                    .{ method, col.name, col.ty },
                );
                try self.report(line, msg);
            },
            .true, .false => if (col.ty == .str or col.ty == .int) {
                const msg = try self.arena.print(
                    "{s}: column \"{s}\" has type {t}, got boolean literal",
                    .{ method, col.name, col.ty },
                );
                try self.report(line, msg);
            },
            .table => {
                const vals = self.tree.span_ids(n.list);
                const keys = self.tree.span_ids(n.list2);
                for (vals, keys) |op_vid, op_kid| {
                    if (op_kid == 0) continue;
                    const op_name = self.literal_str(op_kid) orelse continue;
                    const op = std.meta.stringToEnum(data_helpers.FilterOp, op_name) orelse {
                        const hint = suggest_filter_op(op_name);
                        const msg = if (hint) |h|
                            try self.arena.print(
                                "{s}: unknown filter operator \"{s}\" on \"{s}\"; did you mean \"{s}\"?",
                                .{ method, op_name, col.name, h },
                            )
                        else
                            try self.arena.print(
                                "{s}: unknown filter operator \"{s}\" on \"{s}\" (valid: " ++
                                    "ne, gt, ge, lt, le, between, null, in, not_in, contains, " ++
                                    "icontains, prefix, suffix, match, not_match)",
                                .{ method, op_name, col.name },
                            );
                        try self.report(line, msg);
                        continue;
                    };
                    const ov = self.tree.full(self.strip_paren(op_vid));
                    switch (op) {
                        .contains,
                        .not_contains,
                        .icontains,
                        .not_icontains,
                        .prefix,
                        .starts_with,
                        .not_prefix,
                        .not_starts_with,
                        .suffix,
                        .ends_with,
                        .not_suffix,
                        .not_ends_with,
                        .like,
                        .not_like,
                        .match,
                        => if (col.ty == .int or col.ty == .bool) {
                            const msg = try self.arena.print(
                                "{s}: string operator \"{s}\" cannot be used on {t} column \"{s}\"",
                                .{ method, op_name, col.ty, col.name },
                            );
                            try self.report(line, msg);
                        },
                        .gt, .ge, .gte, .lt, .le, .lte => {
                            if (col.ty == .bool) {
                                const msg = try self.arena.print(
                                    "{s}: order operator \"{s}\" cannot be used on bool column \"{s}\"",
                                    .{ method, op_name, col.name },
                                );
                                try self.report(line, msg);
                            } else if (col.ty == .int and ov.kind == .string) {
                                const msg = try self.arena.print(
                                    "{s}: numeric column \"{s}\" with \"{s}\" expects a number, got string",
                                    .{ method, col.name, op_name },
                                );
                                try self.report(line, msg);
                            }
                        },
                        .within => {
                            if (col.ty == .bool or col.ty == .str) {
                                const msg = try self.arena.print(
                                    "{s}: \"within\" requires a numeric epoch column, not {t} column \"{s}\"",
                                    .{ method, col.ty, col.name },
                                );
                                try self.report(line, msg);
                            } else if (ov.kind == .string) {
                                const dur = self.tree.str_text(@intCast(ov.v));
                                if (data_helpers.parse_within_seconds(dur) == null) {
                                    const msg = try self.arena.print(
                                        "{s}: invalid within duration \"{s}\" (use e.g. \"30m\", \"24h\", \"7d\", \"2w\")",
                                        .{ method, dur },
                                    );
                                    try self.report(line, msg);
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    fn check_col_exists(
        self: *Checker,
        schema: RowSchema,
        col: []const u8,
        method: []const u8,
        line: i32,
    ) Allocator.Error!?ColDef {
        if (std.mem.findScalar(u8, col, '.') != null) return null;
        if (schema.find_col(col)) |c| return c;
        const closed = schema.closed_cols() orelse return null;
        if (removed_column(schema, col)) |next| {
            try self.report(line, try self.arena.print("{s}: {s}", .{ method, next }));
            return null;
        }
        const best = closest_col(closed, col);
        var list_buf: std.ArrayList(u8) = .empty;
        for (closed, 0..) |c, i| {
            if (i > 0) try list_buf.appendSlice(self.arena, ", ");
            try list_buf.appendSlice(self.arena, c.name);
        }
        const msg = if (best) |b|
            try self.arena.print(
                "{s}: unknown column \"{s}\"; did you mean \"{s}\"? (columns: {s})",
                .{ method, col, b, list_buf.items },
            )
        else
            try self.arena.print(
                "{s}: unknown column \"{s}\" (columns: {s})",
                .{ method, col, list_buf.items },
            );
        try self.report(line, msg);
        return null;
    }
};

/// The form that replaces `col`, a column that the rows of files, code and text had before; null
/// when the rows have a column of that name, because the script defined it.
fn removed_column(schema: RowSchema, col: []const u8) ?[]const u8 {
    if (schema.closed_cols() == null or schema.find_col("path") == null) return null;
    if (schema.find_col(col) != null) return null;
    const removed = TestScope.RemovedColumn.of(col) orelse return null;
    return removed.next_step(schema.find_col(TestScope.COLUMN) != null);
}

fn suggest_filter_op(bad: []const u8) ?[]const u8 {
    const Aliases = [_]struct { []const u8, []const u8 }{
        .{ "greater", "gt" },
        .{ "greater_than", "gt" },
        .{ "less", "lt" },
        .{ "less_than", "lt" },
        .{ "regex", "match" },
        .{ "pattern", "match" },
        .{ "is_null", "null" },
        .{ "notin", "not_in" },
        .{ "has", "contains" },
    };
    for (Aliases) |pair| {
        if (std.ascii.eqlIgnoreCase(bad, pair[0])) return pair[1];
    }
    return null;
}

fn closest_col(cols: []const ColDef, target: []const u8) ?[]const u8 {
    // Common semantic aliases LLMs confuse across schemas.
    const Semantic = [_]struct { []const u8, []const u8 }{
        .{ "loc", "lines" },
        .{ "size", "bytes" },
        .{ "file", "path" },
        .{ "filename", "name" },
        .{ "extension", "ext" },
        .{ "type", "kind" },
        .{ "caller", "enclosing" },
        .{ "symbol", "name" },
        .{ "func", "name" },
        .{ "fn", "name" },
        .{ "import", "target" },
        .{ "code", "text" },
    };
    for (Semantic) |pair| {
        if (std.ascii.eqlIgnoreCase(target, pair[0])) {
            for (cols) |c| {
                if (std.mem.eql(u8, c.name, pair[1])) return c.name;
            }
        }
    }
    var best: ?[]const u8 = null;
    var best_dist: usize = 3;
    for (cols) |c| {
        const d = edit_distance_capped(target, c.name, 3);
        if (d < best_dist) {
            best_dist = d;
            best = c.name;
        }
    }
    return best;
}

fn edit_distance_capped(a: []const u8, b: []const u8, cap: usize) usize {
    if (a.len > 32 or b.len > 32) return cap;
    const diff = if (a.len > b.len) a.len - b.len else b.len - a.len;
    if (diff >= cap) return cap;
    var prev: [33]usize = undefined;
    var curr: [33]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        curr[0] = i + 1;
        var row_min: usize = curr[0];
        for (b, 0..) |cb, j| {
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            curr[j + 1] = @min(@min(prev[j + 1] + 1, curr[j] + 1), prev[j] + cost);
            row_min = @min(row_min, curr[j + 1]);
        }
        if (row_min >= cap) return cap;
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// Runs flow-sensitive row-polymorphic static schema checking on `tree` from node `first`,
/// appending any problems found to `problems`.
pub fn check_from(
    arena: Allocator,
    tree: *const Ast,
    first: u32,
    defined: *const name_check.Defined,
    protected: []const bool,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const kinds = tree.nodes.items(.kind);
    const n_nodes = kinds.len;
    if (first >= n_nodes) return;

    // 1. Find max VarId and mark any local that is ever reassigned so we never false-positive.
    var max_var: u32 = 0;
    for (kinds, 0..) |k, idx| {
        if (k == .local_decl or k == .local_function or k == .num_for or k == .gen_for) {
            const vars = tree.span_ids(tree.full(@intCast(idx)).vars);
            for (vars) |v| max_var = @max(max_var, v);
        } else if (k == .local) {
            const v: u32 = @intCast(tree.full(@intCast(idx)).v);
            max_var = @max(max_var, v);
        }
    }
    const var_count: usize = @as(usize, max_var) + 1;
    const var_schemas = try arena.alloc(RowSchema, var_count);
    @memset(var_schemas, .unknown);
    const reassigned = try arena.alloc(bool, var_count);
    @memset(reassigned, false);
    const checked = try arena.alloc(bool, n_nodes);
    @memset(checked, false);

    for (kinds, 0..) |k, idx| {
        if (k != .assign) continue;
        const targets = tree.span_ids(tree.full(@intCast(idx)).list2);
        for (targets) |tid| {
            const tn = tree.full(tid);
            if (tn.kind == .local) {
                const vid: usize = @intCast(tn.v);
                if (vid < reassigned.len) reassigned[vid] = true;
            }
        }
    }

    var checker: Checker = .{
        .arena = arena,
        .tree = tree,
        .defined = defined,
        .protected = protected,
        .var_schemas = var_schemas,
        .reassigned = reassigned,
        .checked = checked,
        .problems = problems,
    };

    // 2. Propagate schemas across local declarations in AST order.
    for (kinds, 0..) |k, idx| {
        if (k != .local_decl) continue;
        const n = tree.full(@intCast(idx));
        const vars = tree.span_ids(n.vars);
        const vals = tree.span_ids(n.list);
        const count = @min(vars.len, vals.len);
        for (0..count) |i| {
            const vid: usize = @intCast(vars[i]);
            if (vid < var_schemas.len and !reassigned[vid]) {
                var_schemas[vid] = try checker.infer(vals[i], 0);
            }
        }
    }

    // 3. Check all method_call nodes from `first` onward (outermost chains infer inner ones too).
    for (kinds[first..], first..) |k, idx| {
        if (k != .method_call or checked[idx] or protected[idx]) continue;
        _ = try checker.check_method(@intCast(idx), 0);
    }
    // 4. Static closed-world field & enum checks for `img{...}` calls.
    for (kinds[first..], first..) |k, idx| {
        if (k != .call or protected[idx]) continue;
        try check_img_call(&checker, @intCast(idx));
    }
}
fn check_img_call(self: *Checker, call_id: NodeId) Allocator.Error!void {
    const node = self.tree.full(call_id);
    const callee = self.tree.full(node.a);
    if (callee.kind != .global or callee.a != 0) return;
    if (!std.mem.eql(u8, self.tree.name_text(callee.name), "img")) return;
    if (self.defined.has("img")) return;

    const args = self.tree.span_ids(node.list);
    if (args.len == 0) return;
    const arg0 = self.strip_paren(args[0]);
    if (arg0 == 0) return;
    const tbl = self.tree.full(arg0);
    if (tbl.kind != .table) return;

    const vals = self.tree.span_ids(tbl.list);
    const keys = self.tree.span_ids(tbl.list2);
    for (vals, keys) |vid, kid| {
        if (kid == 0) continue;
        const key_name = self.literal_str(kid) orelse continue;
        const field = std.meta.stringToEnum(surface.ImgField, key_name) orelse {
            const msg = try self.arena.print(
                "img: unknown field \"{s}\" (allowed: path, paths, label, labels, max_side, " ++
                    "attach, tile, crop, crops, compare, mode, threshold, sample, palette, contrast)",
                .{key_name},
            );
            try self.report(node.line, msg);
            continue;
        };
        if (field == .mode) {
            if (self.literal_str(vid)) |mode_str| {
                if (std.meta.stringToEnum(surface.ImgCompareMode, mode_str) == null) {
                    const msg = try self.arena.print(
                        "img: invalid mode \"{s}\" (allowed: both, side_by_side, diff, metrics)",
                        .{mode_str},
                    );
                    try self.report(node.line, msg);
                }
            }
        }
    }
}
