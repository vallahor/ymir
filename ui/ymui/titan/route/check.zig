//! The compile-time rules of a route tree. Each message says what is wrong and what to write.
const std = @import("std");
const route = @import("route.zig");
const Node = route.Node;

pub const NODES_MAX = 128;
/// How many types deep the search for a page in `Services` goes.
const REACH_DEPTH_MAX = 4;

pub const Flat = struct { node: Node, parent: ?u16 };

/// The declarations that a page file can make public.
const Declaration = enum {
    Params,
    Data,
    Depends,
    Event,
    Saved,
    needs,
    saved,
    saved_version,
    draw,
    load,
    depends,
    loading,
    failed,
    receive,
    pinned,
    deinit,
    save,
    restore,
};

/// The nodes of the tree in one list; a parent is always before its children.
pub fn flatten(comptime root: Node) []const Flat {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (root.kind != .layout) @compileError("The root of the route tree must be a layout. " ++
            "Write: .layout(.window, @import(\"window.zig\"), .{}, &.{ ... })");
        if (has_params(root.File)) @compileError("The root layout " ++ @typeName(root.File) ++
            " has Params, but nothing above it can give them. Move them to a node below it.");
        var list: []const Flat = &.{.{ .node = root, .parent = null }};
        var at: usize = 0;
        while (at < list.len) : (at += 1) {
            for (list[at].node.children) |child| {
                for (list) |other| check_pair(other.node, child);
                if (child.kind == .overlay and at != 0)
                    @compileError("The overlay `." ++ @tagName(child.name) ++ "` is below `." ++
                        @tagName(list[at].node.name) ++ "`. Move its line to the root layout.");
                list = list ++ &[_]Flat{.{ .node = child, .parent = at }};
                if (list.len > NODES_MAX)
                    @compileError("The route tree has more than NODES_MAX nodes.");
            }
        }
        for (list) |entry| {
            if (entry.node.kind == .page) break;
        } else @compileError("The route tree has no page. " ++
            "Write in a layout: .page(.home, @import(\"home.zig\"), .{}),");
        return list;
    }
}

fn check_pair(comptime other: Node, comptime child: Node) void {
    if (std.mem.eql(u8, @tagName(other.name), @tagName(child.name)))
        @compileError("Two routes have the name `." ++ @tagName(child.name) ++ "`: " ++
            @typeName(other.File) ++ " and " ++ @typeName(child.File) ++ ". A name is the " ++
            "identity of a route. Rename one of them in the route tree.");
    if (other.File == child.File)
        @compileError("The file " ++ @typeName(child.File) ++ " is two routes, `." ++
            @tagName(other.name) ++ "` and `." ++ @tagName(child.name) ++ "`. One file is one " ++
            "route. Use one route with a parameter, or move the shared part to a component.");
}

pub fn has_params(comptime File: type) bool {
    if (!@hasDecl(File, "Params")) return false;
    if (@TypeOf(File.Params) != type or @typeInfo(File.Params) != .@"struct")
        @compileError("Params of " ++ @typeName(File) ++ " is not a struct. Each parameter has " ++
            "a name. Write: pub const Params = struct { id: ... };");
    return @typeInfo(File.Params).@"struct".field_names.len != 0;
}

fn where_of(comptime node: Node) []const u8 {
    return "Route `." ++ @tagName(node.name) ++ "` (" ++ @typeName(node.File) ++ "): ";
}

/// The store calls it before it makes a type from the names in `saved`.
pub fn saved_fields(comptime node: Node) void {
    comptime {
        const File = node.File;
        const where = where_of(node);
        var fields: []const u8 = "";
        for (@typeInfo(File).@"struct".field_names) |name| fields = fields ++ " ." ++ name;
        const tuple = switch (@typeInfo(@TypeOf(File.saved))) {
            .@"struct" => |info| info.is_tuple,
            else => false,
        };
        if (!tuple) @compileError(where ++ "`saved` is not a list of fields. " ++
            "Write: pub const saved = .{ .name, ... }; The fields are:" ++ fields);
        for (File.saved) |field| {
            if (@TypeOf(field) != @EnumLiteral()) @compileError(where ++ "`saved` holds a value " ++
                "that is not the name of a field. Write each name with a dot. The fields are:" ++
                fields);
            if (!@hasField(File, @tagName(field))) @compileError(where ++ "`saved` names `." ++
                @tagName(field) ++ "`, which is not a field of the page. Correct the name in " ++
                "`pub const saved`. The fields are:" ++ fields);
        }
    }
}

