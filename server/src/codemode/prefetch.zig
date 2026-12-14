//! Speculative reads from the straight-line prefix of a Lua chunk. This is not the policy
//! scan: effects must be visited in evaluation order, and no Lua code runs here.
const std = @import("std");
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const Catalog = @import("catalog.zig").Catalog;
const codec = @import("../wire/codec.zig");
const host_json = @import("host_json.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const SOURCE_BYTES_MAX = 16 * 1024;
/// Maximum total bytes of pending prefetched/async read results retained in memory.
pub const ASYNC_PENDING_BYTES: usize = 4 * 1024 * 1024;
const NODES_MAX = 8192;
const WALK_DEPTH_MAX = 64;
const VALUE_DEPTH_MAX = 16;
const SITES_MAX = 64;
const LOCALS_MAX = 128;
const GREP_LIMIT = 5000;

const Tool = enum { read, grep, git_state, code_outline, search_index };
const Helper = enum { git };
const GitVerb = enum { status, diff, log, show };
const Global = enum { text, _ENV };
const Target = union(enum) {
    native: Tool,
    helper: Helper,
    git_verb: GitVerb,
    transparent,
    effectful,
    barrier,
};
const Schema = union(enum) { unread, invalid, parsed: Object };
pub const Site = struct { tool: Tool, args: []const u8, structured: bool = false };

/// The parser must keep expression syntax: folded operators are not literal keys or numbers.
pub fn sites(arena: Allocator, ast: *const Ast, catalog: ?Catalog) Allocator.Error![]const Site {
    if (ast.source.len > SOURCE_BYTES_MAX or ast.nodes.len > NODES_MAX) return &.{};
    var scan: Scan = .{
        .fold_bytes_left = @intCast(ast.source.len * VALUE_DEPTH_MAX),
    };
    for (ast.span_ids(ast.get(ast.body, .list))) |id| {
        const node = ast.full(id);
        switch (node.kind) {
            .empty_stmt => {},
            .call_stmt => _ = try scan.visit(arena, ast, catalog, node.a, .{}),
            .local_decl => {
                const values = ast.span_ids(node.list);
                const vars = ast.span_ids(node.vars);
                const single = values.len == 1 and vars.len == 1;
                var scalar: ?Value = null;
                for (values) |expr| {
                    scalar = try scan.visit(arena, ast, catalog, expr, .{
                        .value = if (single and unwrapped(ast, expr).kind != .table) 0 else null,
                    });
                    if (scan.stopped) break;
                }
                if (!single or scan.stopped or scan.locals.count() >= LOCALS_MAX) break;
                const variable = ast.vars.items[vars[0]];
                const name = ast.name_text(variable.name);
                if (std.meta.stringToEnum(Global, name) == ._ENV or variable.attrib == .close)
                    break;
                if (std.meta.stringToEnum(Helper, name)) |helper| scan.shadowed.insert(helper);
                if (scalar) |item| {
                    if (item == .array or item == .object) scalar = null;
                }
                try scan.locals.put(arena, variable.name, scalar);
            },
            else => break,
        }
        if (scan.stopped or scan.out.items.len >= SITES_MAX) break;
    }
    // A deep expression invalidates the analysis, not just that expression's candidate.
    return if (scan.too_deep) &.{} else scan.out.items;
}

const Request = struct {
    walk: u32 = 0,
    // null: visit effects only; otherwise the depth relative to the literal's root.
    value: ?u32 = null,

    fn child(request: Request) Request {
        return .{ .walk = request.walk + 1, .value = if (request.value) |n| n + 1 else null };
    }
};

const Scan = struct {
    locals: std.AutoHashMapUnmanaged(ast_module.NameId, ?Value) = .empty,
    shadowed: std.EnumSet(Helper) = .{},
    out: std.ArrayList(Site) = .empty,
    schemas: std.EnumArray(Tool, Schema) = .initFill(.unread),
    fold_bytes_left: u32,
    stopped: bool = false,
    too_deep: bool = false,

    // Bounded by WALK_DEPTH_MAX; literal construction has the smaller VALUE_DEPTH_MAX bound.
    fn visit(
        scan: *Scan,
        arena: Allocator,
        ast: *const Ast,
        catalog: ?Catalog,
        id: NodeId,
        request: Request,
    ) Allocator.Error!?Value {
        if (scan.stopped) return null;
        if (request.walk > WALK_DEPTH_MAX) {
            scan.stopped = true;
            scan.too_deep = true;
            return null;
        }
        const node = ast.full(id);
        const child = request.child();
        const want = if (request.value) |depth| depth <= VALUE_DEPTH_MAX else false;
        switch (node.kind) {
            .string => return if (want) .{ .string = ast.str_text(@intCast(node.v)) } else null,
            .int => return if (want and !node.flags.non_decimal)
                .{ .integer = @bitCast(node.v) }
            else
                null,
            .true, .false => return if (want) .{ .bool = node.kind == .true } else null,
            .nil => return if (want) .null else null,
            .local => return if (want) scan.locals.get(node.name) orelse null else null,
            .global, .function, .float => return null,
            .paren => return scan.visit(arena, ast, catalog, node.a, .{
                .walk = child.walk,
                .value = request.value,
            }),
            .table => return scan.table(arena, ast, catalog, &node, child, want),
            .call => try scan.call(arena, ast, catalog, &node, child.walk),
            .binary, .unary => {
                const operands: Request = .{
                    .walk = child.walk,
                    .value = child.value orelse 1,
                };
                const left = try scan.visit(arena, ast, catalog, node.a, operands);
                if (node.kind == .binary and node.op != .@"and" and node.op != .@"or") {
                    const right = try scan.visit(arena, ast, catalog, node.b, operands);
                    if (node.op == .concat and left != null and right != null) {
                        if (left.? == .string and right.? == .string) {
                            const size = left.?.string.len + right.?.string.len;
                            if (size <= SOURCE_BYTES_MAX and size <= scan.fold_bytes_left) {
                                scan.fold_bytes_left -= @intCast(size);
                                return .{ .string = try std.mem.concat(arena, u8, &.{
                                    left.?.string,
                                    right.?.string,
                                }) };
                            }
                        }
                    }
                }
                if (node.kind == .unary and node.op == .neg and left != null) {
                    if (left.? == .integer and left.?.integer != std.math.minInt(i64)) {
                        return .{ .integer = -left.?.integer };
                    }
                }
                scan.stopped = true;
            },
            else => scan.stopped = true,
        }
        return null;
    }

    fn table(
        scan: *Scan,
        arena: Allocator,
        ast: *const Ast,
        catalog: ?Catalog,
        node: *const ast_module.Full,
        child: Request,
        want: bool,
    ) Allocator.Error!?Value {
        var known = want;
        var result: Value = .{ .object = .empty };
        const keys = ast.span_ids(node.list2);
        const values = ast.span_ids(node.list);
        if (keys.len > 0 and keys[0] == 0) {
            result = .{ .array = std.array_list.Managed(Value).init(arena) };
        }
        for (keys, values) |key, expr| {
            const literal_key = key == 0 or ast.get(key, .kind) == .string;
            if (!literal_key) {
                _ = try scan.visit(arena, ast, catalog, key, .{ .walk = child.walk });
                known = false;
            }
            const item = try scan.visit(arena, ast, catalog, expr, .{
                .walk = child.walk,
                .value = if (known) child.value else null,
            });
            if (scan.stopped) return null;
            if (!known) continue;
            const field = item orelse {
                known = false;
                continue;
            };
            if (key == 0 and result == .array and field != .null) {
                try result.array.append(field);
            } else if (key != 0 and result == .object) {
                const name = ast.str_text(@intCast(ast.get(key, .v)));
                if (field == .null) {
                    _ = result.object.swapRemove(name);
                } else {
                    try result.object.put(arena, name, field);
                }
            } else known = false;
        }
        return if (known) result else null;
    }

    fn target(scan: *const Scan, ast: *const Ast, node: ast_module.Full) Target {
        if (node.kind == .global and node.a == 0) {
            const name = ast.name_text(node.name);
            if (std.meta.stringToEnum(Helper, name)) |helper| {
                return if (scan.shadowed.contains(helper)) .barrier else .{ .helper = helper };
            }
            if (std.meta.stringToEnum(Tool, name)) |tool| return .{ .native = tool };
            const global = std.meta.stringToEnum(Global, name) orelse return .barrier;
            return switch (global) {
                .text => .transparent,
                else => .barrier,
            };
        }
        if (node.kind == .index) {
            const recv = unwrapped(ast, node.a);
            const key = unwrapped(ast, node.b);
            if (recv.kind == .global and recv.a == 0 and key.kind == .string) {
                const recv_name = ast.name_text(recv.name);
                if (std.meta.stringToEnum(Helper, recv_name) == .git and
                    !scan.shadowed.contains(.git))
                {
                    const verb_name = ast.str_text(@intCast(key.v));
                    if (std.meta.stringToEnum(GitVerb, verb_name)) |verb| {
                        return .{ .git_verb = verb };
                    }
                }
            }
        }
        return .barrier;
    }

    fn call(
        scan: *Scan,
        arena: Allocator,
        ast: *const Ast,
        catalog: ?Catalog,
        node: *const ast_module.Full,
        depth: u32,
    ) Allocator.Error!void {
        const callee = unwrapped(ast, node.a);
        const binding = scan.target(ast, callee);
        if (binding == .barrier and callee.kind != .global and callee.kind != .local) {
            scan.stopped = true;
            return;
        }
        const args = ast.span_ids(node.list);
        const project = switch (binding) {
            .native => |tool| switch (tool) {
                .code_outline, .search_index => false,
                else => args.len <= 2,
            },
            .helper, .git_verb => args.len <= 1,
            else => false,
        };
        var literal = project;
        var values: [2]Value = .{ .{ .object = .empty }, .null };
        for (args, 0..) |arg, index| {
            const item = try scan.visit(arena, ast, catalog, arg, .{
                .walk = depth,
                .value = if (literal) 0 else null,
            });
            if (scan.stopped) return;
            if (!literal) continue;
            if (item) |v| values[index] = v else literal = false;
        }
        if (binding == .barrier or binding == .effectful) scan.stopped = true;
        const direct = if (binding == .native and catalog != null)
            catalog.?.find(@tagName(binding.native))
        else
            null;
        if (direct) |entry| {
            if (entry.effect != .read) scan.stopped = true;
        }
        if (scan.stopped or !literal or scan.out.items.len >= SITES_MAX) return;
        const projected = switch (binding) {
            .native => |tool| Projection{ .tool = tool, .value = values[0] },
            .helper => |helper| try helper_args(arena, helper, values[0]) orelse return,
            .git_verb => |verb| try git_verb_args(arena, verb, values[0]) orelse return,
            else => unreachable,
        };
        const tool = projected.tool;
        const entry = if (catalog) |host| switch (binding) {
            .native => direct orelse return,
            .helper, .git_verb => host.find(@tagName(tool)) orelse return,
            else => unreachable,
        } else null;
        if (entry) |info| {
            if (info.effect != .read) return;
        }
        const schema: ?Object = if (entry != null and entry.?.strict and !projected.whole) blk: {
            const cached = scan.schemas.getPtr(tool);
            if (cached.* == .unread) {
                cached.* = if (try strict_schema(arena, entry.?.schema_json)) |object|
                    .{ .parsed = object }
                else
                    .invalid;
            }
            break :blk if (cached.* == .parsed) cached.parsed else return;
        } else null;
        const native = try native_args(arena, tool, projected.value, values[1], schema) orelse
            return;
        var json: std.Io.Writer.Allocating = .init(arena);
        var bytes_left: u32 = SOURCE_BYTES_MAX * VALUE_DEPTH_MAX;
        write_canonical(arena, &json.writer, .{ .object = native.object }, &bytes_left) catch |err|
            switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                error.SizeLimit => return,
            };
        try scan.out.append(arena, .{
            .tool = tool,
            .args = json.written(),
            .structured = native.structured,
        });
    }
};

