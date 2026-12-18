//! DataGrid: a virtual table over many rows. Only the rows in the viewport get elements, so a
//! frame costs O(visible rows) whatever the row count, and a frame does not allocate. Columns
//! resize by a drag on the handle at their right edge (clamped to the column limits), change
//! place (Alt+Left and Alt+Right on a header, or `ColumnLayout.move`) without touching row
//! data, and a header press cycles the sort: none, ascending, descending. The grid does not
//! sort: it reports the request, and `sort_order` sorts the caller's row index array in place.
//! The body is one tab stop with a 2D active cell (`base.grid_nav`) and row selection
//! (`base.selection` when the caller passes one).
//!
//! The scroll offset moves in whole rows, so the first drawn row is the first visible row;
//! `overscan` rows past the bottom edge are drawn too.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
/// The control errors and a limit of this component.
pub const Error = parts.Error || error{CapacityExceeded};
const catalog = @import("../controls/catalog.zig");
const grid_nav = @import("../base/grid_nav.zig");
const selection = @import("../base/selection.zig");
const drag = @import("../base/drag.zig");

pub const COLUMNS_MAX = 32;
/// The most rows a row selection holds.
pub const SELECTION_ROWS_MAX: u32 = 1 << 17;
/// The most rows one frame draws; a taller viewport is `error.CapacityExceeded`.
pub const DRAWN_ROWS_MAX: u32 = 256;

pub const RowSelection = selection.Selection(SELECTION_ROWS_MAX);

pub const SortDirection = enum(u8) {
    none,
    asc,
    desc,

    pub fn next(direction: SortDirection) SortDirection {
        return switch (direction) {
            .none => .asc,
            .asc => .desc,
            .desc => .none,
        };
    }
};

pub const SortState = struct {
    column: ?u32 = null,
    direction: SortDirection = .none,

    /// A press on `column`: the next direction of that column, or ascending on a new one.
    pub fn toggled(state: SortState, column: u32) SortState {
        if (state.column == column) {
            const direction = state.direction.next();
            return .{ .column = if (direction == .none) null else column, .direction = direction };
        }
        return .{ .column = column, .direction = .asc };
    }
};

/// Fills `order` with the row indices sorted by `Context.less(context, a, b)` in `direction`
/// (`.none` gives the identity order). Sorts in place; no allocation.
pub fn sort_order(
    comptime Context: type,
    context: Context,
    order: []u32,
    direction: SortDirection,
) void {
    for (order, 0..) |*slot, index| slot.* = @intCast(index);
    switch (direction) {
        .none => {},
        .asc => std.sort.pdq(u32, order, context, Context.less),
        .desc => std.sort.pdq(u32, order, context, greater(Context).less),
    }
}

fn greater(comptime Context: type) type {
    return struct {
        fn less(context: Context, a: u32, b: u32) bool {
            return Context.less(context, b, a);
        }
    };
}

/// The rows to draw: `first` (inclusive) to `end` (exclusive).
pub const Window = struct {
    first: u32,
    end: u32,

    pub fn len(window: Window) u32 {
        return window.end - window.first;
    }
};

/// The rows a viewport shows, in O(1): the first row under `scroll_y`, then enough rows to fill
/// `viewport_height`, then `overscan` more, clamped to `row_count`.
pub fn visible_window(
    scroll_y: f32,
    row_height: f32,
    viewport_height: f32,
    row_count: u32,
    overscan: u32,
) Window {
    assert(std.math.isFinite(row_height));
    assert(row_height > 0);
    if (row_count == 0) return .{ .first = 0, .end = 0 };
    // f64 holds every u32 exactly; an f32 rounds a count near 2^32 past maxInt(u32).
    const step: f64 = row_height;
    const offset: f64 = if (std.math.isFinite(scroll_y)) @max(scroll_y, 0) else 0;
    const height: f64 = if (std.math.isFinite(viewport_height)) @max(viewport_height, 0) else 0;
    const last_row: f64 = @floatFromInt(row_count - 1);
    const first: u32 = @intFromFloat(@min(@floor(offset / step), last_row));
    const rows: f64 = @floatFromInt(row_count);
    const shown: u32 = @intFromFloat(@min(@ceil(height / step), rows));
    const end = @min(row_count, first +| shown +| overscan);
    assert(first <= end);
    return .{ .first = first, .end = end };
}

