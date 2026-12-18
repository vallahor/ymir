//! AppMenuBar: the top menu bar of an app (File, Edit, View, ...). A press on a title opens its
//! menu; while one is open, the pointer over another title opens that one. F10 makes the bar
//! active from the keyboard and Alt with the first letter of a title opens that menu. Left and
//! Right move between titles, Down, Enter or Space open the highlighted one, Up and Down move
//! over the items (separators and disabled items are skipped), Enter picks the active item,
//! Escape closes the menu and then the bar, and a press outside closes it. Each item can show
//! a shortcut hint and a check mark. `describe` turns the same menus into a flat list that a
//! platform layer copies into the native menu bar of macOS, Windows or Linux.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const core = @import("../core.zig");
const ds = @import("../ds.zig");
const catalog = @import("../controls/catalog.zig");
const list_nav = @import("../base/list_nav.zig");
const dismiss = @import("../base/dismiss.zig");

pub const MENUS_MAX: u32 = 16;
pub const ITEMS_MAX: u32 = 64;

pub const Error = parts.Error || error{CapacityExceeded};

pub const ItemKind = enum(u8) { action, check, separator };

pub const MenuItem = struct {
    label: []const u8 = "",
    /// The app command the item runs, given back in `MenuBarResponse.activated`.
    command: u32 = 0,
    /// A hint such as "Ctrl+S"; the app's key map runs the shortcut, not the menu.
    shortcut: []const u8 = "",
    kind: ItemKind = .action,
    disabled: bool = false,
    checked: bool = false,

    fn takes_focus(item: *const MenuItem) bool {
        return item.kind != .separator and !item.disabled;
    }
};

pub const Menu = struct {
    label: []const u8,
    items: []const MenuItem,
    disabled: bool = false,
};

/// One entry of the native menu bar: a menu title (`item == null`) or an item of `menu`.
pub const MenuDescriptor = struct {
    pub const Kind = enum(u8) { title, action, check, separator };

    menu: u32,
    item: ?u32,
    kind: Kind,
    label: []const u8,
    shortcut: []const u8,
    command: u32,
    enabled: bool,
    checked: bool,
};

/// Writes the menus as native entries into `out`: each title, then its items in order.
pub fn describe(
    menus: []const Menu,
    out: []MenuDescriptor,
) error{CapacityExceeded}![]MenuDescriptor {
    var total: usize = 0;
    for (menus) |menu| total += 1 + menu.items.len;
    if (total > out.len) return error.CapacityExceeded;
    var len: usize = 0;
    for (menus, 0..) |menu, menu_index| {
        out[len] = .{
            .menu = @intCast(menu_index),
            .item = null,
            .kind = .title,
            .label = menu.label,
            .shortcut = "",
            .command = 0,
            .enabled = !menu.disabled,
            .checked = false,
        };
        len += 1;
        for (menu.items, 0..) |item, item_index| {
            out[len] = .{
                .menu = @intCast(menu_index),
                .item = @intCast(item_index),
                .kind = switch (item.kind) {
                    .action => .action,
                    .check => .check,
                    .separator => .separator,
                },
                .label = item.label,
                .shortcut = item.shortcut,
                .command = item.command,
                .enabled = !menu.disabled and !item.disabled,
                .checked = item.kind == .check and item.checked,
            };
            len += 1;
        }
    }
    assert(len == total);
    return out[0..len];
}

pub const Activated = struct {
    menu: u32,
    item: u32,
    command: u32,
};

pub const MenuBarResponse = union(enum) {
    none,
    opened: u32,
    closed,
    activated: Activated,
};

/// The bar state across frames.
pub const Memory = struct {
    /// The bar takes keys: a menu is open or F10 made it active.
    active: bool = false,
    open: ?u32 = null,
    /// The highlighted title.
    title: u32 = 0,
    /// The active item of the open menu.
    item: ?u32 = null,
    title_ids: [MENUS_MAX]ymui.Id = @splat(.none),
    popup_id: ymui.Id = .none,
};