fn unwrapped(ast: *const Ast, id: NodeId) ast_module.Full {
    var node = ast.full(id);
    // Each step descends to a child in the bounded parse.
    while (node.kind == .paren) node = ast.full(node.a);
    return node;
}

const Projection = struct { tool: Tool, value: Value, whole: bool = false };
const GitField = enum {
    base,
    rev,
    range,
    show,
    from,
    dir,
    paths,
    names,
    hunks,
    staged,
    log,
    files,
    context,
    blame,
    audit,
    symbols,
};

fn helper_args(arena: Allocator, helper: Helper, input: Value) Allocator.Error!?Projection {
    var out: Object = .empty;
    const tool: Tool = switch (helper) {
        .git => blk: {
            if (!truth(input)) break :blk .git_state;
            if (input != .object) return null;
            out = input.object;
            if (!out.contains("dir")) {
                if (out.fetchSwapRemove("cwd")) |cwd| try out.put(arena, "dir", cwd.value);
            }
            const show = get(out, "show");
            if (show == .string and std.mem.findScalar(u8, show.string, ':') == null and
                !out.contains("rev"))
            {
                _ = out.swapRemove("show");
                try out.put(arena, "rev", show);
            }
            for (out.keys()) |key| {
                if (std.meta.stringToEnum(GitField, key) == null) return null;
            }
            break :blk .git_state;
        },
    };
    return .{ .tool = tool, .value = .{ .object = out } };
}