/// A value that is safe as an identity, an input or a record: no pointer in it.
fn plain(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => true,
        .optional => |info| plain(info.child),
        .array => |info| plain(info.child),
        .@"struct" => |info| for (info.field_types) |F| {
            if (!plain(F)) break false;
        } else true,
        .@"union" => |info| info.tag_type != null and for (info.field_types) |F| {
            if (!plain(F)) break false;
        } else true,
        else => false,
    };
}

/// A float is not equal to itself when it is not a number, so it cannot be compared as an
/// identity or an input.
fn has_float(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .float => true,
        .optional => |info| has_float(info.child),
        .array => |info| has_float(info.child),
        .@"struct" => |info| for (info.field_types) |F| {
            if (has_float(F)) break true;
        } else false,
        .@"union" => |info| for (info.field_types) |F| {
            if (has_float(F)) break true;
        } else false,
        else => false,
    };
}

/// The path of the first pointer in a field, or null. A type with a `deinit` owns what it
/// points to.
fn pointer_path(comptime T: type, comptime path: []const u8) ?[]const u8 {
    if (is_owner(T)) return null;
    switch (@typeInfo(T)) {
        .pointer => return path,
        .optional => |info| return pointer_path(info.child, path),
        .array => |info| return pointer_path(info.child, path),
        .@"struct" => |info| for (info.field_names, info.field_types) |name, F| {
            if (pointer_path(F, path ++ "." ++ name)) |found| return found;
        },
        .@"union" => |info| for (info.field_names, info.field_types) |name, F| {
            if (pointer_path(F, path ++ "." ++ name)) |found| return found;
        },
        else => {},
    }
    return null;
}

fn is_owner(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "deinit"),
        else => false,
    };
}

/// A type with a `deinit` at any depth.
fn holds_owner(comptime T: type) bool {
    if (is_owner(T)) return true;
    return switch (@typeInfo(T)) {
        .optional => |info| holds_owner(info.child),
        .array => |info| holds_owner(info.child),
        .@"struct" => |info| for (info.field_types) |F| {
            if (holds_owner(F)) break true;
        } else false,
        .@"union" => |info| for (info.field_types) |F| {
            if (holds_owner(F)) break true;
        } else false,
        else => false,
    };
}

fn reaches(comptime T: type, comptime Target: type, comptime depth: u32) bool {
    if (T == Target) return true;
    if (depth == 0) return false;
    return switch (@typeInfo(T)) {
        .pointer => |info| reaches(info.child, Target, depth - 1),
        .optional => |info| reaches(info.child, Target, depth - 1),
        .array => |info| reaches(info.child, Target, depth - 1),
        .@"struct" => |info| for (info.field_types) |F| {
            if (reaches(F, Target, depth - 1)) break true;
        } else false,
        .@"union" => |info| for (info.field_types) |F| {
            if (reaches(F, Target, depth - 1)) break true;
        } else false,
        else => false,
    };
}

/// All the rules of one app. `Router.init` calls it, so an app that runs has passed it.
pub fn app(comptime App: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const flat = App.Store.flat;
        const Root = flat[0].node.File;
        for (flat) |entry| check_node(App, entry.node);
        if (!@hasDecl(Root, "failed")) @compileError("The root layout " ++ @typeName(Root) ++
            " has no `failed`, so an error could have no place to show. " ++
            "Write: pub fn failed(_: *@This(), cx: *Cx.Early, " ++
            "failure: app.Failure) Cx.Error!void { ... }");
        if (!@hasDecl(Root, "loading")) @compileError("The root layout " ++ @typeName(Root) ++
            " has no `loading`. " ++
            "Write: pub fn loading(_: *@This(), cx: *Cx.Early) Cx.Error!void { ... }");
        if (!@hasDecl(App.Services, "cancel")) @compileError("Services has no `cancel`. " ++
            "Write: pub fn cancel(services: *Services, ticket: route.Ticket) void { ... }");
        if (!@hasDecl(App.Ui, "open_scope") or !@hasDecl(App.Ui, "close_scope"))
            @compileError(@typeName(App.Ui) ++ " has no `open_scope` and `close_scope`. " ++
                "Use titan.Context, or give the drawing context both functions.");
    }
}

