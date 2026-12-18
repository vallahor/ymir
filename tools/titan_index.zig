//! Generates the flat Levi and Titan API index and the Titan component registry from the Zig
//! sources, so an agent finds a public symbol or a component without reading the code.
//! `zig build titan_index` writes `docs/titan/api-index.md` and
//! `docs/titan/component-registry.md`; `--check` fails when either file is stale, and
//! `zig build doc_check` runs that check.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

/// A source folder and the module name that its symbols get in the index.
pub const Root = struct { dir: []const u8, module: []const u8 };

const ROOTS = [_]Root{
    .{ .dir = "ui/ymui/levi", .module = "levi" },
    .{ .dir = "ui/ymui/titan", .module = "titan" },
};
/// The folders whose type functions are components in the registry.
const COMPONENT_DIRS = [_][]const u8{
    "ui/ymui/titan/controls",
    "ui/ymui/titan/overlays",
    "ui/ymui/titan/containers",
    "ui/ymui/titan/shell",
    "ui/ymui/titan/content",
};
const CATALOG_PATH = "ui/ymui/titan/controls/catalog.zig";
const RECIPE_PATH = "ui/ymui/titan/recipe.zig";
const API_INDEX_PATH = "docs/titan/api-index.md";
const REGISTRY_PATH = "docs/titan/component-registry.md";

const FILES_MAX = 1024;
const SOURCE_BYTES_MAX = 4 * 1024 * 1024;
const OUTPUT_BYTES_MAX = 8 * 1024 * 1024;
const DEPTH_MAX = 8;
const SIGNATURE_BYTES_MAX = 160;
const SUMMARY_BYTES_MAX = 120;
const DOC_LINES_MAX = 64;
const HEADER_TOKENS_MAX = 64;

pub const Kind = enum {
    @"fn",
    @"struct",
    @"enum",
    @"union",
    @"opaque",
    error_set,
    module,
    alias,
    @"const",
    @"var",
};

/// One public declaration: its qualified name, where it is, and its one-line signature.
pub const Entry = struct {
    name: []const u8,
    kind: Kind,
    path: []const u8,
    line: u32,
    signature: []const u8,
    summary: []const u8,
};

/// A field of a container: `name: type = default` (each part may be empty).
pub const Field = struct { name: []const u8, type: []const u8, default: []const u8 };

/// A closed set (enum) of the control catalog.
pub const NamedSet = struct { name: []const u8, values: []const []const u8 };

/// One Titan control, read from its file in `ui/ymui/titan/controls/`.
pub const Component = struct {
    type_name: []const u8,
    name: []const u8,
    path: []const u8,
    line: u32,
    summary: []const u8,
    a11y_role: []const u8,
    part_set: []const u8,
    variant_set: []const u8,
    response: []const Field,
    options: []const Field,
    memory: []const Field,
    states: []const []const u8,
};

pub const Error = Allocator.Error || error{ DepthLimit, ParseFailed };

const Mode = enum { write, check };

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("titan_index: {t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var mode: Mode = .write;
    for (args[1..]) |arg| {
        mode = std.meta.stringToEnum(Mode, std.mem.trimStart(u8, arg, "-")) orelse
            return error.UnknownArgument;
    }
    const cwd = std.Io.Dir.cwd();

    var entries: std.ArrayList(Entry) = .empty;
    for (ROOTS) |root| {
        const paths = try list_zig_files(io, arena, root.dir);
        for (paths) |path| {
            const source = try read_source(io, arena, path);
            const module = try module_name(arena, root, path);
            try scan_file(arena, &entries, path, module, source);
        }
    }

    const catalog = try scan_catalog(arena, try read_source(io, arena, CATALOG_PATH));
    const states = try interaction_states(arena, try read_source(io, arena, RECIPE_PATH));
    var components: std.ArrayList(Component) = .empty;
    for (COMPONENT_DIRS) |dir| {
        for (try list_zig_files(io, arena, dir)) |path| {
            const base = std.fs.path.basename(path);
            if (std.mem.eql(u8, base, "root.zig") or std.mem.eql(u8, base, "catalog.zig")) continue;
            try scan_component(arena, &components, path, try read_source(io, arena, path));
        }
    }

    const index_text = try render_index(arena, entries.items);
    const registry_text = try render_registry(arena, components.items, catalog, states);

    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    var stale = false;
    const outputs = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = API_INDEX_PATH, .text = index_text },
        .{ .path = REGISTRY_PATH, .text = registry_text },
    };
    for (outputs) |output| switch (mode) {
        .write => try cwd.writeFile(io, .{ .sub_path = output.path, .data = output.text }),
        .check => {
            const limit: std.Io.Limit = .limited(OUTPUT_BYTES_MAX);
            const read_result = cwd.readFileAlloc(io, output.path, arena, limit);
            const current = read_result catch |err| switch (err) {
                error.FileNotFound => "",
                else => |rest| return rest,
            };
            if (!std.mem.eql(u8, current, output.text)) {
                try out.print("{s} is stale: run `zig build titan_index`\n", .{output.path});
                stale = true;
            }
        },
    };
    try out.print("titan_index: {d} api entries, {d} components ({t})\n", .{
        entries.items.len, components.items.len, mode,
    });
    try out.flush();
    return @intFromBool(stale);
}

