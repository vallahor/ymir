//! Titan content: content views: markdown, code, diff, tables, charts.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const Rope = @import("rope.zig");
pub const code_editor = @import("code_editor.zig");
pub const CodeEditor = code_editor.CodeEditor;
pub const EditorState = code_editor.EditorState;

pub const markdown = @import("markdown.zig");
pub const diff = @import("diff.zig");
pub const diff_stat = @import("diff_stat.zig");
pub const chart = @import("chart.zig");
pub const plot = @import("plot.zig");
pub const attachment = @import("attachment.zig");
pub const avatar = @import("avatar.zig");
pub const kit_badge = @import("kit_badge.zig");
pub const badges = @import("badges.zig");
pub const tag = @import("tag.zig");
pub const Tags = @import("Tags.zig");
pub const skeleton = @import("skeleton.zig");
pub const shimmer = @import("shimmer.zig");
pub const shimmer_label = @import("shimmer_label.zig");
pub const spinner = @import("spinner.zig");
pub const progress = @import("progress.zig");
pub const empty_state = @import("empty_state.zig");
pub const message = @import("message.zig");
pub const message_scroller = @import("message_scroller.zig");
pub const bubble = @import("bubble.zig");
pub const marker = @import("marker.zig");

test {
    std.testing.refAllDecls(@This());
    _ = Rope;
    _ = code_editor;
    _ = @import("attachment_test.zig");
    _ = @import("avatar_test.zig");
    _ = @import("badge_test.zig");
    _ = @import("bubble_test.zig");
    _ = @import("chart_test.zig");
    _ = @import("diff_test.zig");
    _ = @import("empty_state_test.zig");
    _ = @import("marker_test.zig");
    _ = @import("message_scroller_test.zig");
    _ = @import("message_test.zig");
    _ = @import("plot_test.zig");
    _ = @import("progress_test.zig");
    _ = @import("shimmer_test.zig");
    _ = @import("skeleton_test.zig");
    _ = @import("tag_test.zig");
}