fn check_node(comptime App: type, comptime node: Node) void {
    const File = node.File;
    const id = App.Store.id_of(File);
    const where = where_of(node);
    const info = @typeInfo(File).@"struct";
    for (info.decl_names) |name| {
        if (!@hasField(Declaration, name)) @compileError(where ++ "`pub " ++ name ++
            "` is not a part of a page. If the name is a mistake, correct it. If other files " ++
            "use it, move it to a component; else remove `pub`. A page has: Params, Data, " ++
            "Depends, Event, Saved, needs, saved, saved_version, draw, load, depends, loading, " ++
            "failed, receive, pinned, deinit, save, restore.");
    }
    if (App.Key(id) != void and node.options.contexts < 2) @compileError(where ++
        "it has parameters and `.contexts` is less than 2. The old and the new page live " ++
        "together for one frame. Write: .{ .contexts = 2 } or more.");
    if (node.options.contexts == 0 or node.options.loaded == 0) @compileError(where ++
        "`.contexts` and `.loaded` must be 1 or more.");
    check_values(File, where);
    check_functions(App, File, where);
    check_needs(App, File, where);
    check_fields(File, where);
    if (!plain(App.Store.SavedOf(File))) @compileError(where ++ "`saved` names a field that " ++
        "holds a pointer or a list. Write a small type: pub const Saved = struct { ... }; " ++
        "pub fn save(page: *const @This()) Saved { ... } " ++
        "pub fn restore(page: *@This(), value: Saved) void { ... }");
    if (App.Store.keeps_saved(File) and node.options.saved < node.options.contexts)
        @compileError(where ++ "`.saved` is less than `.contexts`, so a restart would lose the " ++
            "state of a page that is in memory. Write a larger `.saved`.");
    if (reaches(App.Services, File, REACH_DEPTH_MAX)) @compileError("Services leads to the " ++
        "state of " ++ @typeName(File) ++ ". A service must not hold a page. Remove that " ++
        "field; send the page an Event or a parameter.");
}

/// Each function has one exact form, so the message can give the line to write.
fn check_functions(comptime App: type, comptime File: type, comptime where: []const u8) void {
    if (!@hasDecl(File, "draw")) @compileError(where ++ "no `draw`. " ++
        "Write: pub fn draw(page: *@This(), cx: *Cx) Cx.Error!void { ... }");
    const Cx = App.Cx(File);
    const Drawn = Cx.Error!void;
    const Saved = App.Store.SavedOf(File);
    const Data = App.Store.DataOf(File);
    const Depends = App.Store.DependsOf(File);
    check_function(File, where, "draw", &.{ *File, *Cx }, Drawn, "const Cx = app.Cx(@This()); " ++
        "pub fn draw(page: *@This(), cx: *Cx) Cx.Error!void { ... }");
    check_function(File, where, "loading", &.{ *File, *Cx.Early }, Drawn, "pub fn loading(" ++
        "page: *@This(), cx: *Cx.Early) Cx.Error!void { ... }");
    check_function(File, where, "failed", &.{ *File, *Cx.Early, App.Failure }, Drawn, "pub fn " ++
        "failed(page: *@This(), cx: *Cx.Early, failure: app.Failure) Cx.Error!void { ... }");
    check_function(File, where, "load", &.{Cx.Load}, route.LoadError!?Data, "pub fn load(" ++
        "l: Cx.Load) route.LoadError!?Data { ... }");
    check_function(File, where, "depends", &.{ *const File, Cx.Inputs }, Depends, "pub " ++
        "fn depends(page: *const @This(), in: Cx.Inputs) Depends { ... }");
    check_function(File, where, "receive", &.{ *File, Cx.Receive }, route.LoadError!void, "pub " ++
        "fn receive(page: *@This(), r: Cx.Receive) route.LoadError!void { ... }");
    check_function(File, where, "pinned", &.{*const File}, bool, "pub fn pinned(" ++
        "page: *const @This()) bool { ... }");
    check_function(File, where, "deinit", &.{ *File, Cx.Deinit }, void, "pub fn deinit(" ++
        "page: *@This(), d: Cx.Deinit) void { ... }");
    check_function(File, where, "save", &.{*const File}, Saved, "pub fn save(" ++
        "page: *const @This()) Saved { ... }");
    check_function(File, where, "restore", &.{ *File, Saved }, void, "pub fn restore(" ++
        "page: *@This(), value: Saved) void { ... }");
}

fn check_function(
    comptime File: type,
    comptime where: []const u8,
    comptime name: []const u8,
    comptime params: []const type,
    comptime Result: type,
    comptime line: []const u8,
) void {
    if (!@hasDecl(File, name)) return;
    const right = switch (@typeInfo(@TypeOf(@field(File, name)))) {
        .@"fn" => |info| info.return_type == Result and info.param_types.len == params.len and
            for (info.param_types, params) |Found, Param| {
                if (Found != Param) break false;
            } else true,
        else => false,
    };
    if (!right) @compileError(where ++ "wrong `" ++ name ++ "`. Write: " ++ line);
}