/// The `.zig` files under `dir` (tests excluded), sorted, as repository paths with `/`.
fn list_zig_files(io: std.Io, arena: Allocator, dir_path: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walk = try dir.walk(arena);
    defer walk.deinit(io);
    var paths: std.ArrayList([]const u8) = .empty;
    for (0..FILES_MAX) |_| {
        const entry = try walk.next(io) orelse break;
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_test.zig")) continue;
        const path = try std.mem.concat(arena, u8, &.{ dir_path, "/", entry.path });
        for (path) |*c| {
            if (c.* == std.fs.path.sep) c.* = '/';
        }
        try paths.append(arena, path);
    } else return error.TooManyFiles;
    std.mem.sort([]const u8, paths.items, {}, less_than_text);
    return paths.items;
}

fn less_than_text(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn read_source(io: std.Io, arena: Allocator, path: []const u8) ![:0]const u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        arena,
        .limited(SOURCE_BYTES_MAX),
        .of(u8),
        0,
    );
}

/// `ui/ymui/titan/controls/button.zig` -> `titan.controls.button`; a `root.zig` names its folder.
pub fn module_name(arena: Allocator, root: Root, path: []const u8) Allocator.Error![]const u8 {
    std.debug.assert(std.mem.startsWith(u8, path, root.dir));
    var rest = path[root.dir.len..];
    rest = std.mem.trimStart(u8, rest, "/");
    rest = rest[0 .. rest.len - ".zig".len];
    if (std.mem.eql(u8, rest, "root")) return root.module;
    if (std.mem.endsWith(u8, rest, "/root")) rest = rest[0 .. rest.len - "/root".len];
    const name = try std.mem.concat(arena, u8, &.{ root.module, ".", rest });
    for (name) |*c| {
        if (c.* == '/') c.* = '.';
    }
    return name;
}

/// Adds every public declaration of `source` to `entries`, with the members of public
/// containers and of the containers that a public type function returns.
pub fn scan_file(
    arena: Allocator,
    entries: *std.ArrayList(Entry),
    path: []const u8,
    module: []const u8,
    source: [:0]const u8,
) Error!void {
    const tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) return error.ParseFailed;
    try scan_members(arena, entries, &tree, path, module, tree.rootDecls(), 0);
}

