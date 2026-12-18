//! Open requests list for the active project: a simple kit list (`SectionHeader`, `ListRow`,
//! `Badge`) backed by `x-ymir/backlog/list`.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const wire = ymir_client.wire;

pub const ITEMS_MAX: usize = 100;
pub const TEXT_HEADER = "Open requests";
pub const TEXT_EMPTY = "No open requests";

pub const DrawError = titan.context.Error || Allocator.Error;

pub const Entry = struct {
    id: i64,
    kind: wire.BacklogKind,
    state: wire.BacklogState,
    text: []u8,
    run: []u8,

    fn deinit(entry: *Entry, gpa: Allocator) void {
        gpa.free(entry.text);
        gpa.free(entry.run);
        entry.* = undefined;
    }
};

pub const RequestsView = struct {
    cwd: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(view: *RequestsView, gpa: Allocator) void {
        view.clear(gpa);
        view.items.deinit(gpa);
        view.cwd.deinit(gpa);
        view.* = undefined;
    }

    pub fn clear(view: *RequestsView, gpa: Allocator) void {
        for (view.items.items) |*entry| entry.deinit(gpa);
        view.items.clearRetainingCapacity();
    }

    /// Switches the active project folder; clears cached items when the project changes.
    pub fn set_project(view: *RequestsView, gpa: Allocator, cwd: []const u8) Allocator.Error!void {
        if (std.mem.eql(u8, view.cwd.items, cwd)) return;
        view.cwd.clearRetainingCapacity();
        try view.cwd.appendSlice(gpa, cwd);
        view.clear(gpa);
    }

    /// Replaces the cached list with open/queued/in_lane request items from `result`.
    pub fn apply_wire(
        view: *RequestsView,
        gpa: Allocator,
        cwd: []const u8,
        result: wire.XBacklogListResult,
    ) Allocator.Error!void {
        view.cwd.clearRetainingCapacity();
        try view.cwd.appendSlice(gpa, cwd);
        view.clear(gpa);
        for (result.items) |item| {
            if (view.items.items.len >= ITEMS_MAX) break;
            if (!is_open_request(item.kind, item.state)) continue;
            const text = try gpa.dupe(u8, item.text);
            errdefer gpa.free(text);
            const run = try gpa.dupe(u8, item.run);
            errdefer gpa.free(run);
            try view.items.append(gpa, .{
                .id = item.id,
                .kind = item.kind,
                .state = item.state,
                .text = text,
                .run = run,
            });
        }
    }
};

pub fn is_open_request(kind: wire.BacklogKind, state: wire.BacklogState) bool {
    const request_kind = switch (kind) {
        .request, .said, .constraint => true,
        .question, .task => false,
    };
    if (!request_kind) return false;
    return switch (state) {
        .open, .queued, .in_lane => true,
        .approved, .rejected, .done, .blocked, .dropped => false,
    };
}

pub fn state_label(state: wire.BacklogState) []const u8 {
    return switch (state) {
        .open => "open",
        .queued => "queued",
        .in_lane => "in lane",
        .approved => "approved",
        .rejected => "rejected",
        .done => "done",
        .blocked => "blocked",
        .dropped => "dropped",
    };
}

pub fn state_tone(state: wire.BacklogState) titan.badges.Tone {
    return switch (state) {
        .open => .accent,
        .queued => .neutral,
        .in_lane => .success,
        .approved => .success,
        .blocked => .warning,
        .rejected, .dropped => .danger,
        .done => .neutral,
    };
}

