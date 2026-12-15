//! Layout-driven cell hit-testing and hover targets for the terminal UI.
//! `Screen.draw` populates `HitMap` directly from the exact painted cell coordinates each frame;
//! `App.input` queries it on mouse press, hover motion, and wheel events.
const std = @import("std");
const client_file = @import("ymir_client");
const wire = client_file.wire;
const cells = @import("cells.zig");
const event = @import("event.zig");
const popup = @import("popup.zig");

/// An interactive chip in the two-line status footer.
pub const FooterChip = enum(u8) {
    login,
    tools_all,
    subagents,
    mode,
    usage,
    model,
};

/// Closed set of painted interactive and scrollable TUI regions.
pub const HitKind = union(enum) {
    settings_tab: popup.SettingsTab,
    settings_row: u32,
    settings_overlay_area,
    approval_chip: wire.ApprovalDecision,
    select_option: u32,
    confirm_choice: bool,
    request_input_area,
    command_row: u32,
    help_overlay_area,
    subagents_row: u32,
    subagents_transcript_back,
    subagents_transcript_area,
    resume_row: u32,
    model_row: u32,
    fork_row: u32,
    usage_overlay_area,
    chat_area,
    chat_tool_toggle,
    chat_reasoning_toggle,
    composer_area,
    footer_chip: FooterChip,
    footer_workflow,

    pub fn eql(a: HitKind, b: HitKind) bool {
        return std.meta.eql(a, b);
    }

    /// True for targets that render a subtle hover highlight without shifting layout or busting
    /// the chat render cache.
    pub fn is_hoverable(kind: HitKind) bool {
        return switch (kind) {
            .settings_tab,
            .settings_row,
            .approval_chip,
            .select_option,
            .confirm_choice,
            .command_row,
            .subagents_row,
            .subagents_transcript_back,
            .resume_row,
            .model_row,
            .fork_row,
            .footer_chip,
            .footer_workflow,
            => true,
            .settings_overlay_area,
            .request_input_area,
            .help_overlay_area,
            .subagents_transcript_area,
            .usage_overlay_area,
            .chat_area,
            .chat_tool_toggle,
            .chat_reasoning_toggle,
            .composer_area,
            => false,
        };
    }
};

/// A 0-based terminal cell rectangle `[x, x + w) x [y, y + h)`.
pub const HitRect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,

    pub fn contains(self: HitRect, col: u16, row: u16) bool {
        if (self.w == 0 or self.h == 0) return false;
        return col >= self.x and col < self.x +| self.w and
            row >= self.y and row < self.y +| self.h;
    }
};

pub const HitEntry = struct {
    rect: HitRect,
    kind: HitKind,
};

/// Exact visual-row to editor byte-span mapping recorded during `layout_prompt`.
pub const PromptRowSpan = struct {
    screen_row: u16 = 0,
    start_col: u16 = 0,
    byte_start: u32 = 0,
    byte_end: u32 = 0,
};

/// A 0-based terminal cell coordinate validated against the current viewport bounds.
pub const Cell = struct {
    x: u16,
    y: u16,
};

