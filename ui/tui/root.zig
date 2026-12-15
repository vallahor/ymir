//! The TUI client: the terminal device, the input parser, the cells, the diff,
//! the renderer loop, and the interactive and oneshot screens.

const std = @import("std");

pub const cells = @import("cells.zig");
pub const diff = @import("diff.zig");
pub const event = @import("event.zig");
pub const activity = @import("activity.zig");
pub const renderer = @import("renderer.zig");
pub const input = @import("input.zig");
pub const tty = @import("tty.zig");
pub const cli = @import("cli.zig");
pub const model_match = @import("model_match.zig");
pub const oneshot = @import("oneshot.zig");
pub const usage_cli = @import("usage_cli.zig");
pub const hit = @import("hit.zig");
pub const popup = @import("popup.zig");
pub const subagents = @import("subagents.zig");
pub const theme = @import("theme.zig");
pub const Editor = @import("editor.zig");
pub const App = @import("app.zig");
pub const Screen = @import("screen.zig");
pub const table_render = @import("table_render.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("cells_test.zig");
    _ = @import("editor_test.zig");
    _ = @import("pastes.zig");
    _ = @import("app_screen_test.zig");
    _ = @import("oneshot_test.zig");
    _ = @import("qa_fuzz_test.zig");
}
