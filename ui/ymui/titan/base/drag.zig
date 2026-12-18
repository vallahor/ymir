//! Drag behavior: a press becomes a drag only after the pointer moves past a threshold. No look.

const std = @import("std");

pub const Point = struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const DragPhase = enum(u8) { idle, pending, dragging };

pub const DragEvent = union(enum) {
    none,
    start: Point,
    /// The offset from the press point.
    move: Point,
    end: Point,
    /// The press ended before the threshold: a click, not a drag.
    cancel,
};

pub const DragInput = struct {
    down: bool,
    position: Point,
    escape: bool = false,
};

pub const Drag = struct {
    phase: DragPhase = .idle,
    origin: Point = .{},
    threshold: f32 = 4,

    pub fn update(drag: *Drag, input: DragInput) DragEvent {
        std.debug.assert(drag.threshold >= 0);
        const delta: Point = .{
            .x = input.position.x - drag.origin.x,
            .y = input.position.y - drag.origin.y,
        };
        switch (drag.phase) {
            .idle => {
                if (!input.down) return .none;
                drag.phase = .pending;
                drag.origin = input.position;
                return .none;
            },
            .pending => {
                if (!input.down or input.escape) {
                    drag.phase = .idle;
                    return .cancel;
                }
                const distance_squared = delta.x * delta.x + delta.y * delta.y;
                if (distance_squared < drag.threshold * drag.threshold) return .none;
                drag.phase = .dragging;
                return .{ .start = drag.origin };
            },
            .dragging => {
                if (input.escape) {
                    drag.phase = .idle;
                    return .cancel;
                }
                if (!input.down) {
                    drag.phase = .idle;
                    return .{ .end = delta };
                }
                return .{ .move = delta };
            },
        }
    }
};

test "titan: base drag starts only past the threshold" {
    var drag: Drag = .{};
    try std.testing.expectEqual(
        DragEvent.none,
        drag.update(.{ .down = true, .position = .{ .x = 10, .y = 10 } }),
    );
    try std.testing.expectEqual(
        DragEvent.none,
        drag.update(.{ .down = true, .position = .{ .x = 12, .y = 10 } }),
    );
    try std.testing.expect(drag.update(.{
        .down = true,
        .position = .{ .x = 20, .y = 10 },
    }) == .start);
    const moved = drag.update(.{ .down = true, .position = .{ .x = 25, .y = 13 } });
    try std.testing.expectEqual(15, moved.move.x);
    try std.testing.expect(drag.update(.{
        .down = false,
        .position = .{ .x = 25, .y = 13 },
    }) == .end);
    _ = drag.update(.{ .down = true, .position = .{} });
    try std.testing.expect(drag.update(.{ .down = false, .position = .{} }) == .cancel);
}