fn scan_members(
    arena: Allocator,
    entries: *std.ArrayList(Entry),
    tree: *const Ast,
    path: []const u8,
    prefix: []const u8,
    members: []const Ast.Node.Index,
    depth: u32,
) Error!void {
    if (depth >= DEPTH_MAX) return error.DepthLimit;
    for (members) |member| {
        if (tree.fullVarDecl(member)) |decl| {
            if (decl.visib_token == null) continue;
            const name = try std.mem.concat(arena, u8, &.{
                prefix, ".", tree.tokenSlice(decl.ast.mut_token + 1),
            });
            const init_node = decl.ast.init_node.unwrap();
            try entries.append(arena, .{
                .name = name,
                .kind = var_kind(tree, decl.ast.mut_token, init_node),
                .path = path,
                .line = line_of(tree, decl.ast.mut_token),
                .signature = try var_signature(arena, tree, member, decl.ast.mut_token, init_node),
                .summary = try doc_summary(arena, tree, tree.firstToken(member)),
            });
            const container_node = init_node orelse continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, container_node) orelse continue;
            try scan_members(arena, entries, tree, path, name, container.ast.members, depth + 1);
            continue;
        }
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, member) orelse continue;
        const visib = proto.visib_token orelse continue;
        const name_token = proto.name_token orelse continue;
        const name = try std.mem.concat(arena, u8, &.{ prefix, ".", tree.tokenSlice(name_token) });
        const last = if (proto.ast.return_type.unwrap()) |ret| tree.lastToken(ret) else name_token;
        try entries.append(arena, .{
            .name = name,
            .kind = .@"fn",
            .path = path,
            .line = line_of(tree, name_token),
            .signature = try collapse(
                arena,
                token_text(tree, visib + 1, last),
                SIGNATURE_BYTES_MAX,
            ),
            .summary = try doc_summary(arena, tree, tree.firstToken(member)),
        });
        if (tree.nodeTag(member) != .fn_decl) continue;
        const returned = returned_container(tree, member) orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, returned) orelse continue;
        try scan_members(arena, entries, tree, path, name, container.ast.members, depth + 1);
    }
}

fn var_kind(tree: *const Ast, mut_token: Ast.TokenIndex, init_node: ?Ast.Node.Index) Kind {
    const is_var = tree.tokenTag(mut_token) == .keyword_var;
    if (is_var) return .@"var";
    const node = init_node orelse return .@"const";
    var buffer: [2]Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, node)) |container| {
        return switch (tree.tokenTag(container.ast.main_token)) {
            .keyword_struct => .@"struct",
            .keyword_enum => .@"enum",
            .keyword_union => .@"union",
            .keyword_opaque => .@"opaque",
            else => .@"const",
        };
    }
    return switch (tree.nodeTag(node)) {
        .error_set_decl, .merge_error_sets => .error_set,
        .field_access, .identifier => .alias,
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const builtin = tree.tokenSlice(tree.nodeMainToken(node));
            return if (std.mem.eql(u8, builtin, "@import")) .module else .@"const";
        },
        else => .@"const",
    };
}

/// `const Name: T = value`; a container shows its header and its field names.
fn var_signature(
    arena: Allocator,
    tree: *const Ast,
    decl_node: Ast.Node.Index,
    mut_token: Ast.TokenIndex,
    init_node: ?Ast.Node.Index,
) Allocator.Error![]const u8 {
    if (init_node) |node| {
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node)) |container| {
            const head_end = header_end(tree, tree.firstToken(node));
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(arena, token_text(tree, mut_token, head_end));
            try text.appendSlice(arena, " {");
            var count: u32 = 0;
            for (container.ast.members) |member| {
                const field = tree.fullContainerField(member) orelse continue;
                try text.appendSlice(arena, if (count == 0) " " else ", ");
                try text.appendSlice(arena, tree.tokenSlice(field.ast.main_token));
                count += 1;
            }
            try text.appendSlice(arena, " }");
            return collapse(arena, text.items, SIGNATURE_BYTES_MAX);
        }
    }
    const text = token_text(tree, mut_token, tree.lastToken(decl_node));
    return collapse(arena, std.mem.trimEnd(u8, text, ";"), SIGNATURE_BYTES_MAX);
}

/// The last token of a container header: the token before its `{`.
fn header_end(tree: *const Ast, first: Ast.TokenIndex) Ast.TokenIndex {
    var token = first;
    for (0..HEADER_TOKENS_MAX) |_| {
        if (tree.tokenTag(token + 1) == .l_brace) return token;
        token += 1;
    }
    return first;
}

/// The node of `return struct { ... }` (or enum, union) in the body of a type function.
fn returned_container(tree: *const Ast, fn_decl: Ast.Node.Index) ?Ast.Node.Index {
    const body = tree.nodeData(fn_decl).node_and_node[1];
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, body) orelse return null;
    for (statements) |statement| {
        if (tree.nodeTag(statement) != .@"return") continue;
        const operand = tree.nodeData(statement).opt_node.unwrap() orelse continue;
        var container_buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&container_buffer, operand) != null) return operand;
    }
    return null;
}