/// Fixed-capacity per-frame hit map (zero heap allocation, zero leaks).
pub const HitMap = struct {
    pub const ENTRIES_MAX: usize = 256;
    pub const PROMPT_ROWS_MAX: usize = 8;

    width: u16 = 0,
    height: u16 = 0,
    width_method: cells.WidthMethod = .wcwidth,
    entries: [ENTRIES_MAX]HitEntry = undefined,
    len: u16 = 0,
    prompt_rows: [PROMPT_ROWS_MAX]PromptRowSpan = undefined,
    prompt_row_count: u8 = 0,

    pub fn clear(map: *HitMap) void {
        map.width = 0;
        map.height = 0;
        map.len = 0;
        map.prompt_row_count = 0;
    }

    pub fn reset(map: *HitMap, width: u16, height: u16, method: cells.WidthMethod) void {
        map.width = width;
        map.height = height;
        map.width_method = method;
        map.len = 0;
        map.prompt_row_count = 0;
    }

    pub fn add(map: *HitMap, rect: HitRect, kind: HitKind) void {
        if (rect.w == 0 or rect.h == 0) return;
        if (map.len >= ENTRIES_MAX) return;
        map.entries[map.len] = .{ .rect = rect, .kind = kind };
        map.len += 1;
    }

    pub fn add_prompt_row(map: *HitMap, span: PromptRowSpan) void {
        if (map.prompt_row_count >= PROMPT_ROWS_MAX) return;
        map.prompt_rows[map.prompt_row_count] = span;
        map.prompt_row_count += 1;
    }

    /// Translates entries recorded in a local sub-buffer (`cmd_lines` or `status`) by `+dy`
    /// screen rows, clipping out any rows outside `0..clip_rows`.
    pub fn append_shifted(dst: *HitMap, src: *const HitMap, dy: u16, clip_rows: u16) void {
        if (clip_rows == 0) return;
        for (src.entries[0..src.len]) |entry| {
            if (entry.rect.y >= clip_rows) continue;
            const clipped_h = @min(entry.rect.h, clip_rows - entry.rect.y);
            const screen_y = dy +| entry.rect.y;
            if (screen_y >= dst.height) continue;
            const visible_h = @min(clipped_h, dst.height - screen_y);
            if (entry.rect.x >= dst.width) continue;
            const visible_w = @min(entry.rect.w, dst.width - entry.rect.x);
            dst.add(.{
                .x = entry.rect.x,
                .y = screen_y,
                .w = visible_w,
                .h = visible_h,
            }, entry.kind);
        }
    }

    /// Converts a pointer position into an in-bounds terminal cell, or null when out of bounds,
    /// non-finite, or before the first draw / after a resize clear.
    pub fn point_to_cell(map: *const HitMap, pos: event.Point) ?Cell {
        if (map.width == 0 or map.height == 0) return null;
        if (!std.math.isFinite(pos.x) or !std.math.isFinite(pos.y)) return null;
        if (pos.x < 0 or pos.y < 0) return null;
        const max_x: f32 = @floatFromInt(map.width);
        const max_y: f32 = @floatFromInt(map.height);
        if (pos.x >= max_x or pos.y >= max_y) return null;
        return .{
            .x = @intFromFloat(pos.x),
            .y = @intFromFloat(pos.y),
        };
    }

    /// Painter's-order hit test: last painted matching rectangle wins.
    pub fn hit_test(map: *const HitMap, col: u16, row: u16) ?HitKind {
        if (col >= map.width or row >= map.height) return null;
        var i: usize = map.len;
        while (i > 0) {
            i -= 1;
            const entry = map.entries[i];
            if (entry.rect.contains(col, row)) return entry.kind;
        }
        return null;
    }

    /// Finds the first recorded rectangle matching `kind` (useful in tests and hygiene checks).
    pub fn find_rect(map: *const HitMap, kind: HitKind) ?HitRect {
        for (map.entries[0..map.len]) |entry| {
            if (entry.kind.eql(kind)) return entry.rect;
        }
        return null;
    }

    pub fn contains_kind(map: *const HitMap, kind: HitKind) bool {
        return map.find_rect(kind) != null;
    }

    pub fn prompt_row_at(map: *const HitMap, screen_row: u16) ?PromptRowSpan {
        for (map.prompt_rows[0..map.prompt_row_count]) |span| {
            if (span.screen_row == screen_row) return span;
        }
        return null;
    }
};

test "tui hit: painter order, bounds clamping, and shifted sub-buffer clipping" {
    const testing = std.testing;
    var map: HitMap = .{};
    map.reset(80, 24, .wcwidth);

    map.add(.{ .x = 0, .y = 0, .w = 80, .h = 20 }, .chat_area);
    map.add(.{ .x = 2, .y = 5, .w = 14, .h = 1 }, .{ .approval_chip = .once });

    try testing.expect(map.hit_test(5, 5).?.eql(.{ .approval_chip = .once }));
    try testing.expect(map.hit_test(0, 5).?.eql(.chat_area));
    try testing.expectEqual(@as(?HitKind, null), map.hit_test(80, 0));
    try testing.expectEqual(@as(?HitKind, null), map.hit_test(65535, 65535));

    try testing.expectEqual(@as(?Cell, null), map.point_to_cell(.{ .x = -1, .y = 0 }));
    try testing.expectEqual(@as(?Cell, null), map.point_to_cell(.{ .x = 80, .y = 0 }));
    try testing.expectEqual(@as(?Cell, null), map.point_to_cell(.{ .x = 65535, .y = 65535 }));
    try testing.expectEqual(@as(?Cell, null), map.point_to_cell(.{
        .x = std.math.nan(f32),
        .y = 0,
    }));
    const ok_cell = map.point_to_cell(.{ .x = 79.0, .y = 23.0 }).?;
    try testing.expectEqual(@as(u16, 79), ok_cell.x);
    try testing.expectEqual(@as(u16, 23), ok_cell.y);

    var local: HitMap = .{};
    local.reset(80, 4, .wcwidth);
    local.add(.{ .x = 10, .y = 0, .w = 7, .h = 1 }, .{ .footer_chip = .login });
    local.add(.{ .x = 10, .y = 2, .w = 5, .h = 1 }, .{ .footer_chip = .model });
    map.append_shifted(&local, 22, 2);
    try testing.expect(map.hit_test(12, 22).?.eql(.{ .footer_chip = .login }));
    try testing.expectEqual(@as(?HitKind, null), map.hit_test(12, 24));

    map.clear();
    try testing.expectEqual(@as(?Cell, null), map.point_to_cell(.{ .x = 0, .y = 0 }));
}
