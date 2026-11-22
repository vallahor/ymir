//! The app screens the TUI and the GUI share: the session sidebar, the timeline and the
//! prompt's place. They draw through the ui layer (`ymui`) with tokens and the frame's Metrics,
//! and talk to the server through the wire client (`ymir_client`) only.

const std = @import("std");

pub const app = @import("app.zig");
pub const sidebar = @import("sidebar.zig");
pub const timeline_view = @import("timeline_view.zig");
pub const markdown = @import("markdown.zig");
pub const link = @import("link.zig");
pub const composer = @import("composer.zig");
pub const grammar_card = @import("grammar_card.zig");
pub const diff_view = @import("diff_view.zig");
pub const toasts = @import("toasts.zig");
pub const card = @import("card.zig");

pub const App = app.App;
pub const frame = app.frame;

test {
    std.testing.refAllDecls(@This());
    _ = @import("screens_test.zig");
    _ = @import("timeline_view_test.zig");
    _ = @import("composer_test.zig");
    _ = @import("pointer_test.zig");
    _ = @import("drag_test.zig");
    _ = @import("host_test.zig");
    _ = @import("link_test.zig");
    _ = @import("popup_test.zig");
    _ = @import("status.zig");
    _ = @import("card.zig");
    _ = @import("palette.zig");
    _ = @import("schema.zig");
    _ = @import("mention.zig");
    _ = @import("skills_menu.zig");
    _ = @import("slash_menu.zig");
    _ = @import("grammar_card.zig");
    _ = @import("grammar_card_test.zig");
    _ = @import("frame_layout.zig");
    _ = @import("title_strip.zig");
    _ = @import("diff_view.zig");
    _ = @import("toasts.zig");
}