fn line_of(tree: *const Ast, token: Ast.TokenIndex) u32 {
    return @intCast(tree.tokenLocation(0, token).line + 1);
}

fn token_text(tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) []const u8 {
    std.debug.assert(first <= last);
    const start = tree.tokenStart(first);
    const end = tree.tokenStart(last) + tree.tokenSlice(last).len;
    return tree.source[start..end];
}

/// The first line of the `///` comment above `first`, or "".
fn doc_summary(
    arena: Allocator,
    tree: *const Ast,
    first: Ast.TokenIndex,
) Allocator.Error![]const u8 {
    var token = first;
    for (0..DOC_LINES_MAX) |_| {
        if (token == 0) break;
        if (tree.tokenTag(token - 1) != .doc_comment) break;
        token -= 1;
    }
    if (token == first) return "";
    const text = std.mem.trim(u8, tree.tokenSlice(token)["///".len..], " \t");
    return collapse(arena, text, SUMMARY_BYTES_MAX);
}

/// One line: whitespace runs become one space, `( a, b, )` becomes `(a, b)`, and a text over
/// `limit` bytes ends in "...".
pub fn collapse(arena: Allocator, text: []const u8, limit: u32) Allocator.Error![]const u8 {
    std.debug.assert(limit > 3);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var pending_space = false;
    for (text) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            pending_space = out.items.len != 0;
            continue;
        }
        if (c == ')' or c == ']' or c == '}') {
            if (out.items.len != 0 and out.items[out.items.len - 1] == ',') out.items.len -= 1;
            if (c == ')' or c == ']') pending_space = false;
        }
        if (pending_space) {
            const last = out.items[out.items.len - 1];
            if (last != '(' and last != '[') out.appendAssumeCapacity(' ');
            pending_space = false;
        }
        out.appendAssumeCapacity(c);
    }
    if (out.items.len <= limit) return out.items;
    out.items.len = limit - 3;
    try out.appendSlice(arena, "...");
    return out.items;
}

/// The public enums of the control catalog: parts and variants of each control.
pub fn scan_catalog(arena: Allocator, source: [:0]const u8) Error![]const NamedSet {
    const tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) return error.ParseFailed;
    var sets: std.ArrayList(NamedSet) = .empty;
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (decl.visib_token == null) continue;
        const node = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse continue;
        if (tree.tokenTag(container.ast.main_token) != .keyword_enum) continue;
        const fields = try container_fields(arena, &tree, container.ast.members);
        const values = try arena.alloc([]const u8, fields.len);
        for (fields, values) |field, *value| value.* = field.name;
        const set_name = tree.tokenSlice(decl.ast.mut_token + 1);
        try sets.append(arena, .{ .name = set_name, .values = values });
    }
    return sets.items;
}

/// The fields of `InteractionState` in the recipe file: every state a control can show.
pub fn interaction_states(arena: Allocator, source: [:0]const u8) Error![]const Field {
    const tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) return error.ParseFailed;
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), "InteractionState")) continue;
        const node = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse continue;
        return container_fields(arena, &tree, container.ast.members);
    }
    return &.{};
}

fn container_fields(
    arena: Allocator,
    tree: *const Ast,
    members: []const Ast.Node.Index,
) Allocator.Error![]const Field {
    var fields: std.ArrayList(Field) = .empty;
    for (members) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        const name = tree.tokenSlice(field.ast.main_token);
        // `_padding` fills a bit-packed layout; it is not a field a caller sets.
        if (std.mem.startsWith(u8, name, "_")) continue;
        // A bare union or enum field (`none,`) has no type of its own.
        const type_node = if (field.ast.tuple_like) null else field.ast.type_expr.unwrap();
        const type_text = if (type_node) |node|
            try collapse(arena, tree.getNodeSource(node), SIGNATURE_BYTES_MAX)
        else
            "";
        const default_text = if (field.ast.value_expr.unwrap()) |node|
            try collapse(arena, tree.getNodeSource(node), SIGNATURE_BYTES_MAX)
        else
            "";
        try fields.append(arena, .{
            .name = name,
            .type = type_text,
            .default = default_text,
        });
    }
    return fields.items;
}

