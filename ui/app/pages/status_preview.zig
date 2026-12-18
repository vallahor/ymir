//! The status preview page (L5): one StatusCard in the YmirDS Targino theme. The page owns its
//! compiled theme and keeps the last card response; it allocates nothing per frame.

const std = @import("std");
const titan = @import("titan");
const components = @import("../components/root.zig");

const Ymir = components.Ymir;
const StatusCard = components.StatusCard;

const StatusPreview = @This();

pub const Params = struct {
    title: []const u8 = "Host",
    status: []const u8 = "running",
    level: StatusCard.Level = .ok,
    env: titan.tokens.ThemeEnv = .{},
};

params: Params,
theme: Ymir.Theme = undefined,
loaded: bool = false,
last: StatusCard.Response = .idle,
retries: u32 = 0,
dismissed: bool = false,

pub fn init(params: Params) StatusPreview {
    return .{ .params = params };
}

/// Compiles the theme for `params.env`; call once before the first `render`.
pub fn load(page: *StatusPreview) Ymir.Theme.CompileError!void {
    const source = components.ymir_ds.targino_source();
    page.theme = try .compile(&source, page.params.env);
    page.loaded = true;
}

pub fn render(page: *StatusPreview, cx: *Ymir.Context) titan.parts.Error!void {
    std.debug.assert(page.loaded);
    const response = try StatusCard.show(cx, @src(), .{
        .title = page.params.title,
        .status = page.params.status,
        .level = page.params.level,
    });
    switch (response) {
        .idle => {},
        .watch_changed => {},
        .retried => |count| page.retries = count,
        .dismissed => page.dismissed = true,
    }
    if (response != .idle) page.last = response;
}

pub fn deinit(page: *StatusPreview) void {
    page.* = undefined;
}

const PreviewApp = struct {
    runtime: *titan.Runtime,
    page: *StatusPreview,

    pub fn run(app: *PreviewApp, ctx: *titan.Context) titan.parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ymir.context(&frame, &app.page.theme);
        try app.page.render(&cx);
        _ = app.runtime.end_frame();
    }
};

const Harness = titan.testing.TestHarness(PreviewApp);
const Query = titan.testing.Query;

test "status_preview: the toggle enables retry and the buttons report through the page" {
    const gpa = std.testing.allocator;
    var runtime: titan.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    var page: StatusPreview = .init(.{});
    defer page.deinit();
    try page.load();
    var app: PreviewApp = .{ .runtime = &runtime, .page = &page };
    var h: Harness = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    try h.expect(Query.by_role(.toggle, "Watch"), .{ .on = false }, null);
    try h.expect(Query.by_role(.button, "Retry"), .{ .disabled = true }, null);
    _ = try h.click(&app, Query.by_role(.toggle, "Watch"));
    _ = try h.settle(&app);
    try h.expect(Query.by_role(.toggle, "Watch"), .{ .on = true }, null);
    try h.expect(Query.by_role(.button, "Retry"), .{ .disabled = false }, null);
    try std.testing.expectEqual(StatusCard.Response{ .watch_changed = true }, page.last);

    _ = try h.click(&app, Query.by_role(.button, "Retry"));
    _ = try h.settle(&app);
    _ = try h.click(&app, Query.by_role(.button, "Retry"));
    _ = try h.settle(&app);
    try std.testing.expectEqual(2, page.retries);

    _ = try h.click(&app, Query.by_role(.button, "Dismiss"));
    _ = try h.settle(&app);
    try std.testing.expect(page.dismissed);
}

test "status_preview: steady frames allocate nothing and match a cold frame" {
    const gpa = std.testing.allocator;
    var page: StatusPreview = .init(.{ .level = .warn, .status = "late" });
    defer page.deinit();
    try page.load();

    // Cold: a new runtime and window, settled once.
    var cold_runtime: titan.Runtime = try .init(gpa, .{});
    defer cold_runtime.deinit(gpa);
    var cold_app: PreviewApp = .{ .runtime = &cold_runtime, .page = &page };
    var cold_h: Harness = try .init(gpa, .{});
    defer cold_h.deinit();
    _ = try cold_h.settle(&cold_app);
    const cold = try cold_h.frame(&cold_app);

    // Warm: many frames through an allocator that counts every allocation.
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();
    var runtime: titan.Runtime = try .init(counted, .{});
    defer runtime.deinit(counted);
    var app: PreviewApp = .{ .runtime = &runtime, .page = &page };
    var h: Harness = try .init(counted, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    for (0..4) |_| _ = try h.frame(&app);
    const allocations = failing.allocations;
    for (0..8) |_| _ = try h.frame(&app);
    const warm = try h.frame(&app);
    try std.testing.expectEqual(allocations, failing.allocations);

    var diagnostics: titan.testing.diagnostics.Diagnostics = .{};
    titan.testing.oracle.expect_equivalent(
        .{ .frame = &cold, .ctx = cold_h.ctx, .snapshot = &cold_h.snapshot },
        .{ .frame = &warm, .ctx = h.ctx, .snapshot = &h.snapshot },
        .{},
        &diagnostics,
    ) catch |err| {
        std.debug.print("{s}\n", .{diagnostics.message()});
        return err;
    };
}

test "status_preview: the pixel and cell environments render the card" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { unit: titan.tokens.Unit, metrics: titan.Metrics }{
        .{ .unit = .pixel, .metrics = .pixels(.{ .width = 800, .height = 600 }, 1) },
        .{ .unit = .cell, .metrics = .cells(80, 24) },
    };
    for (cases) |case| {
        var runtime: titan.Runtime = try .init(gpa, .{});
        defer runtime.deinit(gpa);
        var page: StatusPreview = .init(.{ .env = .{ .unit = case.unit } });
        defer page.deinit();
        try page.load();
        try std.testing.expectEqual(case.unit, page.theme.core.env.unit);
        var app: PreviewApp = .{ .runtime = &runtime, .page = &page };
        var h: Harness = try .init(gpa, .{ .metrics = case.metrics });
        defer h.deinit();
        _ = try h.settle(&app);
        try std.testing.expectEqual(1, h.snapshot.count(Query.by_role(.group, "Host")));
        try std.testing.expectEqual(1, h.snapshot.count(Query.by_role(.toggle, "Watch")));
        try std.testing.expectEqual(2, h.snapshot.count(Query.by_role(.button, "Retry")) +
            h.snapshot.count(Query.by_role(.button, "Dismiss")));
    }
}
