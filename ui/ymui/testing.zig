//! The testing renderer: fixed metrics (a cell set and a pixel set), a fixed text measure,
//! scripted events, `settle`, and a record of each frame as text, one line per command (kind,
//! box, role, color token, text). Tests compare the record with golden files.

const std = @import("std");
const metrics_file = @import("metrics.zig");
const event = @import("event.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const renderer = @import("renderer.zig");

const Metrics = metrics_file.Metrics;
const Size = metrics_file.Size;
const Point = metrics_file.Point;
const Frame = command.Frame;
const Command = command.Command;

/// `settle` stops with an error after this many frames.
pub const settle_frames_max = 100;

pub const Testing = struct {
    gpa: std.mem.Allocator,
    frame_metrics: Metrics,
    script: event.EventList = .empty,
    output: std.Io.Writer.Allocating,
    frames: u32 = 0,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_overlay_color = true;

    pub fn init(gpa: std.mem.Allocator, frame_metrics: Metrics) Testing {
        return .{ .gpa = gpa, .frame_metrics = frame_metrics, .output = .init(gpa) };
    }

    pub fn deinit(t: *Testing) void {
        t.script.deinit(t.gpa);
        t.output.deinit();
        t.* = undefined;
    }

    pub fn metrics(t: *Testing) Metrics {
        return t.frame_metrics;
    }

    /// Cells: one cell per codepoint, one line. Pixels: a fixed advance and line per role.
    pub fn measure_text(t: *Testing, role: metrics_file.TextRole, text: []const u8) Size {
        const count: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
        return switch (t.frame_metrics.unit) {
            .cell => .{ .width = count, .height = 1 },
            .pixel => {
                const advance: f32 = switch (role) {
                    .ui, .mono, .bold => 8,
                    .small => 7,
                    .h1 => 12,
                    .h2 => 10,
                    .h3 => 9,
                };
                return .{ .width = count * advance, .height = advance * 2 };
            },
        };
    }

    pub fn begin_frame(t: *Testing) !void {
        t.output.clearRetainingCapacity();
    }

    pub fn end_frame(t: *Testing, frame: *const Frame) !void {
        try record(frame, &t.output.writer);
        t.script.clear();
        t.frames += 1;
    }

    pub fn events(t: *Testing) *const event.EventList {
        return &t.script;
    }

    pub fn wait(t: *Testing, timeout_ms: u32, handles: []const u32) renderer.Wake {
        _ = t;
        _ = timeout_ms;
        _ = handles;
        return .timeout;
    }

    pub fn clipboard_set(t: *Testing, text: []const u8) void {
        _ = t;
        _ = text;
    }

    pub fn title_set(t: *Testing, text: []const u8) void {
        _ = t;
        _ = text;
    }

    /// The record of the last frame.
    pub fn recorded(t: *Testing) []const u8 {
        return t.output.written();
    }

    pub fn push(t: *Testing, data: event.Data) event.Error!void {
        try t.script.append(t.gpa, data);
    }

    /// A left press and its release at `position`, in the next frame.
    pub fn click(t: *Testing, position: Point) event.Error!void {
        try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = position } });
        try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = position } });
    }

    /// A key that types `codepoint`, in the next frame.
    pub fn type_char(t: *Testing, codepoint: u21) event.Error!void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch unreachable;
        const span = try t.script.append_text(t.gpa, buffer[0..len]);
        try t.push(.{ .key = .{ .code = .codepoint, .codepoint = codepoint, .text = span } });
    }

    /// Runs frames until one asks for no refresh; returns the number of frames.
    pub fn settle(t: *Testing, ctx: *context.Context, build: anytype) !u32 {
        for (1..settle_frames_max + 1) |count| {
            const frame = try renderer.run_frame(ctx, t, build);
            if (frame.refresh == null) return @intCast(count);
        }
        return error.NotSettled;
    }
};

const Recorder = struct {
    writer: *std.Io.Writer,

    pub const Error = std.Io.Writer.Error;

    fn head(recorder: *Recorder, name: []const u8, item: *const Command) Error!void {
        const box = item.box;
        try recorder.writer.print("{s} {d},{d} {d}x{d}", .{ name, box.x, box.y, box.width, box.height });
        if (item.z != 0) try recorder.writer.print(" z={d}", .{item.z});
    }

    fn data_of(frame: *const Frame, item: *const Command) command.UserData {
        return if (frame.user_data(item)) |data| data.* else .{};
    }

    pub fn rectangle(recorder: *Recorder, frame: *const Frame, item: *const Command, _: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("rectangle", item);
        try recorder.writer.print(" color={t} radius={t}\n", .{ data.color, data.radius });
    }
    pub fn border(recorder: *Recorder, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("border", item);
        const width = payload.width;
        try recorder.writer.print(" color={t} kind={t} radius={t} width={d},{d},{d},{d}\n", .{
            data.border_color, data.border, data.radius,
            width.left,        width.right, width.top,
            width.bottom,
        });
    }
    pub fn text(recorder: *Recorder, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("text", item);
        try recorder.writer.print(" role={t} color={t} {f}\n", .{
            data.role,
            data.color,
            std.json.fmt(frame.bytes(payload.text), .{}),
        });
    }
    pub fn image(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("image", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn scissor_start(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("scissor_start", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn scissor_end(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("scissor_end", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn overlay_start(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("overlay_start", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn overlay_end(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("overlay_end", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn custom(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("custom", item);
        try recorder.writer.writeByte('\n');
    }
};

/// Writes a frame as text: a head line with the unit and the size, then one line per command.
pub fn record(frame: *const Frame, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const size = frame.metrics.size;
    try writer.print("frame {t} {d}x{d}\n", .{ frame.metrics.unit, size.width, size.height });
    var recorder: Recorder = .{ .writer = writer };
    try command.dispatch(frame, &recorder);
}