/// A key the bar reads, decoded once from the event.
const Command = union(enum) {
    toggle_bar,
    mnemonic: u21,
    previous_title,
    next_title,
    previous_item,
    next_item,
    first_item,
    last_item,
    pick,
    escape,
};

fn decode(key: ymui.event.Key) ?Command {
    if (key.code == .f10 and !key.mods.ctrl and !key.mods.super) return .toggle_bar;
    if (key.code == .codepoint and key.mods.alt and !key.mods.ctrl and !key.mods.super) {
        return .{ .mnemonic = key.codepoint };
    }
    if (key.mods.alt or key.mods.ctrl or key.mods.super) return null;
    return switch (key.code) {
        .left => .previous_title,
        .right => .next_title,
        .up => .previous_item,
        .down => .next_item,
        .home => .first_item,
        .end => .last_item,
        .enter => .pick,
        .escape => .escape,
        .codepoint => if (key.codepoint == ' ') .pick else null,
        else => null,
    };
}

/// The first enabled item of `menu` from `start` in `direction`; null when there is none.
fn step_item(menu: *const Menu, current: ?u32, key: list_nav.ListKey) ?u32 {
    const count: u32 = @intCast(@min(menu.items.len, ITEMS_MAX));
    if (count == 0) return null;
    var skip: [ITEMS_MAX]bool = undefined;
    var any = false;
    for (menu.items[0..count], 0..) |*item, index| {
        skip[index] = !item.takes_focus();
        if (item.takes_focus()) any = true;
    }
    if (!any) return null;
    var nav: list_nav.ListNav = .{ .count = count, .active = current, .wrap = true };
    _ = nav.handle(key, skip[0..count]);
    return nav.active;
}

fn step_title(menus: []const Menu, current: u32, forward: bool) u32 {
    const count: u32 = @intCast(@min(menus.len, MENUS_MAX));
    assert(count > 0);
    var title = current;
    for (0..count) |_| {
        title = if (forward) (title + 1) % count else (title + count - 1) % count;
        if (!menus[title].disabled) return title;
    }
    return current;
}

fn mnemonic_title(menus: []const Menu, codepoint: u21) ?u32 {
    if (codepoint > 0x7f) return null;
    const wanted = std.ascii.toLower(@intCast(codepoint));
    for (menus[0..@min(menus.len, MENUS_MAX)], 0..) |menu, index| {
        if (menu.disabled or menu.label.len == 0) continue;
        if (std.ascii.toLower(menu.label[0]) == wanted) return @intCast(index);
    }
    return null;
}

/// Opens menu `title` with its first enabled item active.
fn open_menu(memory: *Memory, menus: []const Menu, title: u32) MenuBarResponse {
    memory.active = true;
    memory.title = title;
    memory.open = title;
    memory.item = step_item(&menus[title], null, .home);
    return .{ .opened = title };
}

fn close_all(memory: *Memory) MenuBarResponse {
    const was_open = memory.open != null or memory.active;
    memory.active = false;
    memory.open = null;
    memory.item = null;
    return if (was_open) .closed else .none;
}
fn any_enabled(menus: []const Menu) bool {
    for (menus[0..@min(menus.len, MENUS_MAX)]) |menu| {
        if (!menu.disabled) return true;
    }
    return false;
}

/// Keeps the stored indices inside `menus`, which can shrink or disable entries across frames.
fn reconcile(memory: *Memory, menus: []const Menu) void {
    const count: u32 = @intCast(@min(menus.len, MENUS_MAX));
    if (count == 0 or !any_enabled(menus)) {
        _ = close_all(memory);
        memory.title = 0;
        return;
    }
    if (memory.title >= count) memory.title = count - 1;
    if (menus[memory.title].disabled) memory.title = step_title(menus, memory.title, true);
    assert(!menus[memory.title].disabled);
    if (memory.open) |open| {
        if (open >= count or menus[open].disabled) {
            memory.open = null;
            memory.item = null;
        }
    }
    const open = memory.open orelse {
        memory.item = null;
        return;
    };
    const item = memory.item orelse return;
    const items = menus[open].items;
    if (item >= items.len or !items[item].takes_focus()) memory.item = null;
}

