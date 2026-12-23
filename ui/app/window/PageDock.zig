//! The panels of one page: its dock tree with the floating windows, the panel that fills the
//! page, and the arrangement before the last change. Each page has its own.
const std = @import("std");
const dock = @import("../layouts/shell/dock.zig");
const state = @import("../state/state.zig");
const Value = std.json.Value;
const PageDock = @This();

/// Null until the page is on screen for the first time.
tree: ?dock.Tree = null,
/// What "Undo" puts back. It is not on disk.
undo: ?dock.Tree = null,
/// The active panel at the right side fills the page.
maxed: bool = false,

/// The dock of the page. A page that has none starts with `first`, and keeps it from then on.
pub fn arranged(page: *PageDock, first: *const dock.Tree) *dock.Tree {
    if (page.tree == null) page.tree = first.*;
    return &page.tree.?;
}

pub fn jsonStringify(
    page: *const PageDock,
    json: *std.json.Stringify,
) std.json.Stringify.Error!void {
    try json.beginObject();
    if (page.tree) |*tree| {
        try json.objectField("version");
        try json.write(state.DOCK_VERSION);
        try json.objectField("tree");
        try state.write_tree(json, tree);
    }
    try json.objectField("maxed");
    try json.write(page.maxed);
    try json.endObject();
}

pub fn jsonParseFromValue(
    _: std.mem.Allocator,
    source: Value,
    _: std.json.ParseOptions,
) std.json.ParseFromValueError!PageDock {
    if (source != .object) return error.UnexpectedToken;
    var page: PageDock = .{};
    if (source.object.get("maxed")) |maxed| {
        if (maxed != .bool) return error.UnexpectedToken;
        page.maxed = maxed.bool;
    }
    if (source.object.get("tree")) |tree| {
        const version = source.object.get("version") orelse return error.MissingField;
        if (version != .integer) return error.UnexpectedToken;
        if (version.integer < state.DOCK_VERSION_FIRST or version.integer > state.DOCK_VERSION)
            return error.InvalidEnumTag;
        page.tree = state.read_tree(tree, version.integer) orelse return error.UnexpectedToken;
    }
    return page;
}

pub fn change_for_test(page: *PageDock) void {
    page.tree = .default;
    page.maxed = !page.maxed;
}
