//! The controls of a Settings page that the ymui kit does not hold: a note, a stepper, a text
//! button and a select field with its list. The page column, the section header and the row
//! are the kit's `PageColumn`, `SectionHeader` and `SettingsRow`.

const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Id = ymui.Id;
const Key = ymui.id.Key;
const BoxOptions = ymui.element.BoxOptions;
const Source = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const PAGE_WIDTH_MAX = ymui.components.SettingsRow.PAGE_WIDTH_MAX;
/// The width of a value field (fonts, voice model, worker profiles, skills).
pub const VALUE_FIELD_WIDTH: f32 = 240;
/// Minimum width of a value field on a narrow page.
pub const VALUE_FIELD_WIDTH_MIN: f32 = 80;
/// The width of a select field.
pub const SELECT_WIDTH: f32 = 150;
/// Duration a jumped-to settings row stays highlighted after search navigation.
pub const FLASH_MS: u64 = 1600;

/// Fit a value field to the available page width (reference: src/gui/app_settings.odin:36).
pub fn field_width(ctx: *const Context, page_width: f32) f32 {
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
    const min_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH_MIN * scale else 12;
    const target_w = if (ctx.metrics.unit == .pixel) VALUE_FIELD_WIDTH * scale else 24;
    return @max(@min(target_w, page_width), min_w);
}

const LIST_ROWS_MAX: u32 = 10;

/// A length in logical pixels in the frame's unit; `cells`: the length in a cell frame.
pub fn px(ctx: *const Context, pixels: f32, cells: f32) f32 {
    return ctx.metrics.px(pixels, cells);
}

pub const NoteOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    color: ymui.command.ColorToken = .muted,
    indent: f32 = 0,
    gap_bottom: f32 = 6,
};

/// Small wrapped text across the settings page (reference: src/gui/app_settings.odin:135).
pub fn note(ctx: *Context, src: Source, text: []const u8, options: NoteOptions) Error!void {
    const id = try ctx.make_id(src, options.key);
    try ymui.element.box_open_exact(ctx, id, .{
        .tag = options.tag,
        .width = .grow,
    }, .{
        .left = ctx.metrics.px_u16(options.indent, options.indent),
        .top = ctx.metrics.px_u16(4, 0),
        .bottom = ctx.metrics.px_u16(options.gap_bottom, 0),
    });
    _ = try ymui.label(ctx, @src(), text, .{
        .role = .small,
        .color = options.color,
    });
    ctx.close();
}

pub const StepperOptions = struct {
    key: Key = .none,
    less_tag: []const u8 = "",
    more_tag: []const u8 = "",
    less_label: []const u8 = "Decrease",
    more_label: []const u8 = "Increase",
};

/// Bounded decrease/increase stepper control (reference: src/gui/app_settings.odin:144).
pub fn stepper(
    ctx: *Context,
    src: Source,
    value_text: []const u8,
    can_down: bool,
    can_up: bool,
    options: StepperOptions,
) Error!i8 {
    _ = try ymui.row_begin(ctx, src, .{
        .key = options.key,
        .gap = .sm,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    const less = try ymui.IconButton.button(ctx, @src(), .chevron_down, .{
        .size = .medium,
        .tag = options.less_tag,
        .accessible_label = options.less_label,
        .tooltip_text = options.less_label,
        .disabled = !can_down,
    });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = px(ctx, 64, 6) },
        .height = .{ .fixed = px(ctx, 28, 1) },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), value_text, .{ .wrap = .none });
    ymui.box_end(ctx);
    const more = try ymui.IconButton.button(ctx, @src(), .chevron_up, .{
        .size = .medium,
        .tag = options.more_tag,
        .accessible_label = options.more_label,
        .tooltip_text = options.more_label,
        .disabled = !can_up,
    });
    if (less) return -1;
    if (more) return 1;
    return 0;
}

pub const TextButton = struct {
    key: Key = .none,
    tag: []const u8,
    kind: enum { action, profile } = .action,
    size: ymui.metrics.ControlSize = .medium,
    style: ymui.style.StyleId = .subtle,
    on: bool = false,
    disabled: bool = false,
};

