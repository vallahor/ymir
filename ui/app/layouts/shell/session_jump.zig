//! Session shortcuts use the sidebar plan, including rows outside its scroll viewport.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");
const app_file = @import("../../app.zig");
const sidebar = @import("../sidebar/sidebar.zig");

pub const Jump = union(enum) {
    previous,
    next,
    numbered: u32, // Zero-based rank among the planned session rows.

    pub fn target(jump: Jump, app: *app_file.App) ?u32 {
        sidebar.plan(app);
        const current = if (app.current()) |id| app.find_session(id) else null;
        var first: ?u32 = null;
        var last: ?u32 = null;
        var rank: u32 = 0;
        for (app.side.lines()) |item| {
            const index = switch (item.line) {
                .session => |row| blk: {
                    if (row.jump_n == 0) continue;
                    break :blk row.index;
                },
                else => continue,
            };
            if (first == null) first = index;
            switch (jump) {
                .previous => if (current == index) {
                    if (last) |before| return before;
                },
                .next => if (current != null and last == current) return index,
                .numbered => |wanted| if (rank == wanted) return index,
            }
            last = index;
            rank += 1;
        }
        // A missing current row uses the same edge as a wrap. Empty plans have neither edge.
        return switch (jump) {
            .previous => last,
            .next => first,
            .numbered => null,
        };
    }
};

pub fn binding(key: titan.event.Key) ?Jump {
    if (key.code != .codepoint or key.action != .press) return null;
    const mac = builtin.os.tag == .macos;
    if (!key.mods.eql(.{ .super = mac, .ctrl = !mac, .shift = key.mods.shift })) return null;
    if (key.mods.shift) return switch (key.codepoint) {
        '[', '{' => .previous,
        ']', '}' => .next,
        else => null,
    };
    return switch (key.codepoint) {
        '1'...'9' => .{ .numbered = key.codepoint - '1' },
        else => null,
    };
}

comptime {
    std.debug.assert(@sizeOf(Jump) == 8);
}

test {
    _ = @import("session_jump_test.zig");
    _ = @import("../../tests/open_sessions_test.zig");
}