/// What one key command does to the bar.
fn apply(memory: *Memory, menus: []const Menu, command: Command) ?MenuBarResponse {
    switch (command) {
        .toggle_bar => {
            if (memory.active) return close_all(memory);
            if (!any_enabled(menus)) return null;
            memory.active = true;
            memory.title = step_title(menus, @intCast(menus.len - 1), true);
            return .none;
        },
        .mnemonic => |codepoint| {
            const title = mnemonic_title(menus, codepoint) orelse return null;
            return open_menu(memory, menus, title);
        },
        else => {},
    }
    if (!memory.active) return null;
    switch (command) {
        .toggle_bar, .mnemonic => unreachable,
        .previous_title, .next_title => {
            const title = step_title(menus, memory.title, command == .next_title);
            if (memory.open != null) return open_menu(memory, menus, title);
            memory.title = title;
            return .none;
        },
        .previous_item, .next_item, .first_item, .last_item => {
            const open = memory.open orelse {
                if (command == .next_item) return open_menu(memory, menus, memory.title);
                return .none;
            };
            const key: list_nav.ListKey = switch (command) {
                .previous_item => .previous,
                .next_item => .next,
                .first_item => .home,
                .last_item => .end,
                else => unreachable,
            };
            memory.item = step_item(&menus[open], memory.item, key);
            return .none;
        },
        .pick => {
            const open = memory.open orelse return open_menu(memory, menus, memory.title);
            const item = memory.item orelse return .none;
            const picked = menus[open].items[item];
            if (!picked.takes_focus()) return .none;
            _ = close_all(memory);
            return .{ .activated = .{ .menu = open, .item = item, .command = picked.command } };
        },
        .escape => {
            if (memory.open != null) {
                memory.open = null;
                memory.item = null;
                return .closed;
            }
            return close_all(memory);
        },
    }
}