fn git_verb_args(arena: Allocator, verb: GitVerb, input: Value) Allocator.Error!?Projection {
    var out: Object = .empty;
    if (truth(input)) {
        if (input != .object) return null;
        out = input.object;
        if (!out.contains("dir")) {
            if (out.fetchSwapRemove("cwd")) |cwd| try out.put(arena, "dir", cwd.value);
        }
    }
    switch (verb) {
        .status => {
            for (out.keys()) |key| {
                const f = std.meta.stringToEnum(GitField, key) orelse return null;
                switch (f) {
                    .dir, .paths => {},
                    else => return null,
                }
            }
        },
        .diff => {
            if (!out.contains("hunks") and !out.contains("names")) {
                try out.put(arena, "hunks", .{ .bool = true });
            }
            for (out.keys()) |key| {
                const f = std.meta.stringToEnum(GitField, key) orelse return null;
                switch (f) {
                    .dir, .base, .rev, .range, .paths, .names, .hunks, .staged, .context => {},
                    else => return null,
                }
            }
        },
        .log => {
            if (!out.contains("log")) {
                if (out.fetchSwapRemove("limit")) |lim| {
                    try out.put(arena, "log", lim.value);
                } else {
                    try out.put(arena, "log", .{ .integer = 10 });
                }
            }
            for (out.keys()) |key| {
                const f = std.meta.stringToEnum(GitField, key) orelse return null;
                switch (f) {
                    .dir, .rev, .range, .paths, .log => {},
                    else => return null,
                }
            }
        },
        .show => {
            const show = get(out, "show");
            if (show == .string and std.mem.findScalar(u8, show.string, ':') == null and
                !out.contains("rev"))
            {
                _ = out.swapRemove("show");
                try out.put(arena, "rev", show);
            }
            for (out.keys()) |key| {
                const f = std.meta.stringToEnum(GitField, key) orelse return null;
                switch (f) {
                    .dir, .rev, .show, .paths, .files, .symbols => {},
                    else => return null,
                }
            }
        },
    }
    return .{ .tool = .git_state, .value = .{ .object = out } };
}
fn get(args: Object, key: []const u8) Value {
    return args.get(key) orelse .null;
}