pub const Column = struct {
    title: []const u8,
    width: f32 = 120,
    min_width: f32 = 40,
    max_width: f32 = 640,
    sortable: bool = true,
};

/// Column widths and the visual order of the columns. The row data never moves.
pub const ColumnLayout = struct {
    count: u32 = 0,
    widths: [COLUMNS_MAX]f32 = @splat(0),
    /// `order[visual]` is the data column drawn at visual place `visual`.
    order: [COLUMNS_MAX]u8 = @splat(0),

    pub fn init(columns: []const Column) ColumnLayout {
        assert(columns.len <= COLUMNS_MAX);
        var layout: ColumnLayout = .{ .count = @intCast(columns.len) };
        for (columns, 0..) |column, index| {
            assert(column.min_width <= column.max_width);
            const wanted = if (std.math.isFinite(column.width)) column.width else column.min_width;
            layout.widths[index] = std.math.clamp(wanted, column.min_width, column.max_width);
            layout.order[index] = @intCast(index);
        }
        return layout;
    }

    /// Sets the width of data column `column`, clamped to its limits. Returns the new width.
    pub fn resize(layout: *ColumnLayout, columns: []const Column, column: u32, width: f32) f32 {
        assert(column < layout.count);
        const limits = columns[column];
        const wanted = if (std.math.isFinite(width)) width else layout.widths[column];
        layout.widths[column] = std.math.clamp(wanted, limits.min_width, limits.max_width);
        return layout.widths[column];
    }

    /// Moves the column at visual place `from` to visual place `to`; the others shift.
    pub fn move(layout: *ColumnLayout, from: u32, to: u32) void {
        assert(from < layout.count);
        assert(to < layout.count);
        const moved = layout.order[from];
        if (from < to) {
            std.mem.copyForwards(u8, layout.order[from..to], layout.order[from + 1 .. to + 1]);
        } else if (from > to) {
            std.mem.copyBackwards(u8, layout.order[to + 1 .. from + 1], layout.order[to..from]);
        }
        layout.order[to] = moved;
    }

    /// The total width of all columns.
    pub fn total_width(layout: *const ColumnLayout) f32 {
        var total: f32 = 0;
        for (layout.widths[0..layout.count]) |width| total += width;
        return total;
    }
};

/// The text of one cell; the caller keeps the bytes alive for the frame. Only read during the
/// `show` call that receives it.
pub const CellSource = struct {
    context: *const anyopaque,
    text: *const fn (context: *const anyopaque, row: u32, column: u32) []const u8,
};