/// Draws the project's open requests list when non-empty. Uses tokens and kit components only.
pub fn draw(view: *const RequestsView, ctx: *Context) DrawError!void {
    if (view.items.items.len == 0) return;
    var outer = elements.open(ctx);
    const box = try outer.begin_free(ctx, div().flex_col().tag("requests_section")
        .w(.grow).px(.md).pt(.sm).pb(.md).gap(.xs));
    defer box.end(ctx);

    try kit.SectionHeader.new(TEXT_HEADER).tag("requests_header").show(ctx, @src());

    var list_tree = elements.open(ctx);
    const list_box = try list_tree.begin_free(ctx, div().flex_col().tag("requests_list")
        .w(.grow).gap(.xs));
    defer list_box.end(ctx);

    for (view.items.items) |entry| {
        var row_tree = elements.open(ctx);
        defer row_tree.close();
        const id_el = elements.fmt_text("#{d}", .{entry.id})
            .text_role(.small)
            .text_color(.muted)
            .whitespace_nowrap();
        const badge_el = kit.Badge.new(state_label(entry.state), state_tone(entry.state));
        const text_el = elements.text(entry.text)
            .text_role(.ui)
            .text_color(.text)
            .flex_1()
            .whitespace_nowrap();
        var row = kit.ListRow.new()
            .key(@bitCast(entry.id))
            .tag("request_row")
            .w(.grow)
            .px(.sm)
            .py(.xs)
            .gap(.sm)
            .items_center()
            .rounded(.inner)
            .bg(.raised)
            .child(id_el)
            .child(badge_el)
            .child(text_el);
        if (entry.run.len > 0) {
            row = row.child(elements.text(entry.run)
                .text_role(.small)
                .text_color(.muted)
                .whitespace_nowrap());
        }
        try row_tree.lower(ctx, row);
    }
}

test "requests_view: filters open request kinds and clears on project switch" {
    const gpa = std.testing.allocator;
    var view: RequestsView = .{};
    defer view.deinit(gpa);
    try view.apply_wire(gpa, "/proj-a", .{ .items = &.{
        .{ .id = 1, .kind = .request, .text = "Keep requests durable", .state = .open },
        .{ .id = 2, .kind = .request, .text = "Ship lane", .state = .in_lane, .run = "yw_1" },
        .{ .id = 3, .kind = .request, .text = "Already finished", .state = .done },
        .{ .id = 4, .kind = .task, .text = "Internal task", .state = .open },
    } });
    try std.testing.expectEqual(@as(usize, 2), view.items.items.len);
    try std.testing.expectEqual(@as(i64, 1), view.items.items[0].id);
    try std.testing.expectEqual(@as(i64, 2), view.items.items[1].id);
    try std.testing.expectEqualStrings("yw_1", view.items.items[1].run);

    // Same project keeps cache; switching project clears stale entries.
    try view.set_project(gpa, "/proj-a");
    try std.testing.expectEqual(@as(usize, 2), view.items.items.len);
    try view.set_project(gpa, "/proj-b");
    try std.testing.expectEqual(@as(usize, 0), view.items.items.len);
}

test "requests_view: draws kit rows for open requests and nothing when empty" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer = titan.testing.Testing.init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer renderer.deinit();

    var view: RequestsView = .{};
    defer view.deinit(gpa);

    const Host = struct {
        view: *const RequestsView,
        pub fn run(self: *@This(), c: *Context) DrawError!void {
            try @import("requests_view.zig").draw(self.view, c);
        }
    };
    var host: Host = .{ .view = &view };
    _ = try renderer.settle(ctx, &host);
    try std.testing.expectError(
        error.TagNotFound,
        titan.testing.Script.center_of(ctx, "requests_section"),
    );

    try view.apply_wire(gpa, "/proj-a", .{ .items = &.{
        .{ .id = 7, .kind = .request, .text = "Preserve verbatim text", .state = .open },
        .{ .id = 8, .kind = .constraint, .text = "No raw numbers", .state = .queued },
    } });
    _ = try renderer.settle(ctx, &host);
    _ = try titan.testing.Script.center_of(ctx, "requests_section");
    _ = try titan.testing.Script.center_of(ctx, "requests_header");
    _ = try titan.testing.Script.center_of(ctx, "requests_list");
    _ = try titan.testing.Script.center_of(ctx, "request_row");
    try std.testing.expect(std.mem.find(u8, renderer.recorded(), "Preserve verbatim text") != null);
}