pub fn AppMenuBar(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.AppMenuBarPart;
        pub const Variant = catalog.AppMenuBarVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        /// The bar and each open menu; ymui has no menu bar role, a bar is a menu of titles.
        pub const a11y_role: ymui.command.Semantic = .menu;
        pub const item_role: ymui.command.Semantic = .menu_item;
        pub const component_name = "app_menu_bar";
        pub const Response = MenuBarResponse;

        pub const Options = struct {
            label: []const u8 = "Menu bar",
            menus: []const Menu,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        const Look = struct {
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) Error!MenuBarResponse {
            if (options.menus.len > MENUS_MAX) return error.CapacityExceeded;
            for (options.menus) |menu| {
                if (menu.items.len > ITEMS_MAX) return error.CapacityExceeded;
            }
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const ui = cx.core.ui;
            const id = try cx.core.make_id(src, options.key);
            const memory = try cx.core.state_at(Memory, id, 0, .{});
            reconcile(memory, options.menus);
            var response: MenuBarResponse = .none;
            if (disabled or options.menus.len == 0) {
                response = close_all(memory);
            } else {
                response = take_keys(ui, memory, options.menus);
                if (memory.open != null and pressed_outside(ui, id, memory)) {
                    response = close_all(memory);
                }
            }

            const interaction: recipe.InteractionState = .{
                .disabled = disabled,
                .open = memory.open != null,
                .focused = memory.active,
            };
            const look: Look = .{ .variant = variant, .size = size, .interaction = interaction };
            const root = resolve(cx, look, interaction, .root, &options.overrides);
            try cx.core.open_box(id, &root, .{
                .semantic = a11y_role,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            defer cx.core.close_box();
            record(cx, look, id, interaction, "root", &root);
            try cx.core.push_element_scope(id);
            defer cx.core.pop_element_scope(id);

            for (options.menus, 0..) |*menu, index| {
                const title: u32 = @intCast(index);
                const title_response = try draw_title(cx, look, &options, memory, menu, title);
                if (title_response != .none) response = title_response;
            }
            if (memory.open) |open| {
                const popup_response = try draw_popup(cx, look, &options, memory, open);
                if (popup_response != .none) response = popup_response;
            }
            return response;
        }

        fn draw_title(
            cx: *Cx,
            look: Look,
            options: *const Options,
            memory: *Memory,
            menu: *const Menu,
            title: u32,
        ) Error!MenuBarResponse {
            const title_id = try cx.core.make_id(@src(), .{ .number = title });
            memory.title_ids[title] = title_id;
            const inert = look.interaction.disabled or menu.disabled;
            const status = try cx.core.interact(@src(), title_id, inert);
            var response: MenuBarResponse = .none;
            if (status.pressed()) {
                if (memory.open == title) {
                    response = close_all(memory);
                } else {
                    response = open_menu(memory, options.menus, title);
                }
            } else if (status.hovered and memory.open != null and memory.open != title) {
                response = open_menu(memory, options.menus, title);
            }
            // The root and the titles before this one were drawn with the old open menu.
            if (response != .none) cx.core.ui.refresh(@src());
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .focused = status.focused,
                .focus_visible = status.focus_visible or (memory.active and memory.title == title),
                .disabled = inert,
                .open = memory.open == title,
                .selected = memory.active and memory.title == title,
            };
            const style = resolve(cx, look, state, .title, &options.overrides);
            try cx.core.open_box(title_id, &style, .{
                .semantic = item_role,
                .accessible_label = menu.label,
                .state = state,
            });
            defer cx.core.close_box();
            record(cx, look, title_id, state, "title", &style);
            if (parts.slot_of(Cx, Part, &options.slots, .title)) |slot| {
                try slot.invoke(cx, .{ .part = .title, .style = &style, .state = state });
            } else {
                _ = try cx.core.text(@src(), .none, menu.label, &style);
            }
            return response;
        }

        fn draw_popup(
            cx: *Cx,
            look: Look,
            options: *const Options,
            memory: *Memory,
            open: u32,
        ) Error!MenuBarResponse {
            const ui = cx.core.ui;
            const menu = &options.menus[open];
            var origin: ymui.event.Point = .{ .x = 0, .y = 0 };
            if (ui.box_of(memory.title_ids[open])) |box| {
                origin = .{ .x = box.x, .y = box.y + box.height };
            }
            var popup_state = look.interaction;
            popup_state.open = true;
            const popup = resolve(cx, look, popup_state, .popup, &options.overrides);
            var card = core.box_options(ui, &popup, .{
                .semantic = a11y_role,
                .accessible_label = menu.label,
                .state = popup_state,
            });
            card.key = .{ .number = open };
            const popup_id = try ymui.layer.Overlay.new()
                .layer(.menu)
                .origin(.{ .x = origin.x, .y = origin.y })
                .card(card)
                .begin(ui, @src());
            defer ymui.layer.Overlay.end(ui);
            memory.popup_id = popup_id;
            record(cx, look, popup_id, popup_state, "popup", &popup);
            try cx.core.push_element_scope(popup_id);
            defer cx.core.pop_element_scope(popup_id);
            var response: MenuBarResponse = .none;
            for (menu.items, 0..) |*item, index| {
                const item_index: u32 = @intCast(index);
                const item_response =
                    try draw_item(cx, look, options, memory, open, item, item_index);
                if (item_response != .none) response = item_response;
            }
            return response;
        }

        fn draw_item(
            cx: *Cx,
            look: Look,
            options: *const Options,
            memory: *Memory,
            open: u32,
            item: *const MenuItem,
            index: u32,
        ) Error!MenuBarResponse {
            if (item.kind == .separator) {
                const style = resolve(cx, look, look.interaction, .separator, &options.overrides);
                const separator_id = try cx.core.open_part(@src(), .{ .number = index }, &style);
                cx.core.close_box();
                record(cx, look, separator_id, look.interaction, "separator", &style);
                return .none;
            }
            const item_id = try cx.core.make_id(@src(), .{ .number = index });
            const status = try cx.core.interact(@src(), item_id, item.disabled);
            var response: MenuBarResponse = .none;
            if (status.hovered and !item.disabled and memory.item != index) {
                memory.item = index;
                // The items before this one were drawn with the old active item.
                cx.core.ui.refresh(@src());
            }
            if (status.pressed() and !item.disabled) {
                _ = close_all(memory);
                // The menu was drawn open this frame.
                cx.core.ui.refresh(@src());
                response = .{ .activated = .{
                    .menu = open,
                    .item = index,
                    .command = item.command,
                } };
            }
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .focused = status.focused,
                .focus_visible = memory.item == index,
                .selected = memory.item == index,
                .disabled = item.disabled,
                .checked = item.kind == .check and item.checked,
            };
            const style = resolve(cx, look, state, .item, &options.overrides);
            try cx.core.open_box(item_id, &style, .{
                .semantic = item_role,
                .accessible_label = item.label,
                .state = state,
            });
            defer cx.core.close_box();
            record(cx, look, item_id, state, "item", &style);
            if (parts.slot_of(Cx, Part, &options.slots, .item)) |slot| {
                try slot.invoke(cx, .{ .part = .item, .style = &style, .state = state });
                return response;
            }
            if (item.kind == .check) {
                const check = resolve(cx, look, state, .check, &options.overrides);
                const mark = if (item.checked) "✓" else " ";
                const check_id = try cx.core.text(@src(), .none, mark, &check);
                record(cx, look, check_id, state, "check", &check);
            }
            _ = try cx.core.text(@src(), .none, item.label, &style);
            if (item.shortcut.len > 0) {
                const shortcut = resolve(cx, look, state, .shortcut, &options.overrides);
                const shortcut_id = try cx.core.text(@src(), .none, item.shortcut, &shortcut);
                record(cx, look, shortcut_id, state, "shortcut", &shortcut);
            }
            return response;
        }

        fn record(
            cx: *Cx,
            look: Look,
            id: ymui.Id,
            interaction: recipe.InteractionState,
            part: []const u8,
            style: *const recipe.ResolvedStyle,
        ) void {
            const variant = @tagName(look.variant);
            cx.record(id, component_name, variant, look.size, interaction, part, style);
        }

        fn resolve(
            cx: *Cx,
            look: Look,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.AppMenuBarRecipe,
                &cx.theme.app_menu_bar,
                &cx.theme.recipes.app_menu_bar,
                look.variant,
                look.size,
                interaction,
                part,
                caller,
            );
        }
    };
}