/// The press status of an element read straight from its interaction, so a text-like element
/// keeps Enter and Space (`.field`) or takes no tab stop (null). Pressed means clicked. A
/// container that holds clickable children passes `click = false`: the first element that
/// interacts under the pointer takes the press.
const HitStatus = struct {
    hovered: bool,
    active: bool,
    focused: bool,
    focus_visible: bool,
    clicked: bool,

    fn read(
        ui: *ymui.Context,
        src: std.builtin.SourceLocation,
        id: ymui.Id,
        tab: ?ymui.focus.TabKind,
        disabled: bool,
        click: bool,
    ) ymui.context.Error!HitStatus {
        const hit = try ymui.element.interact(ui, src, id, .{
            .tab = tab,
            .disabled = disabled,
            .click = click,
        });
        return .{
            .hovered = hit.hovered,
            .active = hit.pressed,
            .focused = hit.focused,
            .focus_visible = hit.ring,
            .clicked = hit.clicked,
        };
    }

    fn pressed(status: HitStatus) bool {
        return status.clicked;
    }
};
pub fn DataGrid(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.DataGridPart;
        pub const Variant = catalog.DataGridVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        pub const a11y_role: ymui.command.Semantic = .table;
        pub const row_role: ymui.command.Semantic = .row;
        pub const column_header_role: ymui.command.Semantic = .heading;
        pub const cell_role: ymui.command.Semantic = .cell;
        pub const component_name = "data_grid";

        pub const Resized = struct { column: u32, width: f32 };
        pub const Reordered = struct { from: u32, to: u32 };
        pub const Activated = struct { row: u32, column: u32 };

        /// What happened this frame. Rows are data rows (after `row_order`), columns are data
        /// columns, `reordered` is in visual places.
        pub const Response = union(enum) {
            none,
            sorted: SortState,
            resized: Resized,
            reordered: Reordered,
            selected: u32,
            activated: Activated,
        };

        /// The kept state of one grid.
        pub const Memory = struct {
            layout: ColumnLayout = .{},
            sort: SortState = .{},
            /// A multiple of the row height.
            scroll_y: f32 = 0,
            active: grid_nav.Cell = .{},
            selected: ?u32 = null,
            resize: drag.Drag = .{},
            resize_column: u32 = 0,
            resize_width: f32 = 0,
        };

        pub const Options = struct {
            /// The accessible name of the grid.
            label: []const u8,
            columns: []const Column,
            row_count: u32,
            cells: CellSource,
            /// Empty, or the data row drawn at each visual row (a sorted order).
            row_order: []const u32 = &.{},
            row_height: f32 = 24,
            viewport_height: f32 = 240,
            overscan: u32 = 0,
            /// The caller's row selection; null keeps one selected row in keyed state.
            selection: ?*RowSelection = null,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) Error!Response {
            if (options.columns.len > COLUMNS_MAX) return error.CapacityExceeded;
            assert(options.row_order.len == 0 or options.row_order.len == options.row_count);
            assert(std.math.isFinite(options.row_height));
            assert(options.row_height > 0);
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const id = try cx.core.make_id(src, options.key);
            const memory = try cx.core.state_at(Memory, id, 0, .{});
            if (memory.layout.count != options.columns.len) {
                memory.layout = .init(options.columns);
                memory.active = .{};
                memory.resize = .{};
                memory.resize_column = 0;
            }
            const visible_rows = visible_row_count(&options);
            if (visible_rows +| options.overscan > DRAWN_ROWS_MAX) return error.CapacityExceeded;

            const interaction: recipe.InteractionState = .{ .disabled = disabled };
            const root = resolve(cx, variant, size, interaction, .root, &options.overrides);
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            cx.record(id, component_name, @tagName(variant), size, interaction, "root", &root);
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);

            var response = try show_header(cx, size, variant, disabled, &options, memory);
            const body_response =
                try show_body(cx, size, variant, disabled, &options, memory, visible_rows);
            if (body_response != .none) response = body_response;
            return response;
        }

        fn visible_row_count(options: *const Options) u32 {
            const rows = @ceil(@max(options.viewport_height, 0) / options.row_height);
            return @intFromFloat(@min(rows, @as(f32, @floatFromInt(DRAWN_ROWS_MAX + 1))));
        }

        fn show_header(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            disabled: bool,
            options: *const Options,
            memory: *Memory,
        ) Error!Response {
            const ui = cx.core.ui;
            const base: recipe.InteractionState = .{ .disabled = disabled };
            const header = resolve(cx, variant, size, base, .header, &options.overrides);
            const header_id = try cx.core.open_part(@src(), .none, &header);
            defer cx.core.close_box();
            cx.record(header_id, component_name, @tagName(variant), size, base, "header", &header);
            if (parts.slot_of(Cx, Part, &options.slots, .header)) |slot| {
                try slot.invoke(cx, .{ .part = .header, .style = &header, .state = base });
                return .none;
            }
            var response: Response = .none;
            // A reorder moves `order` after the loop, so this frame draws each column once.
            var reorder: ?Reordered = null;
            var visual: u32 = 0;
            while (visual < memory.layout.count) : (visual += 1) {
                const column: u32 = memory.layout.order[visual];
                const spec = options.columns[column];
                const cell_id = try cx.core.make_id(@src(), .{ .number = column });
                const status = try cx.core.interact(@src(), cell_id, disabled);
                if (status.pressed() and spec.sortable) {
                    memory.sort = memory.sort.toggled(column);
                    response = .{ .sorted = memory.sort };
                }
                if (status.focused and !disabled and reorder == null) {
                    if (take_reorder_key(ui, visual, memory.layout.count)) |to| {
                        reorder = .{ .from = visual, .to = to };
                    }
                }
                const state: recipe.InteractionState = .{
                    .hovered = status.hovered,
                    .active = status.active,
                    .focused = status.focused,
                    .focus_visible = status.focus_visible,
                    .selected = memory.sort.column == column,
                    .disabled = disabled,
                };
                var cell = resolve(cx, variant, size, state, .header_cell, &options.overrides);
                cell.layout.width = .{ .px = memory.layout.widths[column] };
                {
                    try cx.core.open_box(cell_id, &cell, .{
                        .semantic = column_header_role,
                        .accessible_label = spec.title,
                        .state = state,
                    });
                    defer cx.core.close_box();
                    cx.record(
                        cell_id,
                        component_name,
                        @tagName(variant),
                        size,
                        state,
                        "header_cell",
                        &cell,
                    );
                    if (parts.slot_of(Cx, Part, &options.slots, .header_cell)) |slot| {
                        try slot.invoke(cx, .{
                            .part = .header_cell,
                            .style = &cell,
                            .state = state,
                        });
                    } else {
                        _ = try cx.core.text(@src(), .{ .number = column }, spec.title, &cell);
                    }
                }
                const resized =
                    try show_resize_handle(cx, size, variant, disabled, options, memory, column);
                if (resized) |event| {
                    cx.core.ui.refresh(@src());
                    response = .{ .resized = event };
                }
            }
            if (reorder) |event| {
                memory.layout.move(event.from, event.to);
                cx.core.ui.refresh(@src());
                response = .{ .reordered = event };
            }
            return response;
        }

        /// The drag handle at the right edge of `column`.
        fn show_resize_handle(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            disabled: bool,
            options: *const Options,
            memory: *Memory,
            column: u32,
        ) Error!?Resized {
            const ui = cx.core.ui;
            const handle_id = try cx.core.make_id(@src(), .{ .number = column });
            const status = try cx.core.interact(@src(), handle_id, disabled);
            var result: ?Resized = null;
            const owns_drag = memory.resize.phase != .idle and memory.resize_column == column;
            if (disabled) {
                // A grid disabled during a drag drops the drag; the width stays.
                if (owns_drag) memory.resize = .{};
            } else if (owns_drag or (status.active and memory.resize.phase == .idle)) {
                if (memory.resize.phase == .idle) {
                    memory.resize_column = column;
                    memory.resize_width = memory.layout.widths[column];
                }
                const event = memory.resize.update(.{
                    .down = ui.pointer_down,
                    .position = .{ .x = ui.pointer_position.x, .y = ui.pointer_position.y },
                });
                switch (event) {
                    // `start` holds the press point, not an offset: the width moves on `move`.
                    .none, .cancel, .start => {},
                    .move, .end => |offset| {
                        const width = memory.layout.resize(
                            options.columns,
                            column,
                            memory.resize_width + offset.x,
                        );
                        result = .{ .column = column, .width = width };
                    },
                }
            }
            const dragging = memory.resize.phase == .dragging and memory.resize_column == column;
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active or dragging,
                .disabled = disabled,
            };
            var handle = resolve(cx, variant, size, state, .resize_handle, &options.overrides);
            handle.layout.width = .{ .px = 4 };
            try cx.core.open_box(handle_id, &handle, .{ .state = state });
            defer cx.core.close_box();
            cx.record(
                handle_id,
                component_name,
                @tagName(variant),
                size,
                state,
                "resize_handle",
                &handle,
            );
            if (parts.slot_of(Cx, Part, &options.slots, .resize_handle)) |slot| {
                try slot.invoke(cx, .{ .part = .resize_handle, .style = &handle, .state = state });
            }
            return result;
        }

        fn show_body(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            disabled: bool,
            options: *const Options,
            memory: *Memory,
            visible_rows: u32,
        ) Error!Response {
            const ui = cx.core.ui;
            const body_id = try cx.core.make_id(@src(), .none);
            const status = try HitStatus.read(ui, @src(), body_id, .field, disabled, false);
            var response: Response = .none;
            const has_cells = options.row_count > 0 and memory.layout.count > 0;
            if (has_cells) {
                memory.active.row = @min(memory.active.row, options.row_count - 1);
                memory.active.col = @min(memory.active.col, memory.layout.count - 1);
            }
            if (status.focused and !disabled and has_cells) {
                const key_response = handle_body_keys(ui, options, memory, visible_rows);
                if (key_response != .none) response = key_response;
            }
            const wheel_box = if (disabled) null else ui.box_of(body_id);
            if (wheel_box) |box| {
                if (ui.pointer_in(box)) scroll_by_wheel(ui, options, memory, visible_rows);
            }
            const max_scroll = max_scroll_y(options, visible_rows);
            memory.scroll_y = std.math.clamp(memory.scroll_y, 0, max_scroll);

            const state: recipe.InteractionState = .{
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
            };
            var body = resolve(cx, variant, size, state, .body, &options.overrides);
            body.height = .{ .px = options.viewport_height };
            try cx.core.open_box(body_id, &body, .{ .state = state });
            defer cx.core.close_box();
            cx.record(body_id, component_name, @tagName(variant), size, state, "body", &body);
            if (parts.slot_of(Cx, Part, &options.slots, .body)) |slot| {
                try slot.invoke(cx, .{ .part = .body, .style = &body, .state = state });
                return response;
            }
            const window = visible_window(
                memory.scroll_y,
                options.row_height,
                options.viewport_height,
                options.row_count,
                options.overscan,
            );
            var visual_row = window.first;
            while (visual_row < window.end) : (visual_row += 1) {
                const picked = try show_row(
                    cx,
                    size,
                    variant,
                    disabled,
                    options,
                    memory,
                    visual_row,
                    status.focus_visible,
                );
                if (picked) |visual_column| {
                    memory.active.row = visual_row;
                    memory.active.col = visual_column;
                    cx.core.ui.refresh(@src());
                    response = select_row(options, memory, visual_row);
                }
            }
            return response;
        }

        fn show_row(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            disabled: bool,
            options: *const Options,
            memory: *const Memory,
            visual_row: u32,
            focus_visible: bool,
        ) Error!?u32 {
            const data_row = data_row_of(options, visual_row);
            const row_slot = parts.slot_of(Cx, Part, &options.slots, .row);
            const cell_slot = parts.slot_of(Cx, Part, &options.slots, .cell);
            // A drawn cell takes its own press, so the row reads the click only when a slot
            // draws the row or its cells.
            const row_click = row_slot != null or cell_slot != null;
            const row_id = try cx.core.make_id(@src(), .{ .number = data_row });
            const status =
                try HitStatus.read(cx.core.ui, @src(), row_id, null, disabled, row_click);
            const row_state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active,
                .selected = is_selected(options, memory, data_row),
                .disabled = disabled,
            };
            var row = resolve(cx, variant, size, row_state, .row, &options.overrides);
            row.height = .{ .px = options.row_height };
            try cx.core.open_box(row_id, &row, .{ .semantic = row_role, .state = row_state });
            defer cx.core.close_box();
            cx.record(row_id, component_name, @tagName(variant), size, row_state, "row", &row);
            try cx.core.push_element_scope(row_id);
            defer cx.core.pop_element_scope(row_id);
            var picked: ?u32 = if (status.pressed()) 0 else null;
            if (row_slot) |slot| {
                try slot.invoke(cx, .{ .part = .row, .style = &row, .state = row_state });
                return picked;
            }
            var visual: u32 = 0;
            while (visual < memory.layout.count) : (visual += 1) {
                const column: u32 = memory.layout.order[visual];
                var cell_state = row_state;
                cell_state.focus_visible = focus_visible and memory.active.row == visual_row and
                    memory.active.col == visual;
                var cell = resolve(cx, variant, size, cell_state, .cell, &options.overrides);
                cell.layout.width = .{ .px = memory.layout.widths[column] };
                cell.height = .{ .px = options.row_height };
                if (cell_slot) |slot| {
                    try slot.invoke(cx, .{ .part = .cell, .style = &cell, .state = cell_state });
                    continue;
                }
                const text = options.cells.text(options.cells.context, data_row, column);
                const cell_id = try cx.core.make_id(@src(), .{ .number = column });
                const cell_status =
                    try HitStatus.read(cx.core.ui, @src(), cell_id, null, disabled, true);
                if (cell_status.pressed()) picked = visual;
                try cx.core.open_box(cell_id, &cell, .{
                    .semantic = cell_role,
                    .accessible_label = text,
                    .state = cell_state,
                });
                defer cx.core.close_box();
                _ = try cx.core.text(@src(), .{ .number = column }, text, &cell);
            }
            return picked;
        }

        fn data_row_of(options: *const Options, visual_row: u32) u32 {
            assert(visual_row < options.row_count);
            if (options.row_order.len == 0) return visual_row;
            return options.row_order[visual_row];
        }

        fn is_selected(options: *const Options, memory: *const Memory, data_row: u32) bool {
            if (options.selection) |rows| return rows.is_selected(data_row);
            return memory.selected == data_row;
        }

        fn select_row(options: *const Options, memory: *Memory, visual_row: u32) Response {
            const data_row = data_row_of(options, visual_row);
            if (options.selection) |rows| {
                if (data_row >= rows.count) return .none;
                _ = rows.select(data_row, .replace) catch |err| switch (err) {
                    error.IndexOutOfRange => return .none,
                };
            } else {
                memory.selected = data_row;
            }
            return .{ .selected = data_row };
        }

        fn max_scroll_y(options: *const Options, visible_rows: u32) f32 {
            const hidden = options.row_count -| visible_rows;
            return @as(f32, @floatFromInt(hidden)) * options.row_height;
        }

        /// Keeps the active row inside the viewport.
        fn scroll_to_active(options: *const Options, memory: *Memory, visible_rows: u32) void {
            const window = visible_window(
                memory.scroll_y,
                options.row_height,
                options.viewport_height,
                options.row_count,
                0,
            );
            const row = memory.active.row;
            if (row < window.first) {
                memory.scroll_y = @as(f32, @floatFromInt(row)) * options.row_height;
            } else if (visible_rows > 0 and row >= window.first +| visible_rows) {
                const first = row + 1 - visible_rows;
                memory.scroll_y = @as(f32, @floatFromInt(first)) * options.row_height;
            }
        }

        fn scroll_by_wheel(
            ui: *ymui.Context,
            options: *const Options,
            memory: *Memory,
            visible_rows: u32,
        ) void {
            const max_scroll = max_scroll_y(options, visible_rows);
            for (ui.frame_events()) |*event| {
                if (event.handled) continue;
                switch (event.data) {
                    .wheel => |wheel| {
                        ui.handle(event, @src());
                        if (!std.math.isFinite(wheel.delta.y)) continue;
                        const rows = @round(-wheel.delta.y);
                        memory.scroll_y += rows * options.row_height;
                        memory.scroll_y = std.math.clamp(memory.scroll_y, 0, max_scroll);
                    },
                    else => {},
                }
            }
        }

        fn handle_body_keys(
            ui: *ymui.Context,
            options: *const Options,
            memory: *Memory,
            visible_rows: u32,
        ) Response {
            var response: Response = .none;
            for (ui.frame_events()) |*event| {
                if (event.handled) continue;
                const key = switch (event.data) {
                    .key => |key| key,
                    else => continue,
                };
                const nav_key: ?grid_nav.GridKey = switch (key.code) {
                    .up => .up,
                    .down => .down,
                    .left => .left,
                    .right => .right,
                    .home => if (key.mods.ctrl) .grid_start else .row_start,
                    .end => if (key.mods.ctrl) .grid_end else .row_end,
                    .page_up => .page_up,
                    .page_down => .page_down,
                    else => null,
                };
                if (nav_key) |nav| {
                    ui.handle(event, @src());
                    var nav_state: grid_nav.GridNav = .{
                        .rows = options.row_count,
                        .cols = memory.layout.count,
                        .active = memory.active,
                        .page_rows = @max(visible_rows, 1),
                    };
                    _ = nav_state.handle(nav);
                    memory.active = nav_state.active;
                    scroll_to_active(options, memory, visible_rows);
                    continue;
                }
                switch (key.code) {
                    .enter => {
                        ui.handle(event, @src());
                        response = .{ .activated = .{
                            .row = data_row_of(options, memory.active.row),
                            .column = memory.layout.order[memory.active.col],
                        } };
                    },
                    .codepoint => if (key.codepoint == ' ') {
                        ui.handle(event, @src());
                        response = select_row(options, memory, memory.active.row);
                    },
                    else => {},
                }
            }
            return response;
        }

        /// Alt+Left or Alt+Right on a focused header: the visual place to move the column to.
        fn take_reorder_key(ui: *ymui.Context, visual: u32, count: u32) ?u32 {
            for (ui.frame_events()) |*event| {
                if (event.handled) continue;
                const key = switch (event.data) {
                    .key => |key| key,
                    else => continue,
                };
                if (!key.mods.alt) continue;
                switch (key.code) {
                    .left => if (visual > 0) {
                        ui.handle(event, @src());
                        return visual - 1;
                    },
                    .right => if (visual + 1 < count) {
                        ui.handle(event, @src());
                        return visual + 1;
                    },
                    else => {},
                }
            }
            return null;
        }

        fn resolve(
            cx: *Cx,
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.DataGridRecipe,
                &cx.theme.data_grid,
                &cx.theme.recipes.data_grid,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}

