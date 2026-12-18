//! Combobox: a text input with a list of options under it. Typing filters the options by
//! prefix (or the caller passes the options it already filtered, for an async source that
//! reports `loading`), the arrow keys move the active option and skip disabled ones, Enter or a
//! press selects, and Escape or a second press on the input closes the list. The query and the
//! open state live in keyed state; the matches live in a frame-local array, so a frame does not
//! allocate.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const core = @import("../core.zig");
const ds = @import("../ds.zig");
/// The control errors and a limit of this component.
pub const Error = parts.Error || error{CapacityExceeded};
const catalog = @import("catalog.zig");
const positioner = @import("../base/positioner.zig");
const list_nav = @import("../base/list_nav.zig");
const dismiss = @import("../base/dismiss.zig");

/// The most options one combobox shows; more is `error.CapacityExceeded`.
pub const OPTIONS_MAX = 512;
/// The longest query in bytes; typed bytes over it are dropped.
pub const QUERY_BYTES_MAX = 128;

/// How the options are matched against the query.
pub const Filter = enum(u8) {
    /// Case-insensitive ASCII prefix of the label.
    prefix,
    /// The caller passes the options that match (a search that runs elsewhere).
    caller,
};

/// Writes the indices of the `labels` that start with `query` (ASCII case-insensitive) to
/// `out`, in order. Returns the count. `out` holds at least `labels.len` entries.
pub fn prefix_filter(labels: []const []const u8, query: []const u8, out: []u32) u32 {
    assert(out.len >= labels.len);
    var count: u32 = 0;
    for (labels, 0..) |label, index| {
        if (label.len < query.len) continue;
        if (!std.ascii.eqlIgnoreCase(label[0..query.len], query)) continue;
        out[count] = @intCast(index);
        count += 1;
    }
    assert(count <= labels.len);
    return count;
}