/// Adds each control of `source`: a public type function whose struct names `component_name`.
pub fn scan_component(
    arena: Allocator,
    components: *std.ArrayList(Component),
    path: []const u8,
    source: [:0]const u8,
) Error!void {
    const tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len != 0) return error.ParseFailed;
    for (tree.rootDecls()) |member| {
        if (tree.nodeTag(member) != .fn_decl) continue;
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, member) orelse continue;
        if (proto.visib_token == null) continue;
        const name_token = proto.name_token orelse continue;
        const returned = returned_container(&tree, member) orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, returned) orelse continue;
        const type_name = tree.tokenSlice(name_token);
        var component: Component = .{
            .type_name = type_name,
            .name = "",
            .path = path,
            .line = line_of(&tree, name_token),
            .summary = try file_summary(arena, &tree),
            .a11y_role = "",
            .part_set = try std.mem.concat(arena, u8, &.{ type_name, "Part" }),
            .variant_set = try std.mem.concat(arena, u8, &.{ type_name, "Variant" }),
            .response = &.{},
            .options = &.{},
            .memory = &.{},
            .states = try used_states(arena, &tree),
        };
        for (container.ast.members) |inner| {
            const decl = tree.fullVarDecl(inner) orelse continue;
            const node = decl.ast.init_node.unwrap() orelse continue;
            const decl_name = tree.tokenSlice(decl.ast.mut_token + 1);
            const field = std.meta.stringToEnum(ComponentDecl, decl_name) orelse continue;
            var inner_buffer: [2]Ast.Node.Index = undefined;
            const inner_container = tree.fullContainerDecl(&inner_buffer, node);
            const text = tree.getNodeSource(node);
            switch (field) {
                .component_name => component.name = std.mem.trim(u8, text, "\""),
                .a11y_role => component.a11y_role = std.mem.trimStart(u8, text, "."),
                .Part => component.part_set = last_segment(text),
                .Variant => component.variant_set = last_segment(text),
                .Response, .Options, .Memory => {
                    // An alias (`Response = EditorResponse`) names a container of the file.
                    const fields = if (inner_container) |c|
                        try container_fields(arena, &tree, c.ast.members)
                    else
                        try root_container_fields(arena, &tree, text);
                    switch (field) {
                        .Response => component.response = fields,
                        .Options => component.options = fields,
                        .Memory => component.memory = fields,
                        else => unreachable,
                    }
                },
            }
        }
        if (component.name.len == 0) continue;
        try components.append(arena, component);
    }
}

const ComponentDecl = enum { component_name, a11y_role, Part, Variant, Response, Options, Memory };
/// The fields of the file-scope container `name`; empty when the file has none of that name.
fn root_container_fields(
    arena: Allocator,
    tree: *const Ast,
    name: []const u8,
) Allocator.Error![]const Field {
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        const node = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse return &.{};
        return container_fields(arena, tree, container.ast.members);
    }
    return &.{};
}

fn last_segment(text: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, text, '.') orelse return text;
    return text[dot + 1 ..];
}

/// The leading `//!` lines of a file, joined on one line.
fn file_summary(arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..DOC_LINES_MAX) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (token >= tree.tokens.len) break;
        if (tree.tokenTag(token) != .container_doc_comment) break;
        try text.append(arena, ' ');
        try text.appendSlice(arena, tree.tokenSlice(token)["//!".len..]);
    }
    return collapse(arena, std.mem.trim(u8, text.items, " \t"), SUMMARY_BYTES_MAX * 4);
}