/// Measure the complete label in the same font it draws with. Both sides use one inset.
pub fn text_button(
    ctx: *Context,
    src: Source,
    text: []const u8,
    options: TextButton,
) Error!bool {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    const hit = try ymui.element.interact(ctx, src, id, .{ .disabled = options.disabled });
    const states = hit.states(options.on, options.disabled);
    const resolved = try ymui.element.resolve_hover(ctx, src, id, options.style, states);
    const pixel = ctx.metrics.unit == .pixel;
    const padding: ymui.metrics.Space = if (pixel) switch (options.kind) {
        .action => .lg,
        .profile => .row_gap,
    } else .xs;
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .width = .fit,
        .height = if (pixel) .{ .fixed = ctx.metrics.control_height(options.size) } else .fit,
        .padding_x = padding,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ymui.box_end(ctx);
    _ = try ymui.label(ctx, src, text, .{
        .color = resolved.text(),
        .mods = resolved.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
    return hit.fired();
}

/// The open list of the select fields of a page: at most one shows.
pub const Select = struct {
    pub const FILTER_BYTES_MAX = 64;
    /// The field whose list shows; `.none`: no list.
    open: Id = .none,
    /// The floating card id of the open list, for outside-click dismissal.
    card: Id = .none,
    /// The lit row of the list (within the filtered rows).
    cursor: u32 = 0,
    /// Case-insensitive text filter typed while the list is open.
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u8 = 0,

    pub fn filter(sel: *const Select) []const u8 {
        return sel.filter_bytes[0..sel.filter_len];
    }

    pub fn clear_filter(sel: *Select) void {
        sel.filter_len = 0;
    }

    pub fn close(sel: *Select) void {
        sel.open = .none;
        sel.card = .none;
        sel.cursor = 0;
        sel.filter_len = 0;
    }
};

pub const SelectOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: f32 = SELECT_WIDTH,
    /// The text of the field; empty: the selected item's.
    text: []const u8 = "",
    disabled: bool = false,
};

fn list_src() Source {
    return @src();
}

/// A field that opens a list of `items` under it. A click, Enter or Space opens the list; in
/// it, Up, Down and Tab move the lit row (Tab never leaves the list), Enter or Space picks it,
/// and Escape or a click outside closes it. Returns the index of a picked item.
pub fn select(
    ctx: *Context,
    src: Source,
    state: *Select,
    items: []const []const u8,
    selected: ?u32,
    options: SelectOptions,
) Error!?u32 {
    assert(items.len <= LIST_ITEMS_MAX);
    if (selected) |at| assert(at < items.len);
    const count: u32 = @intCast(items.len);
    const id = try ctx.make_id(src, options.key);
    var picked: ?u32 = null;
    if (state.open == id) picked = list_keys(ctx, state, id, items);
    const hit = try ymui.element.interact(ctx, src, id, .{ .disabled = options.disabled });
    if (hit.fired()) {
        if (state.open == id) {
            state.close();
        } else if (count > 0) {
            state.open = id;
            state.cursor = selected orelse 0;
            state.clear_filter();
        }
        ctx.refresh(@src());
    }
    const shown = if (options.text.len > 0)
        options.text
    else if (selected) |at| items[at] else "";
    const open = state.open == id;
    const min_w = px(ctx, VALUE_FIELD_WIDTH_MIN, 12);
    const avail_w = @max(min_w, ctx.metrics.size.width - px(ctx, 48, 4));
    const fixed_w = @min(px(ctx, options.width, 16), avail_w);
    try ymui.element.box_open_exact(ctx, id, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = shown,
        .states = hit.states(open, options.disabled),
        .width = .{ .fixed = fixed_w },
        .height = .{ .fixed = px(ctx, 28, 1) },
        .align_y = .center,
        .padding_x = .sm,
        .gap = .sm,
        // The reference's field: lit while open or under the pointer, a 6 px radius.
        .fill = if (open or hit.hovered) .selection else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (open) .border_focus else .border,
        .radius = .round,
        .clip_x = true,
        .overlay_border = true,
    }, .{
        // The value starts 8 px in; the chevron's 14 px box ends 6 px before the right edge.
        .left = ctx.metrics.px_u16(8, 1),
        .right = ctx.metrics.px_u16(6, 1),
        .gap = ctx.metrics.px_u16(6, 1),
    });
    _ = try ymui.label(ctx, @src(), shown, .{
        .tag = "select_value",
        .color = if (options.disabled) .faint else .text,
        .wrap = .none,
    });
    try ymui.spacer(ctx, @src(), .none);
    const chevron: ymui.command.Icon = .chevron_down;
    _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
        .tag = "select_chevron",
        .icon = chevron,
        .icon_size = .medium,
        .color = .muted,
        .wrap = .none,
    });
    if (state.open == id) {
        if (try list(ctx, state, id, items, options.width)) |at| picked = at;
    }
    ymui.box_end(ctx);
    if (picked != null) {
        state.close();
        ctx.focus = id;
        ctx.refresh(@src());
    }
    return picked;
}

