//! The renderer contract. A renderer is a type; the ui layer takes it as a comptime parameter
//! and `check` gives a compile error that names a missing declaration. No vtable in the frame
//! path.
//!
//! Required: `metrics`, `measure_text`, `begin_frame`, `end_frame`, `events`, `wait`,
//! `clipboard_set` and `title_set`. Optional: `support_*` bool constants (see `Support`).

const std = @import("std");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const command = @import("command.zig");

pub const required = [_][]const u8{
    "metrics",
    "measure_text",
    "begin_frame",
    "end_frame",
    "events",
    "wait",
    "clipboard_set",
    "title_set",
};

/// What ended a renderer's wait.
pub const Wake = union(enum) {
    input,
    /// A handle of the wait call is ready: its index.
    handle: u32,
    timeout,
};

/// A frame that asks for the next one gets it after this interval: at most 60 frames a second.
pub const FRAME_INTERVAL_MS: u64 = 16;

/// When a frame loop draws: after an event, when the frame's timer is due, or after the frame
/// interval when the frame asked for the next one. Else it waits with no limit.
pub const Schedule = struct {
    wake_at_ms: ?u64 = null,
    input: bool = false,

    pub fn after_frame(frame: *const command.Frame, now_ms: u64) Schedule {
        var wake_at_ms = frame.wake_at_ms;
        if (frame.refresh != null) {
            const next = now_ms + FRAME_INTERVAL_MS;
            wake_at_ms = if (wake_at_ms) |at| @min(at, next) else next;
        }
        return .{ .wake_at_ms = wake_at_ms };
    }

    pub fn due(schedule: Schedule, now_ms: u64) bool {
        if (schedule.input) return true;
        const at = schedule.wake_at_ms orelse return false;
        return now_ms >= at;
    }

    /// The wait before the next check; null: until an event.
    pub fn timeout_ms(schedule: Schedule, now_ms: u64) ?u32 {
        const at = schedule.wake_at_ms orelse return null;
        if (at <= now_ms) return 0;
        return @intCast(@min(at - now_ms, std.math.maxInt(u32)));
    }
};

/// The first required declaration that `R` lacks, or null.
pub fn missing(comptime R: type) ?[]const u8 {
    for (required) |name| {
        if (!@hasDecl(R, name)) return name;
    }
    return null;
}

pub fn check(comptime R: type) void {
    if (comptime missing(R)) |name| {
        @compileError("renderer " ++ @typeName(R) ++ " has no `" ++ name ++ "`");
    }
}

/// The optional abilities of `R`, from its `support_*` constants (absent is false).
pub fn support(comptime R: type) metrics.Support {
    var result: metrics.Support = .{};
    inline for (@typeInfo(metrics.Support).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "_padding")) continue;
        if (@hasDecl(R, "support_" ++ name)) @field(result, name) = @field(R, "support_" ++ name);
    }
    return result;
}

/// One frame on `renderer`: its metrics, events and text measure in, `build.run(ctx)` for the
/// elements, the commands out to `end_frame`.
pub fn run_frame(ctx: *context.Context, renderer: anytype, build: anytype) !command.Frame {
    comptime check(@TypeOf(renderer.*));
    try renderer.begin_frame();
    // A scripted renderer uses its own clipboard, never the desktop's clipboard.
    const memory = @hasDecl(@TypeOf(renderer.*), "clipboard_text");
    const previous = ctx.clipboard;
    if (memory) ctx.clipboard = .{ .memory = renderer.clipboard_text() };
    defer if (memory) {
        ctx.clipboard = previous;
    };
    try context.begin(ctx, .{
        .metrics = renderer.metrics(),
        .events = renderer.events(),
        .support_hover = comptime support(@TypeOf(renderer.*)).hover,
        .measure = .of(renderer),
        .now_ms = if (@hasDecl(@TypeOf(renderer.*), "now_ms")) renderer.now_ms() else 0,
    });
    const observed = @hasDecl(@TypeOf(renderer.*), "zone_start");
    const start = if (observed) renderer.zone_start() else {};
    build.run(ctx) catch |err| {
        context.cancel(ctx);
        return err;
    };
    if (observed) renderer.zone_end(.app, start);
    const frame = try context.end_observed(ctx, if (observed) renderer else {});
    if (frame.extras.clipboard) |span| renderer.clipboard_set(frame.bytes(span));
    if (frame.extras.title) |span| renderer.title_set(frame.bytes(span));
    try renderer.end_frame(&frame);
    return frame;
}

test "ymui renderer: the check names a missing declaration" {
    const NoWait = struct {
        pub fn metrics() void {}
        pub fn measure_text() void {}
        pub fn begin_frame() void {}
        pub fn end_frame() void {}
        pub fn events() void {}
        pub fn clipboard_set() void {}
        pub fn title_set() void {}
    };
    try std.testing.expectEqualStrings("wait", comptime missing(NoWait).?);
    try std.testing.expectEqualStrings("metrics", comptime missing(struct {}).?);
    const WithMouse = struct {
        pub const support_mouse = true;
        pub const support_images = false;
    };
    const flags = support(WithMouse);
    try std.testing.expect(flags.mouse);
    try std.testing.expect(!flags.images);
    try std.testing.expect(!flags.hover);
}