fn take_keys(ui: *ymui.Context, memory: *Memory, menus: []const Menu) MenuBarResponse {
    var response: MenuBarResponse = .none;
    for (ui.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        const command = decode(key) orelse continue;
        const result = apply(memory, menus, command) orelse continue;
        ui.handle(event, @src());
        if (result != .none) response = result;
    }
    return response;
}

/// A pointer press this frame outside the bar and its open menu.
fn pressed_outside(ui: *ymui.Context, id: ymui.Id, memory: *const Memory) bool {
    for (ui.frame_events()) |*event| {
        if (event.handled) continue;
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.action != .press) continue;
        const in_bar = if (ui.box_of(id)) |box| box.contains(mouse.position) else false;
        const popup_box = ui.box_of(memory.popup_id);
        const in_popup = if (popup_box) |box| box.contains(mouse.position) else false;
        const outside: dismiss.DismissInput = .{ .pointer_down_outside = !in_bar and !in_popup };
        const reason = dismiss.check(.{ .escape = false }, outside);
        if (reason == .outside_press) return true;
    }
    return false;
}

const testing = std.testing;

const test_menus = [_]Menu{
    .{ .label = "File", .items = &.{
        .{ .label = "New", .command = 1, .shortcut = "Ctrl+N" },
        .{ .kind = .separator },
        .{ .label = "Save", .command = 2, .disabled = true },
        .{ .label = "Quit", .command = 3 },
    } },
    .{ .label = "Edit", .items = &.{.{ .label = "Undo", .command = 4 }} },
    .{ .label = "View", .items = &.{
        .{ .label = "Wrap", .command = 5, .kind = .check, .checked = true },
    } },
};