/// The most items a select lists.
pub const LIST_ITEMS_MAX = 4096;

/// Case-insensitive substring match for select dropdown filtering.
pub fn filter_matches(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn collect_filtered(
    items: []const []const u8,
    query: []const u8,
    out: *[LIST_ITEMS_MAX]u32,
) []const u32 {
    var count: usize = 0;
    for (items, 0..) |item, idx| {
        if (count == LIST_ITEMS_MAX) break;
        if (filter_matches(item, query)) {
            out[count] = @intCast(idx);
            count += 1;
        }
    }
    return out[0..count];
}

fn append_filter_codepoint(state: *Select, cp: u21) bool {
    var encoded: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &encoded) catch return false;
    if (state.filter_len + n > Select.FILTER_BYTES_MAX) return false;
    @memcpy(state.filter_bytes[state.filter_len..][0..n], encoded[0..n]);
    state.filter_len += @intCast(n);
    state.cursor = 0;
    return true;
}

fn pop_filter_codepoint(state: *Select) bool {
    if (state.filter_len == 0) return false;
    var len: usize = state.filter_len - 1;
    while (len > 0 and (state.filter_bytes[len] & 0xc0) == 0x80) len -= 1;
    state.filter_len = @intCast(len);
    state.cursor = 0;
    return true;
}

/// The keys of an open list while its field holds the focus; another focus closes the list.
fn list_keys(ctx: *Context, state: *Select, field: Id, items: []const []const u8) ?u32 {
    assert(state.open == field);
    if (ctx.focus != field or items.len == 0) {
        state.close();
        return null;
    }
    var indices_buf: [LIST_ITEMS_MAX]u32 = undefined;
    var matched = collect_filtered(items, state.filter(), &indices_buf);
    if (matched.len > 0) {
        state.cursor = @min(state.cursor, @as(u32, @intCast(matched.len - 1)));
    } else {
        state.cursor = 0;
    }
    var picked: ?u32 = null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or state.open != field) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                switch (key.code) {
                    .up => if (matched.len > 0) {
                        state.cursor -|= 1;
                    },
                    .down => if (matched.len > 0) {
                        state.cursor = @min(@as(u32, @intCast(matched.len - 1)), state.cursor + 1);
                    },
                    .tab => if (matched.len > 0) {
                        const last: u32 = @intCast(matched.len - 1);
                        if (key.mods.shift) {
                            state.cursor = if (state.cursor == 0) last else state.cursor - 1;
                        } else {
                            state.cursor = if (state.cursor == last) 0 else state.cursor + 1;
                        }
                    },
                    .enter => if (matched.len > 0) {
                        picked = matched[state.cursor];
                    },
                    .backspace => {
                        _ = pop_filter_codepoint(state);
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    },
                    .codepoint => if (key.codepoint == ' ' and state.filter_len == 0) {
                        if (matched.len > 0) picked = matched[state.cursor];
                    } else if (key.codepoint >= 0x20 and key.codepoint != 0x7f) {
                        _ = append_filter_codepoint(state, key.codepoint);
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    } else continue,
                    .escape => if (state.filter_len > 0) {
                        state.clear_filter();
                        state.cursor = 0;
                        matched = collect_filtered(items, state.filter(), &indices_buf);
                    } else {
                        state.close();
                    },
                    else => continue,
                }
                ctx.handle(event, @src());
                ctx.refresh(@src());
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.action != .press) continue;
                const card = if (state.card != .none)
                    state.card
                else
                    ymui.id.make(field, list_src(), .none);
                const inside_card = if (ctx.box_of(card)) |box|
                    box.contains(mouse.position)
                else
                    false;
                const inside_field = if (ctx.box_of(field)) |box|
                    box.contains(mouse.position)
                else
                    false;
                if (!inside_card and !inside_field) {
                    state.close();
                    ctx.refresh(@src());
                }
            },
            else => {},
        }
    }
    return picked;
}

/// Choose above/below placement for a select dropdown within the viewport bounds
/// (reference: src/gui/app_settings.odin:232).
pub fn select_placement(
    ctx: *const Context,
    field: Id,
    visible_rows: u32,
    row_height: f32,
    extra_height: f32,
) ymui.layer.Placement {
    const box = ctx.box_of(field) orelse return .below;
    const popup_h = @as(f32, @floatFromInt(visible_rows)) * row_height + extra_height;
    const margin = px(ctx, 8, 1);
    const fits_below = box.y + box.height + popup_h <= ctx.metrics.size.height - margin;
    if (!fits_below and box.y - popup_h >= margin) return .above;
    return .below;
}