/// The fields set in each `InteractionState = .{ ... }` literal of a control, in first-use order.
fn used_states(arena: Allocator, tree: *const Ast) Allocator.Error![]const []const u8 {
    var states: std.ArrayList([]const u8) = .empty;
    const count: u32 = @intCast(tree.tokens.len);
    var token: u32 = 0;
    while (token + 3 < count) : (token += 1) {
        if (tree.tokenTag(token) != .identifier) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token), "InteractionState")) continue;
        if (tree.tokenTag(token + 1) != .equal) continue;
        if (tree.tokenTag(token + 2) != .period) continue;
        if (tree.tokenTag(token + 3) != .l_brace) continue;
        var depth: u32 = 1;
        var at = token + 4;
        while (at + 2 < count and depth != 0) : (at += 1) {
            switch (tree.tokenTag(at)) {
                .l_brace, .l_paren, .l_bracket => depth += 1,
                .r_brace, .r_paren, .r_bracket => depth -= 1,
                .period => if (depth == 1 and tree.tokenTag(at + 1) == .identifier and
                    tree.tokenTag(at + 2) == .equal)
                {
                    const name = tree.tokenSlice(at + 1);
                    const seen = for (states.items) |state| {
                        if (std.mem.eql(u8, state, name)) break true;
                    } else false;
                    if (!seen) try states.append(arena, name);
                },
                else => {},
            }
        }
        token = at;
    }
    return states.items;
}

const INDEX_HEADER =
    \\# Levi and Titan API index
    \\
    \\Generated by `zig build titan_index` (`tools/titan_index.zig`) from the public declarations
    \\under `ui/ymui/levi/` and `ui/ymui/titan/`. Do not edit it by hand: change the source and run
    \\`zig build titan_index`; `zig build doc_check` fails when this file is stale.
    \\
    \\Each line is `qualified.name | kind | file:line | signature | first doc line`. Members of a
    \\public container, and of the struct that a public type function returns, follow their
    \\parent. Search a name with `grep -n` and open the file at the line.
    \\
;

const REGISTRY_HEADER =
    \\# Titan component registry
    \\
    \\Generated by `zig build titan_index` (`tools/titan_index.zig`) from
    \\`ui/ymui/titan/controls/`, `overlays/`, `containers/`, `shell/` and
    \\`content/`, with the part and
    \\variant sets of `controls/catalog.zig`. Do not edit it by hand: change the control and run
    \\`zig build titan_index`; `zig build doc_check` fails when this file is stale.
    \\
    \\A control is a type function of the design-system spec. Reach it through a design system,
    \\for example `titan.ui.Button` or `titan.With(MyDs).Button`, and call
    \\`show(cx, @src(), options)`. The guide is `docs/titan/components.md`.
    \\
;

pub fn render_index(arena: Allocator, entries: []const Entry) Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    write_index(w, entries) catch return error.OutOfMemory;
    return text.written();
}

fn write_index(w: *std.Io.Writer, entries: []const Entry) std.Io.Writer.Error!void {
    try w.writeAll(INDEX_HEADER);
    try w.print("\n{d} entries.\n", .{entries.len});
    for (ROOTS) |root| {
        var count: u32 = 0;
        for (entries) |entry| {
            if (std.mem.startsWith(u8, entry.path, root.dir)) count += 1;
        }
        try w.print("\n## {s} ({d})\n\n```text\n", .{ root.module, count });
        for (entries) |entry| {
            if (!std.mem.startsWith(u8, entry.path, root.dir)) continue;
            try w.print("{s} | {t} | {s}:{d} | {s}", .{
                entry.name, entry.kind, entry.path, entry.line, entry.signature,
            });
            if (entry.summary.len != 0) try w.print(" | {s}", .{entry.summary});
            try w.writeByte('\n');
        }
        try w.writeAll("```\n");
    }
}

pub fn render_registry(
    arena: Allocator,
    components: []const Component,
    catalog: []const NamedSet,
    states: []const Field,
) Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    write_registry(&text.writer, components, catalog, states) catch return error.OutOfMemory;
    return text.written();
}

