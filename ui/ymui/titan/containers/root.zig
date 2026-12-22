//! Titan containers: boxes, panels, cards, splits, tabs and the data grid.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const data_grid = @import("data_grid.zig");
pub const DataGrid = data_grid.DataGrid;
pub const DataGridColumn = data_grid.Column;
pub const ColumnLayout = data_grid.ColumnLayout;
pub const SortDirection = data_grid.SortDirection;
pub const SortState = data_grid.SortState;
pub const RowSelection = data_grid.RowSelection;
pub const visible_window = data_grid.visible_window;
pub const sort_order = data_grid.sort_order;

pub const tabs = @import("tabs.zig");
pub const tab_body = @import("tab_body.zig");
pub const Tab = @import("Tab.zig");
pub const collapsible = @import("collapsible.zig");
pub const card = @import("card.zig");
pub const raised_card = @import("raised_card.zig");
pub const list_row = @import("list_row.zig");
pub const fold_entry = @import("fold_entry.zig");
pub const fold_summary = @import("fold_summary.zig");
pub const tree = @import("tree.zig");
pub const table = @import("table.zig");
pub const data_table = @import("data_table.zig");
pub const description_list = @import("description_list.zig");
pub const carousel = @import("carousel.zig");
pub const pagination = @import("pagination.zig");
pub const questionnaire = @import("questionnaire.zig");
pub const grid_layout = @import("grid_layout.zig");

test {
    std.testing.refAllDecls(@This());
    _ = data_grid;
    _ = @import("card_test.zig");
    _ = @import("carousel_test.zig");
    _ = @import("collapsible_test.zig");
    _ = @import("data_table_test.zig");
    _ = @import("description_list_test.zig");
    _ = @import("grid_layout_test.zig");
    _ = @import("list_row_test.zig");
    _ = @import("pagination_test.zig");
    _ = @import("questionnaire_test.zig");
    _ = @import("table_test.zig");
    _ = @import("tabs_test.zig");
    _ = @import("tree_test.zig");
}
