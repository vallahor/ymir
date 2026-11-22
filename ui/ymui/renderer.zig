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
    try context.begin(ctx, .{
        .metrics = renderer.metrics(),
        .events = renderer.events(),
        .measure = .of(renderer),
        .now_ms = if (@hasDecl(@TypeOf(renderer.*), "now_ms")) renderer.now_ms() else 0,
    });
    build.run(ctx) catch |err| {
        context.cancel(ctx);
        return err;
    };
    const frame = try context.end(ctx);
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