fn write_registry(
    w: *std.Io.Writer,
    components: []const Component,
    catalog: []const NamedSet,
    states: []const Field,
) std.Io.Writer.Error!void {
    try w.writeAll(REGISTRY_HEADER);
    try w.print("\n{d} components.\n\n## Interaction states\n\n", .{components.len});
    try w.writeAll("Every control resolves its recipe with `recipe.InteractionState`:\n\n");
    for (states) |state| try w.print("- `{s}`: `{s}`\n", .{ state.name, state.type });
    for (components) |component| {
        try w.print("\n## {s}\n\n", .{component.name});
        if (component.summary.len != 0) try w.print("{s}\n\n", .{component.summary});
        try w.print("- Type: `{s}(Spec)` at `{s}:{d}`\n", .{
            component.type_name, component.path, component.line,
        });
        try w.print("- Call: `try Ds.{s}.show(cx, @src(), .{{", .{component.type_name});
        var required: u32 = 0;
        for (component.options) |option| {
            if (option.default.len != 0) continue;
            try w.print("{s} .{s} = ...", .{ if (required == 0) "" else ",", option.name });
            required += 1;
        }
        try w.writeAll(if (required == 0) "})`\n" else " })`\n");
        try w.print("- Accessible role: `{s}`\n", .{component.a11y_role});
        try write_set(w, "Variants", component.variant_set, catalog);
        try write_set(w, "Parts", component.part_set, catalog);
        try w.writeAll("- States:");
        for (component.states, 0..) |state, i| {
            try w.print("{s} `{s}`", .{ if (i == 0) "" else ",", state });
        }
        try w.writeAll("\n- Response:");
        for (component.response, 0..) |field, i| {
            try w.print("{s} `{s}", .{ if (i == 0) "" else ",", field.name });
            if (field.type.len != 0) try w.print(": {s}", .{field.type});
            try w.writeByte('`');
        }
        try w.writeByte('\n');
        if (component.memory.len != 0) {
            try w.writeAll("- Keyed memory:");
            for (component.memory, 0..) |field, i| {
                try w.print("{s} `{s}: {s} = {s}`", .{
                    if (i == 0) "" else ",", field.name, field.type, field.default,
                });
            }
            try w.writeByte('\n');
        }
        try w.writeAll("\n| Option | Type | Default |\n|---|---|---|\n");
        for (component.options) |option| {
            const default_text = if (option.default.len == 0) "required" else option.default;
            try w.print("| `{s}` | `{s}` | `{s}` |\n", .{ option.name, option.type, default_text });
        }
    }
}

fn write_set(
    w: *std.Io.Writer,
    label: []const u8,
    set_name: []const u8,
    catalog: []const NamedSet,
) std.Io.Writer.Error!void {
    try w.print("- {s} (`catalog.{s}`):", .{ label, set_name });
    const set = for (catalog) |item| {
        if (std.mem.eql(u8, item.name, set_name)) break item;
    } else {
        try w.writeAll(" set by the design system\n");
        return;
    };
    for (set.values, 0..) |value, i| try w.print("{s} `{s}`", .{ if (i == 0) "" else ",", value });
    try w.writeByte('\n');
}

const testing = std.testing;

test "titan_index: public declarations, members and type function structs are indexed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\/// A box.
        \\pub const Box = struct {
        \\    width: u32 = 0,
        \\    /// Grows the box.
        \\    pub fn grow(
        \\        box: *Box,
        \\        by: u32,
        \\    ) void {
        \\        box.width += by;
        \\    }
        \\    fn hidden() void {}
        \\};
        \\const private = 1;
        \\pub const Mode = enum(u8) { a, b };
        \\pub const Alias = Box;
        \\pub fn Wrap(comptime T: type) type {
        \\    return struct {
        \\        pub const Inner = T;
        \\    };
        \\}
        \\
    ;
    var entries: std.ArrayList(Entry) = .empty;
    try scan_file(arena, &entries, "ui/x.zig", "x", source);
    const names = [_][]const u8{
        "x.Box", "x.Box.grow", "x.Mode", "x.Alias", "x.Wrap", "x.Wrap.Inner",
    };
    try testing.expectEqual(names.len, entries.items.len);
    for (names, entries.items) |name, entry| try testing.expectEqualStrings(name, entry.name);
    try testing.expectEqual(Kind.@"struct", entries.items[0].kind);
    try testing.expectEqualStrings("const Box = struct { width }", entries.items[0].signature);
    try testing.expectEqualStrings("A box.", entries.items[0].summary);
    try testing.expectEqualStrings("fn grow(box: *Box, by: u32) void", entries.items[1].signature);
    try testing.expectEqual(@as(u32, 5), entries.items[1].line);
    try testing.expectEqualStrings("Grows the box.", entries.items[1].summary);
    try testing.expectEqualStrings("const Mode = enum(u8) { a, b }", entries.items[2].signature);
    try testing.expectEqual(Kind.alias, entries.items[3].kind);
    try testing.expectEqual(Kind.@"fn", entries.items[4].kind);
}