test "titan: data grid window is O(1) and clamps at both ends of 100000 rows" {
    const rows: u32 = 100_000;
    const equal = std.testing.expectEqual;
    try equal(Window{ .first = 0, .end = 10 }, visible_window(0, 24, 240, rows, 0));
    try equal(Window{ .first = 0, .end = 12 }, visible_window(0, 24, 240, rows, 2));
    try equal(Window{ .first = 500, .end = 511 }, visible_window(12_000, 24, 250, rows, 0));
    const last = visible_window(24 * 99_995, 24, 240, rows, 4);
    try std.testing.expectEqual(Window{ .first = 99_995, .end = rows }, last);
    const past = visible_window(1e9, 24, 240, rows, 0);
    try std.testing.expectEqual(rows - 1, past.first);
    try std.testing.expectEqual(Window{ .first = 0, .end = 0 }, visible_window(0, 24, 240, 0, 2));
    try std.testing.expectEqual(Window{ .first = 0, .end = 3 }, visible_window(-50, 24, 240, 3, 2));
    const nan = std.math.nan(f32);
    try equal(Window{ .first = 0, .end = 10 }, visible_window(nan, 24, 240, rows, 0));
    // A count near 2^32 does not round past maxInt(u32).
    const most = std.math.maxInt(u32);
    try equal(Window{ .first = most - 1, .end = most }, visible_window(1e30, 24, 240, most, 0));
}