/// The list card under (or above) an open field with text filter; returns a clicked item index.
fn list(
    ctx: *Context,
    state: *Select,
    field: Id,
    items: []const []const u8,
    select_width: f32,
) Error!?u32 {
    assert(state.open == field);
    var indices_buf: [LIST_ITEMS_MAX]u32 = undefined;
    const matched = collect_filtered(items, state.filter(), &indices_buf);
    const count: u32 = @intCast(matched.len);
    const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
    var width = @max(px(ctx, select_width, 16), px(ctx, 200, 16));
    for (items) |item| width = @max(width, ctx.text_size(.ui, item).width + 3 * inset);
    const max_w = @max(px(ctx, 120, 16), ctx.metrics.size.width - px(ctx, 16, 2));
    width = @min(width, max_w);
    const row_height = px(ctx, 26, 1);
    const visible_rows: u32 = @intCast(@max(1, @min(count, LIST_ROWS_MAX)));
    const show_filter = ctx.metrics.unit == .pixel or state.filter_len > 0;
    const extra_h = if (show_filter) px(ctx, 36, 2) else px(ctx, 12, 1);
    const placement = select_placement(ctx, field, visible_rows, row_height, extra_h);
    const card_id = try ymui.Overlay.new()
        .placement(placement)
        .card(.{
            .tag = "settings_select_list",
            .direction = .column,
            .padding = .xs,
            .gap = .xs,
            .width = .{ .fixed = width },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        })
        .begin(ctx, list_src());
    defer ymui.Overlay.end(ctx);
    state.card = card_id;
    // Keep focus on the opener field when clicking inside the list so release picks the item.
    if (ctx.target_of(card_id)) |target| {
        if (ctx.take_focus(target)) ctx.focus = field;
    }
    if (show_filter) {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "settings_select_filter",
            .width = .grow,
            .height = .{ .fixed = px(ctx, 24, 1) },
            .padding_x = .sm,
            .align_y = .center,
            .fill = .input,
            .border = .thin,
            .border_color = .border,
            .radius = .inner,
            .clip_x = true,
        });
        if (state.filter_len > 0) {
            _ = try ymui.label(ctx, @src(), state.filter(), .{ .wrap = .none });
        } else {
            _ = try ymui.label(ctx, @src(), "Filter", .{ .color = .faint_text, .wrap = .none });
        }
        ymui.row_end(ctx);
    }
    if (count == 0) {
        _ = try ymui.label(ctx, @src(), "No matches", .{
            .tag = "settings_select_empty",
            .color = .muted,
            .role = .small,
            .wrap = .none,
        });
        return null;
    }
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .rows = @intCast(@min(count, LIST_ROWS_MAX)),
        .row_height = row_height,
        .reveal = state.cursor,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    var picked: ?u32 = null;
    for (matched[window.first..window.end], window.first..) |orig_index, filtered_idx| {
        const item = items[orig_index];
        const at: u32 = @intCast(filtered_idx);
        const id = try ctx.make_id(@src(), .{ .number = orig_index });
        var hovered = false;
        if (ctx.target_of(id)) |target| {
            // Rows take clicks, not focus: mouse press must not steal focus from the opener field.
            if (ymui.element.clicked(ctx, @src(), target)) picked = orig_index;
            hovered = ctx.hovered(target);
        }
        const lit = state.cursor == at;
        try ymui.element.box_open(ctx, id, .{
            .tag = if (lit) "settings_select_lit" else "settings_select_item",
            .semantic = .list_item,
            .accessible_label = item,
            .width = .grow,
            .height = .{ .fixed = row_height },
            .align_y = .center,
            .padding_x = .sm,
            .radius = .inner,
            .clip_x = true,
            .fill = if (lit) .selection else if (hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), item, .{
            .color = if (lit) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }
    return picked;
}

// reference: src/gui/app_settings.odin:36, :108 (set_field_w, set_word_cut)
test "settings controls: word_cut preserves path ends and field_width clamps to page width" {
    const word_cut = ymui.components.SettingsRow.word_cut;
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer screen.deinit();

    const Probe = struct {
        checked: bool = false,
        pub fn run(p: *@This(), c: *Context) Error!void {
            std.debug.assert(field_width(c, 400) == VALUE_FIELD_WIDTH);
            std.debug.assert(field_width(c, 160) == 160);
            std.debug.assert(field_width(c, 40) == VALUE_FIELD_WIDTH_MIN);

            var buf: [64]u8 = undefined;
            const spaced = word_cut(c, .ui, "two words here", 20, &buf);
            std.debug.assert(!spaced.cut and std.mem.eql(u8, spaced.text, "two words here"));

            const path = "/Users/vallahor/projects/ymir/ui/app/SettingsPages.zig";
            const cut_path = word_cut(c, .ui, path, 160, &buf);
            std.debug.assert(cut_path.cut);
            std.debug.assert(std.mem.startsWith(u8, cut_path.text, "…"));
            std.debug.assert(std.mem.endsWith(u8, cut_path.text, "SettingsPages.zig"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_path.text));

            const long_word = "supercalifragilisticexpialidocious";
            const cut_word = word_cut(c, .ui, long_word, 90, &buf);
            std.debug.assert(cut_word.cut);
            std.debug.assert(std.mem.endsWith(u8, cut_word.text, "…"));
            std.debug.assert(std.mem.startsWith(u8, cut_word.text, "super"));
            std.debug.assert(std.unicode.utf8ValidateSlice(cut_word.text));
            p.checked = true;
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.checked);
}

// reference: src/gui/app_settings.odin:194, :232 (set_select, set_select_post)
test "settings controls: select filters case-insensitively; Escape clears filter first" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    try testing.expect(filter_matches("Claude Sonnet", "son"));
    try testing.expect(!filter_matches("Claude Sonnet", "opus"));

    const Probe = struct {
        sel: Select = .{},
        picked: ?u32 = null,
        pub fn run(p: *@This(), c: *Context) Error!void {
            _ = try ymui.column_begin(c, @src(), .{
                .width = .grow,
                .height = .grow,
                .padding = .md,
            });
            defer ymui.column_end(c);
            const items = [_][]const u8{ "Alpha", "Beta", "Gamma" };
            if (try select(c, @src(), &p.sel, &items, 0, .{ .tag = "sel_test" })) |at| {
                p.picked = at;
            }
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try screen.click_tag(ctx, "sel_test");
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Typing filters the list; non-matching shows "No matches".
    try screen.write_text("zz");
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqualStrings("zz", probe.sel.filter());
    try testing.expect(ctx.find_tag("settings_select_empty") != null);

    // First Escape clears filter while keeping the list open.
    try screen.press_key(.escape, .{});
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqualStrings("", probe.sel.filter());
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Filter to "gam" and press Enter to pick index 2 ("Gamma").
    try screen.write_text("gam");
    _ = try screen.settle(ctx, &probe);
    try screen.press_key(.enter, .{});
    _ = try screen.settle(ctx, &probe);
    try testing.expectEqual(@as(?u32, 2), probe.picked);
    try testing.expect(ctx.find_tag("settings_select_list") == null);
}

// reference: src/gui/app_settings.odin:194 (set_select mouse press + release in separate frames)
test "settings controls: clicking a dropdown item across separate press and release frames picks it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    const Probe = struct {
        sel: Select = .{},
        selected: u32 = 0,
        pub fn run(p: *@This(), c: *Context) Error!void {
            _ = try ymui.column_begin(c, @src(), .{
                .width = .grow,
                .height = .grow,
                .padding = .md,
            });
            defer ymui.column_end(c);
            const items = [_][]const u8{ "adaptive (default)", "off", "low", "medium", "high" };
            if (try select(c, @src(), &p.sel, &items, p.selected, .{ .tag = "thinking_sel" })) |at| {
                p.selected = at;
            }
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try screen.click_tag(ctx, "thinking_sel");
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);

    // Click the first non-lit item ("off", index 1) with press and release in separate frames.
    const item_id = ctx.find_tag("settings_select_item") orelse return error.MissingItem;
    const item_pos = (ctx.box_of(item_id) orelse return error.MissingBox).center();
    try screen.push(.{ .mouse = .{ .action = .press, .button = .left, .position = item_pos } });
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("settings_select_list") != null);
    try screen.push(.{ .mouse = .{ .action = .release, .button = .left, .position = item_pos } });
    _ = try screen.settle(ctx, &probe);

    try testing.expectEqual(@as(u32, 1), probe.selected);
    try testing.expect(ctx.find_tag("settings_select_list") == null);
}
