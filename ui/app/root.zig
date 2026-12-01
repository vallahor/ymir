//! The app screens the TUI and the GUI share: the session sidebar, the timeline and the
//! prompt's place. They draw through the ui layer (`ymui`) with tokens and the frame's Metrics,
//! and talk to the server through the wire client (`ymir_client`) only.

const std = @import("std");

pub const app = @import("app.zig");
pub const sidebar = @import("sidebar.zig");
pub const timeline_view = @import("timeline_view.zig");
pub const markdown = @import("markdown.zig");
pub const ProviderUsage = @import("ProviderUsage.zig");
pub const status = @import("status.zig");
pub const rich_block = @import("rich_block.zig");
pub const rich_block_view = @import("rich_block_view.zig");
pub const link = @import("link.zig");
pub const queue_link = @import("queue_link.zig");
pub const composer = @import("composer.zig");
pub const grammar_card = @import("grammar_card.zig");
pub const diff_view = @import("diff_view.zig");
pub const net_panel = @import("net_panel.zig");
pub const github = @import("github.zig");
pub const GitHubSource = @import("GitHubSource.zig");
pub const toasts = @import("toasts.zig");
pub const card = @import("card.zig");
pub const state = @import("state.zig");
pub const drafts = @import("drafts.zig");
pub const recall = @import("recall.zig");
pub const tabs = @import("tabs.zig");
pub const binding = @import("binding.zig");
pub const sidebar_plan = @import("sidebar_plan.zig");
pub const workers = @import("workers.zig");
pub const plan_view = @import("plan_view.zig");
pub const plan_popup = @import("plan_popup.zig");
pub const CodeChecks = @import("CodeChecks.zig");
pub const model_prices = @import("model_prices.zig");
pub const thinking_levels = @import("thinking_levels.zig");
pub const security_flow = @import("security_flow.zig");
pub const mention_chips = @import("mention_chips.zig");
pub const ctx_menu = @import("ctx_menu.zig");
pub const timeline_layout = @import("timeline_layout.zig");

pub const App = app.App;
pub const frame = app.frame;

test {
    std.testing.refAllDecls(@This());
    _ = @import("screens_test.zig");
    _ = @import("timeline_view_test.zig");
    _ = @import("tool_row_test.zig");
    _ = @import("turn_card.zig");
    _ = @import("rich_block_test.zig");
    _ = @import("rich_block_view_test.zig");
    _ = @import("composer_test.zig");
    _ = @import("pointer_test.zig");
    _ = @import("drag_test.zig");
    _ = @import("host_test.zig");
    _ = @import("link_test.zig");
    _ = @import("path_cache_test.zig");
    _ = @import("reconnect_test.zig");
    _ = @import("queue.zig");
    _ = @import("queue_test.zig");
    _ = @import("popup_test.zig");
    _ = @import("status.zig");
    _ = @import("card.zig");
    _ = @import("palette.zig");
    _ = @import("settings_plugins.zig");
    _ = @import("settings_about.zig");
    _ = @import("settings_keyboard.zig");
    _ = @import("settings_index.zig");
    _ = @import("settings_window.zig");
    _ = @import("schema.zig");
    _ = @import("mention.zig");
    _ = @import("skills_menu.zig");
    _ = @import("slash_menu.zig");
    _ = @import("grammar_card.zig");
    _ = @import("grammar_card_test.zig");
    _ = @import("frame_layout.zig");
    _ = @import("title_strip.zig");
    _ = @import("crumb_menu_test.zig");
    _ = @import("session_title_test.zig");
    _ = @import("diff_view.zig");
    _ = @import("toasts.zig");
    _ = @import("end_session_test.zig");
    _ = @import("state_test.zig");
    _ = @import("drafts_test.zig");
    _ = @import("recall_test.zig");
    _ = @import("tabs_test.zig");
    _ = @import("binding_test.zig");
    _ = @import("sidebar_plan_test.zig");
    _ = @import("workers_test.zig");
    _ = @import("pull_requests_test.zig");
    _ = @import("net_panel_test.zig");
    _ = @import("start_view_test.zig");
    _ = @import("plan_popup_test.zig");
    _ = @import("plan_view_test.zig");
}