fn check_needs(comptime App: type, comptime File: type, comptime where: []const u8) void {
    if (!@hasDecl(File, "needs")) return;
    var above: []const u8 = "";
    const path = App.Store.chain(App.Store.id_of(File));
    for (path[0 .. path.len - 1]) |id| above = above ++ " " ++ @typeName(App.Store.file(id));
    if (above.len == 0) @compileError(where ++ "no layout is above the root. Remove `needs`.");
    const tuple = switch (@typeInfo(@TypeOf(File.needs))) {
        .@"struct" => |info| info.is_tuple,
        else => false,
    };
    if (!tuple) @compileError(where ++ "`needs` is not a list of layouts. " ++
        "Write: pub const needs = .{Layout}; The layouts above it are:" ++ above);
    for (File.needs) |Above| {
        if (@TypeOf(Above) != type) @compileError(where ++ "`needs` holds a value that is not " ++
            "the type of a layout. The layouts above it are:" ++ above);
        for (path[0 .. path.len - 1]) |id| {
            if (App.Store.file(id) == Above) break;
        } else @compileError(where ++ "`needs` names " ++ @typeName(Above) ++ ", which is not a " ++
            "layout above it. Remove it from `pub const needs`, or put shared data in a layout " ++
            "above both, or in services. The layouts above it are:" ++ above);
    }
}

fn check_values(comptime File: type, comptime where: []const u8) void {
    if (@hasDecl(File, "Params") and (!plain(File.Params) or has_float(File.Params)))
        @compileError(where ++ "Params is an identity, so it must hold plain values and no " ++
            "pointer, slice or float. Use a typed id or route.Text(N).");
    if (@hasDecl(File, "Data") != @hasDecl(File, "load")) @compileError(where ++
        "`Data` and `load` go together. Write: pub const Data = struct { ... }; " ++
        "pub fn load(l: Cx.Load) route.LoadError!?Data { ... }");
    if (@hasDecl(File, "Event") != @hasDecl(File, "receive")) @compileError(where ++
        "`Event` and `receive` go together. Write: pub const Event = union(enum) { ... }; " ++
        "pub fn receive(page: *@This(), r: Cx.Receive) route.LoadError!void { ... }");
    if (@hasDecl(File, "Event") and !plain(File.Event)) @compileError(where ++ "Event can wait " ++
        "for the end of a load, so it must hold no pointer or slice. Use an id or " ++
        "route.Text(N), and read a large value from services in `receive`.");
    const own = @hasDecl(File, "Saved");
    if (own != @hasDecl(File, "save") or own != @hasDecl(File, "restore")) @compileError(where ++
        "`Saved`, `save` and `restore` go together. Write: pub const Saved = struct { ... }; " ++
        "pub fn save(page: *const @This()) Saved { ... } " ++
        "pub fn restore(page: *@This(), value: Saved) void { ... }");
    if (@hasDecl(File, "Depends") != @hasDecl(File, "depends")) @compileError(where ++
        "`Depends` and `depends` go together. Write: pub const Depends = struct { ... }; " ++
        "pub fn depends(page: *const @This(), in: Cx.Inputs) Depends { ... }");
    if (@hasDecl(File, "Depends") and (!plain(File.Depends) or has_float(File.Depends)))
        @compileError(where ++ "Depends is compared by value, so it must hold no pointer, " ++
            "slice or float. Use an id, a revision or route.Text(N).");
}

fn check_fields(comptime File: type, comptime where: []const u8) void {
    const info = @typeInfo(File).@"struct";
    for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
        if (attr.defaultValue(F) == null) @compileError(where ++ "the field `" ++ name ++
            "` has no first value. A new page starts from its defaults. Write: " ++ name ++
            ": " ++ @typeName(F) ++ " = ...,");
        if (pointer_path(F, name)) |path| @compileError(where ++ "the field `" ++ path ++
            "` is a pointer. The page must own its state. Use a typed id, " ++
            "route.Text(N), or a list with a `deinit`.");
        if (holds_owner(F) and !@hasDecl(File, "deinit"))
            @compileError(where ++ "the field `" ++ name ++ "` must be released. Write: " ++
                "pub fn deinit(page: *@This(), d: Cx.Deinit) void { " ++
                (if (is_owner(F)) "page." ++ name ++ ".deinit(d.gpa);" else "...") ++ " }");
    }
    if (info.field_names.len != 0 and !@hasDecl(File, "saved") and !@hasDecl(File, "Saved"))
        @compileError(where ++ "it has state and does not say what returns after the " ++
            "page went out of memory or the app restarted. Write: " ++
            "pub const saved = .{ ." ++ info.field_names[0] ++ " }; " ++
            "or, if nothing returns: pub const saved = .{};");
}