test "titan: data grid columns clamp their width and move without row data" {
    const columns = [_]Column{
        .{ .title = "Name", .width = 10, .min_width = 40, .max_width = 200 },
        .{ .title = "Size", .width = 80 },
        .{ .title = "Kind", .width = 900, .max_width = 300 },
    };
    var layout: ColumnLayout = .init(&columns);
    try std.testing.expectEqualSlices(f32, &.{ 40, 80, 300 }, layout.widths[0..3]);
    try std.testing.expectEqual(200, layout.resize(&columns, 0, 500));
    try std.testing.expectEqual(40, layout.resize(&columns, 0, -20));
    try std.testing.expectEqual(40, layout.resize(&columns, 0, std.math.inf(f32)));
    layout.move(0, 2);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 0 }, layout.order[0..3]);
    layout.move(2, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, layout.order[0..3]);
    layout.move(1, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, layout.order[0..3]);
    try std.testing.expectEqual(420, layout.total_width());
}

test "titan: data grid sort cycles and sorts a row index array in place" {
    var state: SortState = .{};
    state = state.toggled(1);
    try std.testing.expectEqual(SortState{ .column = 1, .direction = .asc }, state);
    state = state.toggled(1);
    try std.testing.expectEqual(SortDirection.desc, state.direction);
    state = state.toggled(1);
    try std.testing.expectEqual(SortState{}, state);
    state = state.toggled(1).toggled(2);
    try std.testing.expectEqual(SortState{ .column = 2, .direction = .asc }, state);

    const Values = struct {
        values: []const i32,
        fn less(values: @This(), a: u32, b: u32) bool {
            return values.values[a] < values.values[b];
        }
    };
    const values = [_]i32{ 30, 10, 20 };
    var order: [3]u32 = undefined;
    sort_order(Values, .{ .values = &values }, &order, .asc);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0 }, &order);
    sort_order(Values, .{ .values = &values }, &order, .desc);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1 }, &order);
    sort_order(Values, .{ .values = &values }, &order, .none);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, &order);
}