/// The kept state of one combobox.
pub const Memory = struct {
    query_bytes: [QUERY_BYTES_MAX]u8 = @splat(0),
    query_len: u32 = 0,
    open: bool = false,
    /// The active row among the matches.
    active: ?u32 = null,
    selected: ?u32 = null,
    popup: ymui.Id = .none,

    pub fn query(memory: *const Memory) []const u8 {
        return memory.query_bytes[0..memory.query_len];
    }

    /// Appends typed text; bytes over `QUERY_BYTES_MAX` are dropped at a codepoint boundary.
    pub fn append(memory: *Memory, text: []const u8) void {
        var take: usize = @min(text.len, QUERY_BYTES_MAX - memory.query_len);
        while (take > 0 and take < text.len and (text[take] & 0xc0) == 0x80) take -= 1;
        @memcpy(memory.query_bytes[memory.query_len..][0..take], text[0..take]);
        memory.query_len += @intCast(take);
        assert(memory.query_len <= QUERY_BYTES_MAX);
    }

    /// Removes the last codepoint. Returns false when the query is empty.
    pub fn delete_back(memory: *Memory) bool {
        if (memory.query_len == 0) return false;
        var end = memory.query_len - 1;
        while (end > 0 and (memory.query_bytes[end] & 0xc0) == 0x80) end -= 1;
        memory.query_len = end;
        return true;
    }

    pub fn set_query(memory: *Memory, text: []const u8) void {
        memory.query_len = 0;
        memory.append(text);
    }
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
pub fn Combobox(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.ComboboxPart;
        pub const Variant = catalog.ComboboxVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        /// The input is a text field with a choice list; the popup is a menu of items.
        pub const a11y_role: ymui.command.Semantic = .choice;
        pub const input_role: ymui.command.Semantic = .text_field;
        pub const listbox_role: ymui.command.Semantic = .menu;
        pub const option_role: ymui.command.Semantic = .list_item;
        pub const component_name = "combobox";

        pub const Response = union(enum) {
            none,
            /// The query after an edit; valid until the next frame.
            query_changed: []const u8,
            /// The index in `options` of the chosen option.
            selected: u32,
            opened,
            closed,
        };

        pub const Options = struct {
            /// The accessible name of the input.
            label: []const u8,
            options: []const []const u8,
            /// Empty, or one flag per option.
            disabled_options: []const bool = &.{},
            filter: Filter = .prefix,
            /// The caller still loads options: the list shows `loading_text`.
            loading: bool = false,
            placeholder: []const u8 = "",
            empty_text: []const u8 = "No results",
            loading_text: []const u8 = "Loading",
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            /// Rows that PageUp and PageDown move.
            page_size: u32 = 8,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) Error!Response {
            if (options.options.len > OPTIONS_MAX) return error.CapacityExceeded;
            assert(options.disabled_options.len == 0 or
                options.disabled_options.len == options.options.len);
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const ui = cx.core.ui;
            const id = try cx.core.make_id(src, options.key);
            const status = try HitStatus.read(ui, src, id, .field, disabled, true);
            const memory = try cx.core.state_at(Memory, id, 0, .{});

            var response: Response = .none;
            if (status.pressed()) {
                memory.open = !memory.open;
                response = if (memory.open) .opened else .closed;
            }
            var matches: [OPTIONS_MAX]u32 = undefined;
            var match_disabled: [OPTIONS_MAX]bool = undefined;
            var count = collect(&options, memory.query(), &matches, &match_disabled);
            if (status.focused and !disabled) {
                const key_response = handle_keys(
                    ui,
                    &options,
                    memory,
                    matches[0..count],
                    match_disabled[0..count],
                );
                if (key_response != .none) response = key_response;
                if (response == .query_changed) {
                    count = collect(&options, memory.query(), &matches, &match_disabled);
                    memory.active = first_enabled(match_disabled[0..count]);
                    response = .{ .query_changed = memory.query() };
                }
            }
            if (memory.active) |active| {
                if (active >= count) memory.active = first_enabled(match_disabled[0..count]);
            }

            const interaction: recipe.InteractionState = .{
                .hovered = status.hovered,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .disabled = disabled,
                .open = memory.open,
                .loading = options.loading,
            };
            const root = resolve(cx, variant, size, interaction, .root, &options.overrides);
            // `id` (the call site and key) names the input box; the root takes a key made from it.
            const root_id = try cx.core.open_part(@src(), .{ .number = @backingInt(id) }, &root);
            defer cx.core.close_box();
            cx.record(root_id, component_name, @tagName(variant), size, interaction, "root", &root);
            const input = resolve(cx, variant, size, interaction, .input, &options.overrides);
            {
                try cx.core.open_box(id, &input, .{
                    .semantic = input_role,
                    .accessible_label = options.label,
                    .tag = options.tag,
                    .state = interaction,
                });
                defer cx.core.close_box();
                cx.record(
                    id,
                    component_name,
                    @tagName(variant),
                    size,
                    interaction,
                    "input",
                    &input,
                );
                try cx.core.push_element_scope(id);
                defer cx.core.pop_element_scope(id);
                if (parts.slot_of(Cx, Part, &options.slots, .input)) |slot| {
                    try slot.invoke(cx, .{ .part = .input, .style = &input, .state = interaction });
                } else {
                    const shown = if (memory.query_len > 0) memory.query() else options.placeholder;
                    _ = try cx.core.text(@src(), .none, shown, &input);
                }
            }
            if (memory.open and !disabled) {
                try cx.core.push_element_scope(id);
                defer cx.core.pop_element_scope(id);
                const picked = try show_popup(
                    cx,
                    size,
                    variant,
                    &options,
                    memory,
                    id,
                    matches[0..count],
                    match_disabled[0..count],
                );
                if (picked) |index| {
                    cx.core.ui.refresh(@src());
                    response = select(memory, &options, index);
                }
            }
            return response;
        }

        fn collect(
            options: *const Options,
            query: []const u8,
            matches: *[OPTIONS_MAX]u32,
            match_disabled: *[OPTIONS_MAX]bool,
        ) u32 {
            const count: u32 = switch (options.filter) {
                .prefix => prefix_filter(options.options, query, matches),
                .caller => all: {
                    for (0..options.options.len) |index| matches[index] = @intCast(index);
                    break :all @intCast(options.options.len);
                },
            };
            for (matches[0..count], match_disabled[0..count]) |index, *flag| {
                flag.* = options.disabled_options.len > 0 and options.disabled_options[index];
            }
            return count;
        }

        fn first_enabled(match_disabled: []const bool) ?u32 {
            for (match_disabled, 0..) |flag, index| {
                if (!flag) return @intCast(index);
            }
            return null;
        }

        fn select(memory: *Memory, options: *const Options, index: u32) Response {
            assert(index < options.options.len);
            memory.selected = index;
            memory.set_query(options.options[index]);
            memory.open = false;
            return .{ .selected = index };
        }

        /// Reads the keys of the frame that no element took. `query_changed` carries a
        /// placeholder; the caller fills the query after it filters again.
        fn handle_keys(
            ui: *ymui.Context,
            options: *const Options,
            memory: *Memory,
            matches: []const u32,
            match_disabled: []const bool,
        ) Response {
            var response: Response = .none;
            for (ui.frame_events()) |*event| {
                if (event.handled) continue;
                const key = switch (event.data) {
                    .key => |key| key,
                    else => continue,
                };
                const nav_key: ?list_nav.ListKey = switch (key.code) {
                    .up => .previous,
                    .down => .next,
                    .home => .home,
                    .end => .end,
                    .page_up => .page_up,
                    .page_down => .page_down,
                    else => null,
                };
                if (nav_key) |nav| {
                    ui.handle(event, @src());
                    if (!memory.open) {
                        memory.open = true;
                        memory.active = first_enabled(match_disabled);
                        response = .opened;
                        continue;
                    }
                    var nav_state: list_nav.ListNav = .{
                        .count = @intCast(matches.len),
                        .active = memory.active,
                        .page_size = options.page_size,
                    };
                    _ = nav_state.handle(nav, match_disabled);
                    memory.active = nav_state.active;
                    continue;
                }
                switch (key.code) {
                    .enter => if (memory.open) {
                        ui.handle(event, @src());
                        if (memory.active) |active| {
                            if (active < matches.len and !match_disabled[active]) {
                                return select(memory, options, matches[active]);
                            }
                        }
                    },
                    .escape => if (memory.open) {
                        const reason = dismiss.check(
                            .{ .escape = true, .outside_press = false },
                            .{ .escape = true },
                        );
                        if (reason != .none) {
                            ui.handle(event, @src());
                            memory.open = false;
                            response = .closed;
                        }
                    },
                    .backspace => {
                        ui.handle(event, @src());
                        if (memory.delete_back()) {
                            memory.open = true;
                            response = .{ .query_changed = "" };
                        }
                    },
                    else => {
                        const typed = ui.event_text(key.text);
                        if (typed.len == 0 or key.mods.ctrl or key.mods.super) continue;
                        ui.handle(event, @src());
                        memory.append(typed);
                        memory.open = true;
                        response = .{ .query_changed = "" };
                    },
                }
            }
            return response;
        }

        /// The floating list under the input. Returns the option a press picked.
        fn show_popup(
            cx: *Cx,
            size: tokens.ControlSize,
            variant: Variant,
            options: *const Options,
            memory: *Memory,
            input_id: ymui.Id,
            matches: []const u32,
            match_disabled: []const bool,
        ) Error!?u32 {
            const ui = cx.core.ui;
            const base: recipe.InteractionState = .{ .open = true, .loading = options.loading };
            const popup = resolve(cx, variant, size, base, .popup, &options.overrides);
            const anchor = ui.box_of(input_id) orelse ymui.metrics.Rect{};
            const popup_size: positioner.Size = if (ui.box_of(memory.popup)) |box|
                .{ .w = box.width, .h = box.height }
            else
                .{ .w = anchor.width, .h = 0 };
            const placement = positioner.place(
                .{ .x = anchor.x, .y = anchor.y, .w = anchor.width, .h = anchor.height },
                popup_size,
                .{ .w = ui.metrics.size.width, .h = ui.metrics.size.height },
                .{ .side = .bottom, .@"align" = .start },
            );
            var card_style = popup;
            card_style.layout.min_width = .{ .px = anchor.width };
            const card = core.box_options(ui, &card_style, .{
                .semantic = listbox_role,
                .accessible_label = options.label,
                .state = base,
            });
            memory.popup = try ymui.layer.Overlay.new()
                .layer(.menu)
                .origin(.{ .x = placement.rect.x, .y = placement.rect.y })
                .card(card)
                .begin(ui, @src());
            defer ymui.layer.Overlay.end(ui);
            cx.record(memory.popup, component_name, @tagName(variant), size, base, "popup", &popup);
            if (parts.slot_of(Cx, Part, &options.slots, .popup)) |slot| {
                try slot.invoke(cx, .{ .part = .popup, .style = &popup, .state = base });
                return null;
            }
            if (options.loading or matches.len == 0) {
                const empty = resolve(cx, variant, size, base, .empty, &options.overrides);
                if (parts.slot_of(Cx, Part, &options.slots, .empty)) |slot| {
                    try slot.invoke(cx, .{ .part = .empty, .style = &empty, .state = base });
                } else {
                    const text = if (options.loading) options.loading_text else options.empty_text;
                    const empty_id = try cx.core.text(@src(), .none, text, &empty);
                    cx.record(
                        empty_id,
                        component_name,
                        @tagName(variant),
                        size,
                        base,
                        "empty",
                        &empty,
                    );
                }
                return null;
            }
            var picked: ?u32 = null;
            for (matches, match_disabled, 0..) |index, item_disabled, row| {
                const item_id = try cx.core.make_id(@src(), .{ .number = index });
                const item_status = try cx.core.interact(@src(), item_id, item_disabled);
                if (item_status.pressed()) picked = index;
                const state: recipe.InteractionState = .{
                    .hovered = item_status.hovered,
                    .active = item_status.active,
                    .selected = memory.active == @as(u32, @intCast(row)),
                    .disabled = item_disabled,
                };
                const item = resolve(cx, variant, size, state, .item, &options.overrides);
                try cx.core.open_box(item_id, &item, .{
                    .semantic = option_role,
                    .accessible_label = options.options[index],
                    .state = state,
                });
                defer cx.core.close_box();
                cx.record(item_id, component_name, @tagName(variant), size, state, "item", &item);
                if (parts.slot_of(Cx, Part, &options.slots, .item)) |slot| {
                    try slot.invoke(cx, .{ .part = .item, .style = &item, .state = state });
                } else {
                    const label = options.options[index];
                    _ = try cx.core.text(@src(), .{ .number = index }, label, &item);
                }
            }
            return picked;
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
                Spec.ComboboxRecipe,
                &cx.theme.combobox,
                &cx.theme.recipes.combobox,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}

test "titan: combobox prefix filter matches case-insensitive prefixes in order" {
    const labels = [_][]const u8{ "Apple", "apricot", "Banana", "avocado", "Ap" };
    var out: [labels.len]u32 = undefined;
    const count = prefix_filter(&labels, "AP", &out);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 4 }, out[0..count]);
    try std.testing.expectEqual(5, prefix_filter(&labels, "", &out));
    try std.testing.expectEqual(0, prefix_filter(&labels, "cherry", &out));
}

test "titan: combobox query keeps whole codepoints at the byte limit" {
    var memory: Memory = .{};
    memory.append("ab");
    memory.append("\u{e9}");
    try std.testing.expectEqualStrings("ab\u{e9}", memory.query());
    try std.testing.expect(memory.delete_back());
    try std.testing.expectEqualStrings("ab", memory.query());
    const long: [QUERY_BYTES_MAX + 8]u8 = @splat('x');
    memory.append(&long);
    try std.testing.expectEqual(QUERY_BYTES_MAX, memory.query_len);
}
