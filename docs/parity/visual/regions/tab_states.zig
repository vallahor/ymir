//! Companion to the single-session scene. Exercise the center strip, never the right-pane tabs.
const std = @import("std");
const client = @import("ymir_client").client;
const ymui = @import("ymui");
const link = @import("ymir_app").link;
const a = @import("inspect.zig");
const pixels = @import("tab_pixels.zig");

// The first host event after the frozen scene's snapshot_seq 12. A running worker belongs to
// scene, not to a second project. Do not create a tab, select a view or install a session by hand.
const WORKER = "yw_tab_review";
const TITLE = "Unnamed worker";
const OWN = "Runs on its own";
const TIP_DELAY_MS = 500;
const RUNNING =
    \\{"jsonrpc":"2.0","method":"event","params":{"session":"scene","seq":13,"type":"worker.updated","data":{"session":"yw_tab_review","state":"running"}}}
;

fn tab(ctx: *const a.Context, tag: []const u8) ?a.Rect {
    const strip = a.bounds(ctx, "center_tabs") orelse return null;
    const box = a.bounds(ctx, tag) orelse return null;
    if (box.width <= 0 or box.height <= 0 or !strip.contains(box.center())) return null;
    return box;
}

fn hot(ctx: *const a.Context, tag: []const u8) bool {
    const box = tab(ctx, tag) orelse return false;
    return ctx.hovered(.{
        .id = ctx.find_tag(tag).?,
        .box = box,
        .clip = a.bounds(ctx, "center_tabs"),
    });
}

// Exclude the strip: the worker's title is also drawn on its tab.
fn body_label(ctx: *const a.Context, label: []const u8) ?a.Rect {
    const center = a.bounds(ctx, "center_card") orelse return null;
    const strip = a.bounds(ctx, "center_tabs") orelse return null;
    for (ctx.commands.items) |c| {
        if (c.kind == .text and center.contains(c.box.center()) and
            !strip.contains(c.box.center()) and
            std.mem.eql(u8, label, ctx.event_text(c.kind.text.text))) return c.box;
    }
    return null;
}

fn drawn(ctx: *const a.Context, phrase: []const u8) bool {
    for (ctx.commands.items) |c| {
        if (c.kind == .text and std.mem.find(u8, ctx.event_text(c.kind.text.text), phrase) != null)
            return true;
    }
    return false;
}

fn main_open(app: *const a.App, ctx: *const a.Context) bool {
    return std.mem.eql(u8, app.current() orelse "", "scene") and
        body_label(ctx, "Let me read it.") != null;
}

// Keep the tab paint checks independent of missing worker-bar content.
fn selected(app: *const a.App) bool {
    const index = app.active_worker_tab() orelse return false;
    return std.mem.eql(u8, app.worker_tab_id(index), WORKER);
}

fn check_worker_bar(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context, open: bool) !void {
    const title = body_label(ctx, TITLE);
    const back = body_label(ctx, "Back to main");
    r.flag("tabs.worker-bar-back", open and back != null);
    r.flag("tabs.worker-bar-title", open and title != null);
    const absent = open and !drawn(ctx, OWN);
    r.flag("tabs.worker-tip-absent-before-hover", absent);

    // Hover the body title, never its namesake in the strip. A missing target cannot pass.
    var cold = false;
    if (open) {
        if (title) |box| {
            try d.script.push(.{ .motion = .{ .position = box.center() } });
            _ = try ymui.renderer.run_frame(ctx, d, app);
            cold = !drawn(ctx, OWN);
            d.clock_ms += TIP_DELAY_MS;
            _ = try ymui.renderer.run_frame(ctx, d, app);
        }
    }
    r.flag("tabs.worker-tip-delayed", absent and cold);
    r.flag("tabs.worker-title-hover-tip", absent and cold and drawn(ctx, OWN ++ " · Running"));
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    // Also close a partial launcher that did not satisfy the preceding menu assertions.
    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const event = (try client.decode_message(arena.allocator(), RUNNING)) orelse
        return error.BadWorkerEvent;
    const change = try link.apply(app, arena.allocator(), event);
    _ = try d.settle(ctx, app);
    r.flag("tabs.worker-event-applied", change == .applied);

    // A worker event populates the list. Only a user click opens its preview.
    const idle_before_open = tab(ctx, "worker_tab_0") == null;
    r.flag("tabs.event-keeps-preview-closed", change == .applied and idle_before_open);
    if (change == .applied and idle_before_open and tab(ctx, "center_plus") != null) {
        try d.script.click_tag(ctx, "center_plus");
        _ = try d.settle(ctx, app);
    }
    if (a.bounds(ctx, "worker_open_0") != null) {
        try d.script.click_tag(ctx, "worker_open_0");
        _ = try d.settle(ctx, app);
    }
    const preview = selected(app) and tab(ctx, "worker_tab_0") != null;
    r.flag("tabs.launcher-opens-worker-preview", preview and
        body_label(ctx, TITLE) != null and body_label(ctx, "Back to main") != null);
    if (preview and tab(ctx, "main_tab") != null) {
        try d.script.click_tag(ctx, "main_tab");
        _ = try d.settle(ctx, app);
    }
    const main = main_open(app, ctx) and !selected(app);
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.main.active",
        if (main) tab(ctx, "main_tab") else null,
        .active,
        true,
    );
    const paired = main and preview and change == .applied and tab(ctx, "main_tab") != null;
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.worker.idle",
        if (paired and !hot(ctx, "worker_tab_0")) tab(ctx, "worker_tab_0") else null,
        .idle,
        false,
    );

    if (tab(ctx, "worker_tab_0") != null) {
        try d.script.move_to(ctx, "worker_tab_0");
        _ = try d.settle(ctx, app);
    }
    const hovered = paired and
        main_open(app, ctx) and !selected(app) and hot(ctx, "worker_tab_0");
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.worker.hover",
        if (hovered) tab(ctx, "worker_tab_0") else null,
        .hover,
        false,
    );
    if (hovered) {
        try d.script.click_tag(ctx, "worker_tab_0");
        _ = try d.settle(ctx, app);
    }
    const switched = hovered and selected(app) and !main_open(app, ctx);
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.worker.active",
        if (switched) tab(ctx, "worker_tab_0") else null,
        .active,
        false,
    );
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.main.idle",
        if (switched and !hot(ctx, "main_tab")) tab(ctx, "main_tab") else null,
        .idle,
        true,
    );

    try check_worker_bar(r, d, app, ctx, switched);
    if (tab(ctx, "main_tab") != null) {
        try d.script.move_to(ctx, "main_tab");
        _ = try d.settle(ctx, app);
    }
    const main_hover = switched and
        selected(app) and !main_open(app, ctx) and hot(ctx, "main_tab");
    try pixels.inspect(
        r,
        d,
        ctx,
        "tabs.main.hover",
        if (main_hover) tab(ctx, "main_tab") else null,
        .hover,
        true,
    );
    if (main_hover) {
        try d.script.click_tag(ctx, "main_tab");
        _ = try d.settle(ctx, app);
    }
    r.flag(
        "tabs.click-returns-to-main",
        main_hover and main_open(app, ctx) and !selected(app),
    );
}