test "titan: app menu bar keys open, move, skip and pick items" {
    var memory: Memory = .{};
    try testing.expectEqual(null, apply(&memory, &test_menus, .next_title));
    try testing.expectEqual(MenuBarResponse.none, apply(&memory, &test_menus, .toggle_bar).?);
    try testing.expect(memory.active);
    try testing.expectEqual(0, memory.title);
    const opened: MenuBarResponse = .{ .opened = 0 };
    try testing.expectEqual(opened, apply(&memory, &test_menus, .next_item).?);
    try testing.expectEqual(0, memory.item);
    // Down skips the separator and the disabled item.
    _ = apply(&memory, &test_menus, .next_item);
    try testing.expectEqual(3, memory.item);
    const picked = apply(&memory, &test_menus, .pick).?;
    try testing.expectEqual(Activated{ .menu = 0, .item = 3, .command = 3 }, picked.activated);
    try testing.expect(!memory.active);
    // Alt+E opens Edit; Right moves to View; Left wraps back; Escape closes then leaves.
    const edit_menu: MenuBarResponse = .{ .opened = 1 };
    try testing.expectEqual(edit_menu, apply(&memory, &test_menus, .{ .mnemonic = 'e' }).?);
    const view_menu: MenuBarResponse = .{ .opened = 2 };
    try testing.expectEqual(view_menu, apply(&memory, &test_menus, .next_title).?);
    try testing.expectEqual(opened, apply(&memory, &test_menus, .next_title).?);
    try testing.expectEqual(MenuBarResponse.closed, apply(&memory, &test_menus, .escape).?);
    try testing.expect(memory.active);
    try testing.expectEqual(MenuBarResponse.closed, apply(&memory, &test_menus, .escape).?);
    try testing.expect(!memory.active);
    try testing.expectEqual(null, apply(&memory, &test_menus, .{ .mnemonic = 'z' }));
}

test "titan: app menu bar keeps its indices inside menus that shrink or turn off" {
    var memory: Memory = .{};
    _ = apply(&memory, &test_menus, .{ .mnemonic = 'v' });
    try testing.expectEqual(2, memory.open);
    try testing.expectEqual(0, memory.item);
    // The open View menu leaves the list: the bar closes it and keeps a title that exists.
    reconcile(&memory, test_menus[0..1]);
    try testing.expectEqual(null, memory.open);
    try testing.expectEqual(null, memory.item);
    try testing.expectEqual(0, memory.title);
    const reopened: MenuBarResponse = .{ .opened = 0 };
    try testing.expectEqual(reopened, apply(&memory, test_menus[0..1], .next_item).?);
    // With every menu off, F10 makes nothing active and Down opens nothing.
    const off = [_]Menu{.{ .label = "File", .disabled = true, .items = test_menus[0].items }};
    reconcile(&memory, &off);
    try testing.expect(!memory.active);
    try testing.expectEqual(null, apply(&memory, &off, .toggle_bar));
    try testing.expectEqual(null, apply(&memory, &off, .next_item));
    try testing.expectEqual(null, apply(&memory, &off, .pick));
}
test "titan: app menu bar describes its menus for a native menu bar" {
    var out: [9]MenuDescriptor = undefined;
    const entries = try describe(&test_menus, &out);
    try testing.expectEqual(9, entries.len);
    try testing.expectEqual(MenuDescriptor.Kind.title, entries[0].kind);
    try testing.expectEqualStrings("Ctrl+N", entries[1].shortcut);
    try testing.expectEqual(MenuDescriptor.Kind.separator, entries[2].kind);
    try testing.expect(!entries[3].enabled);
    try testing.expect(entries[8].checked);
    try testing.expectEqual(2, entries[8].menu);
    try testing.expectError(error.CapacityExceeded, describe(&test_menus, out[0..8]));
}