fn truth(item: Value) bool {
    return item != .null and (item != .bool or item.bool);
}

fn strict_schema(arena: Allocator, json: []const u8) Allocator.Error!?Object {
    const schema = host_json.parse(arena, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (schema == .object) schema.object else null;
}

const Option = enum { structured };
const Expansion = enum { none };
const NativeArgs = struct { object: Object, structured: bool };

fn native_args(
    arena: Allocator,
    tool: Tool,
    input: Value,
    options: Value,
    schema: ?Object,
) Allocator.Error!?NativeArgs {
    if (input != .object) return null;
    var args = input.object;
    var structured = false;
    if (options != .null) {
        if (options != .object) return null;
        for (options.object.keys(), options.object.values()) |key, item| {
            if (std.meta.stringToEnum(Option, key) == null or item != .bool) return null;
            structured = item.bool;
        }
    }
    const properties = if (schema) |s| get(s, "properties") else .null;
    if (properties != .object or !properties.object.contains("structured")) {
        if (args.fetchSwapRemove("structured")) |item| {
            if (item.value != .bool or options != .null) return null;
            structured = item.value.bool;
        }
    }
    if (schema) |s| {
        if (properties != .object) return null;
        for (args.keys()) |key| if (!properties.object.contains(key)) return null;
        const required = get(s, "required");
        if (required == .array) for (required.array.items) |key| {
            if (key != .string or !args.contains(key.string)) return null;
        };
    }
    if (tool == .grep) {
        const pattern = get(args, "pattern");
        if (pattern == .string) {
            var text = pattern.string;
            for ([_][]const u8{ "[[:<:]]", "[[:>:]]" }) |marker| {
                if (std.mem.find(u8, text, marker) != null) {
                    text = try std.mem.replaceOwned(u8, arena, text, marker, "\\b");
                }
            }
            if (text.ptr != pattern.string.ptr) try args.put(arena, "pattern", .{ .string = text });
        }
    }
    if (structured and tool == .read) {
        for ([_][]const u8{ "symbol", "symbols", "kinds", "body", "outline", "region" }) |key| {
            if (truth(get(args, key))) {
                try args.put(arena, "json", .{ .bool = true });
                // Definition reads use json=true with structured=false transport (bare JSON).
                return .{ .object = args, .structured = false };
            }
        }
        var raw: Object = .empty;
        for ([_][]const u8{ "path", "offset", "limit" }) |key| {
            if (args.get(key)) |item| try raw.put(arena, key, item);
        }
        try raw.put(arena, "raw", .{ .bool = true });
        return .{ .object = raw, .structured = true };
    }
    if (structured and tool == .grep) {
        const expand: Value = args.get("expand") orelse .{ .bool = true };
        const disabled = expand == .string and
            std.meta.stringToEnum(Expansion, expand.string) != null;
        if (truth(get(args, "body")) and truth(expand) and !disabled) {
            try args.put(arena, "json", .{ .bool = true });
        } else {
            try args.put(arena, "expand", .{ .string = "none" });
            try args.put(arena, "list", .{ .bool = true });
        }
        if (!args.contains("limit")) try args.put(arena, "limit", .{ .integer = GREP_LIMIT });
    }
    return .{ .object = args, .structured = structured };
}

const EncodeError = Allocator.Error || std.Io.Writer.Error || error{SizeLimit};

/// Literal tables have bounded depth. Account for repeated references to large scalar locals
/// before encoding them; speculative payloads must not grow without a bound.
fn write_canonical(
    arena: Allocator,
    writer: *std.Io.Writer,
    item: Value,
    bytes_left: *u32,
) EncodeError!void {
    const size = switch (item) {
        .string => |s| s.len + 3,
        else => 24,
    };
    if (size > bytes_left.*) return error.SizeLimit;
    bytes_left.* -= @intCast(size);
    switch (item) {
        .object => |object| {
            try writer.writeByte('{');
            var small: [8][]const u8 = undefined;
            const keys = if (object.count() <= small.len)
                small[0..object.count()]
            else
                try arena.alloc([]const u8, object.count());
            @memcpy(keys, object.keys());
            radix_order(keys, 0);
            for (keys, 0..) |key, index| {
                if (key.len > bytes_left.*) return error.SizeLimit;
                bytes_left.* -= @intCast(key.len);
                if (index != 0) try writer.writeByte(',');
                try codec.write_string(writer, key);
                try writer.writeByte(':');
                try write_canonical(arena, writer, object.get(key).?, bytes_left);
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |element, index| {
                if (index != 0) try writer.writeByte(',');
                try write_canonical(arena, writer, element, bytes_left);
            }
            try writer.writeByte(']');
        },
        .string => |s| try codec.write_string(writer, s),
        .integer => |n| try writer.print("{d}", .{n}),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .null => try writer.writeAll("null"),
        else => unreachable,
    }
}

/// Lexicographic binary radix sort. A key's end sorts before all byte values. Only the
/// smaller partition recurses, so stack depth is at most log2(NODES_MAX).
fn radix_order(input: [][]const u8, first_bit: u32) void {
    var keys = input;
    var bit = first_bit;
    while (keys.len > 8) : (bit += 1) {
        var left: usize = 0;
        var right = keys.len;
        while (left < right) {
            if (key_bit(keys[left], bit)) {
                right -= 1;
                std.mem.swap([]const u8, &keys[left], &keys[right]);
            } else left += 1;
        }
        if (left <= keys.len - left) {
            radix_order(keys[0..left], bit + 1);
            keys = keys[left..];
        } else {
            radix_order(keys[left..], bit + 1);
            keys = keys[0..left];
        }
    }
    std.mem.sortUnstable([]const u8, keys, @divFloor(bit, 9), key_less);
}

fn key_bit(key: []const u8, bit: u32) bool {
    const index = @divFloor(bit, 9);
    const shift: u4 = @intCast(8 - (bit % 9));
    const unit: u9 = if (index < key.len) @as(u9, key[index]) + 1 else 0;
    return (unit >> shift) & 1 == 1;
}

fn key_less(prefix: u32, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left[@min(left.len, prefix)..], right[@min(right.len, prefix)..]);
}