test "titan_index: nesting past the depth limit is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    for (0..DEPTH_MAX + 1) |_| try source.appendSlice(arena, "pub const A = struct {\n");
    for (0..DEPTH_MAX + 1) |_| try source.appendSlice(arena, "};\n");
    const text = try arena.dupeSentinel(u8, source.items, 0);
    var entries: std.ArrayList(Entry) = .empty;
    try testing.expectError(error.DepthLimit, scan_file(arena, &entries, "ui/x.zig", "x", text));
}

test "titan_index: module names follow folders and root files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = ROOTS[1];
    try testing.expectEqualStrings("titan", try module_name(arena, root, "ui/ymui/titan/root.zig"));
    try testing.expectEqualStrings(
        "titan.controls",
        try module_name(arena, root, "ui/ymui/titan/controls/root.zig"),
    );
    try testing.expectEqualStrings(
        "titan.controls.button",
        try module_name(arena, root, "ui/ymui/titan/controls/button.zig"),
    );
}

test "titan_index: a control gives its name, role, sets, options and states" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\//! Chip: a small label.
        \\pub const ChipResponse = union(enum) { none, pressed: Id };
        \\pub fn Chip(comptime Spec: type) type {
        \\    return struct {
        \\        pub const Part = catalog.ChipPart;
        \\        pub const Variant = Spec.ChipVariant;
        \\        pub const a11y_role: Semantic = .status;
        \\        pub const component_name = "chip";
        \\        pub const Response = ChipResponse;
        \\        pub const Options = struct { label: []const u8, disabled: bool = false };
        \\        pub fn show(cx: *Cx) void {
        \\            const s: recipe.InteractionState = .{ .hovered = f(.{ .x = 1 }),
        \\                .disabled = true };
        \\            _ = s;
        \\        }
        \\    };
        \\}
        \\
    ;
    var components: std.ArrayList(Component) = .empty;
    try scan_component(arena, &components, "ui/chip.zig", source);
    try testing.expectEqual(@as(usize, 1), components.items.len);
    const chip = components.items[0];
    try testing.expectEqualStrings("chip", chip.name);
    try testing.expectEqualStrings("status", chip.a11y_role);
    try testing.expectEqualStrings("ChipPart", chip.part_set);
    try testing.expectEqualStrings("ChipVariant", chip.variant_set);
    try testing.expectEqualStrings("Chip: a small label.", chip.summary);
    try testing.expectEqual(@as(usize, 2), chip.states.len);
    try testing.expectEqualStrings("hovered", chip.states[0]);
    try testing.expectEqualStrings("disabled", chip.states[1]);
    try testing.expectEqual(@as(usize, 2), chip.options.len);
    try testing.expectEqualStrings("", chip.options[0].default);
    try testing.expectEqualStrings("false", chip.options[1].default);
    try testing.expectEqualStrings("Id", chip.response[1].type);

    const catalog_source = "pub const ChipPart = enum(u8) { root, label };\n";
    const catalog = try scan_catalog(arena, catalog_source);
    const text = try render_registry(arena, components.items, catalog, &.{});
    const parts_line = "- Parts (`catalog.ChipPart`): `root`, `label`\n";
    try testing.expect(std.mem.find(u8, text, parts_line) != null);
    const variants_line = "- Variants (`catalog.ChipVariant`): set by";
    try testing.expect(std.mem.find(u8, text, variants_line) != null);
    try testing.expect(std.mem.find(u8, text, "show(cx, @src(), .{ .label = ... })") != null);
    try testing.expect(std.mem.find(u8, text, "| `label` | `[]const u8` | `required` |") != null);
}

test "titan_index: collapse joins lines and cuts long text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const multi_line = "fn f(\n    a: u8,\n    b: u8,\n) void";
    try testing.expectEqualStrings("fn f(a: u8, b: u8) void", try collapse(arena, multi_line, 80));
    try testing.expectEqualStrings("abcd...", try collapse(arena, "abcdefghij", 7));
}
