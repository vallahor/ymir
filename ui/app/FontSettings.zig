//! Interface and code font family pickers on Settings > Appearance.
const FontSettings = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const SettingsRow = ymui.components.SettingsRow;

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Error = ymui.context.Error;
const Id = ymui.Id;
const assert = std.debug.assert;

pub const FAMILY_BYTES_MAX = 128;
pub const FILTER_BYTES_MAX = 64;
pub const CATALOG_MAX = 4096;
const LIST_ROWS_MAX: u32 = 10;
const MENU_WIDTH_MIN: f32 = 260;
const ROW_HEIGHT: f32 = 26;
const MISSING_LABEL_BYTES_MAX = FAMILY_BYTES_MAX + 16;

pub const Family = enum(u8) {
    ui,
    code,

    pub fn system_label(which: Family) []const u8 {
        return switch (which) {
            .ui => "System (SF Pro)",
            .code => "System (SF Mono)",
        };
    }

    pub fn row_title(which: Family) []const u8 {
        return switch (which) {
            .ui => "Interface font",
            .code => "Code font",
        };
    }

    pub fn field_tag(which: Family) []const u8 {
        return switch (which) {
            .ui => "font_field_ui",
            .code => "font_field_code",
        };
    }
};

pub const Entry = struct {
    name: []const u8,
    mono: bool,
};

ui_bytes: [FAMILY_BYTES_MAX]u8 = undefined,
ui_len: u8 = 0,
code_bytes: [FAMILY_BYTES_MAX]u8 = undefined,
code_len: u8 = 0,
ui_found: bool = true,
code_found: bool = true,
catalog: std.ArrayList(Entry) = .empty,
catalog_loaded: bool = false,
catalog_requested: bool = false,
open: ?Family = null,
filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
filter_len: u32 = 0,
cursor: u32 = 0,
field: Id = .none,
focus_filter: bool = false,

pub fn deinit(self: *FontSettings, gpa: Allocator) void {
    for (self.catalog.items) |entry| gpa.free(entry.name);
    self.catalog.deinit(gpa);
    self.* = undefined;
}

pub fn family(self: *const FontSettings, which: Family) []const u8 {
    return switch (which) {
        .ui => self.ui_bytes[0..self.ui_len],
        .code => self.code_bytes[0..self.code_len],
    };
}

pub fn found(self: *const FontSettings, which: Family) bool {
    return switch (which) {
        .ui => self.ui_found,
        .code => self.code_found,
    };
}

pub fn set_found(self: *FontSettings, which: Family, ok: bool) void {
    switch (which) {
        .ui => self.ui_found = ok,
        .code => self.code_found = ok,
    }
}

pub fn set_family(self: *FontSettings, which: Family, name: []const u8) void {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    const len: u8 = @intCast(@min(trimmed.len, FAMILY_BYTES_MAX));
    switch (which) {
        .ui => {
            @memcpy(self.ui_bytes[0..len], trimmed[0..len]);
            self.ui_len = len;
            self.ui_found = if (len == 0) true else self.in_catalog(trimmed[0..len], false);
        },
        .code => {
            @memcpy(self.code_bytes[0..len], trimmed[0..len]);
            self.code_len = len;
            self.code_found = if (len == 0) true else self.in_catalog(trimmed[0..len], false);
        },
    }
}

pub fn reset_all(self: *FontSettings) void {
    self.set_family(.ui, "");
    self.set_family(.code, "");
    self.open = null;
}

pub fn set_catalog(
    self: *FontSettings,
    gpa: Allocator,
    entries: []const Entry,
) Allocator.Error!void {
    for (self.catalog.items) |entry| gpa.free(entry.name);
    self.catalog.clearRetainingCapacity();
    const limit = @min(entries.len, CATALOG_MAX);
    try self.catalog.ensureTotalCapacity(gpa, limit);
    for (entries[0..limit]) |entry| {
        if (entry.name.len == 0 or entry.name.len > FAMILY_BYTES_MAX) continue;
        const copy = try gpa.dupe(u8, entry.name);
        self.catalog.appendAssumeCapacity(.{ .name = copy, .mono = entry.mono });
    }
    self.catalog_loaded = true;
    self.catalog_requested = false;
    self.ui_found = if (self.ui_len == 0)
        true
    else
        self.in_catalog(self.ui_bytes[0..self.ui_len], false);
    self.code_found = if (self.code_len == 0)
        true
    else
        self.in_catalog(self.code_bytes[0..self.code_len], false);
}

pub fn take_catalog_request(self: *FontSettings) bool {
    if (!self.catalog_requested or self.catalog_loaded) return false;
    self.catalog_requested = false;
    return true;
}

fn in_catalog(self: *const FontSettings, name: []const u8, require_mono: bool) bool {
    if (!self.catalog_loaded) return true;
    for (self.catalog.items) |entry| {
        if (require_mono and !entry.mono) continue;
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
    }
    return false;
}

pub fn draw_field(self: *FontSettings, ctx: *Context, which: Family) Error!void {
    if (self.open == null) self.field = .none;
    const current = self.family(which);
    const dirty = current.len > 0;
    const row = try SettingsRow.new(which.row_title())
        .key(.{ .number = @backingInt(which) })
        .description("Any font installed on this Mac")
        .dirty(dirty)
        .control_width(controls.px(ctx, 200, 20))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        self.set_family(which, "");
        if (self.open == which) self.open = null;
        ctx.refresh(@src());
    }
    try self.field_draw(ctx, which);
}

fn field_draw(self: *FontSettings, ctx: *Context, which: Family) Error!void {
    const id = try ctx.make_id(@src(), .{ .number = @backingInt(which) });
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    const open = self.open == which;
    if (hit.fired()) {
        if (open) {
            self.open = null;
            self.field = .none;
        } else {
            self.open = which;
            self.filter_len = 0;
            self.cursor = 0;
            self.focus_filter = true;
            if (!self.catalog_loaded) self.catalog_requested = true;
        }
        ctx.refresh(@src());
    }
    const is_open = self.open == which;
    const current = self.family(which);
    const ok = self.found(which);
    var missing_buf: [MISSING_LABEL_BYTES_MAX]u8 = undefined;
    const shown: []const u8 = if (current.len == 0)
        which.system_label()
    else if (!ok)
        std.mem.print(&missing_buf, "{s} (not found)", .{current}) catch current
    else
        current;
    const text_color: ymui.command.ColorToken = if (current.len > 0 and !ok) .warning else .text;
    const width = controls.px(ctx, 200, 20);
    try ymui.element.box_open(ctx, id, .{
        .tag = which.field_tag(),
        .semantic = .button,
        .accessible_label = shown,
        .states = hit.states(is_open, false),
        .width = .{ .fixed = width },
        .height = .{ .fixed = controls.px(ctx, 28, 1) },
        .align_y = .center,
        .padding_x = .sm,
        .gap = .sm,
        .fill = if (is_open or hit.hovered) .selection else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (is_open) .border_focus else .border,
        .radius = .round,
        .clip_x = true,
        .overlay_border = true,
    });
    _ = try ymui.label(ctx, @src(), shown, .{
        .color = text_color,
        .wrap = .none,
    });
    try ymui.spacer(ctx, @src(), .none);
    const chevron: ymui.command.Icon = .chevron_down;
    _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
        .icon = chevron,
        .icon_size = .medium,
        .color = .muted,
        .wrap = .none,
    });
    if (is_open) {
        try self.draw_menu(ctx, id, which, width);
    }
    ymui.box_end(ctx);
}

fn menu_src() std.lang.SourceLocation {
    return @src();
}

/// Filter installed families and pick one (item 0 = system font).
fn draw_menu(self: *FontSettings, ctx: *Context, field_id: Id, which: Family, w: f32) Error!void {
    // Index 0 = system font; 1.. = catalog[idx - 1].
    var matches: [CATALOG_MAX + 1]u16 = undefined;
    var count: u32 = 0;
    const filter = std.mem.trim(u8, self.filter_bytes[0..self.filter_len], " \t");
    const sys_label = which.system_label();
    if (filter.len == 0 or contains_ci(sys_label, filter)) {
        matches[count] = 0;
        count += 1;
    }
    for (self.catalog.items, 0..) |entry, at| {
        if (which == .code and !entry.mono) continue;
        if (filter.len > 0 and !contains_ci(entry.name, filter)) continue;
        if (count >= matches.len) break;
        matches[count] = @intCast(at + 1);
        count += 1;
    }
    if (count > 0) {
        self.cursor = @min(self.cursor, count - 1);
    } else {
        self.cursor = 0;
    }
    const card_id = ymui.id.make(field_id, menu_src(), .none);
    var picked: ?u16 = null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or self.open != which) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                switch (key.code) {
                    .escape => {
                        self.open = null;
                        self.field = .none;
                        ctx.focus = field_id;
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .up => if (count > 0) {
                        self.cursor -|= 1;
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .down => if (count > 0) {
                        self.cursor = @min(count - 1, self.cursor + 1);
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .enter => if (count > 0) {
                        picked = matches[self.cursor];
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    else => {},
                }
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.action != .press) continue;
                const inside_card = if (ctx.box_of(card_id)) |box|
                    box.contains(mouse.position)
                else
                    false;
                const inside_field = if (ctx.box_of(field_id)) |box|
                    box.contains(mouse.position)
                else
                    false;
                if (!inside_card and !inside_field) {
                    self.open = null;
                    self.field = .none;
                    ctx.refresh(@src());
                }
            },
            else => {},
        }
    }
    if (self.open != which) return;
    const width = @max(w, controls.px(ctx, MENU_WIDTH_MIN, 26));
    const opened = try ymui.Overlay.new()
        .placement(.below)
        .card(.{
            .tag = "font_menu",
            .direction = .column,
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .width = .{ .fixed = width },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        })
        .begin(ctx, menu_src());
    assert(opened == card_id);
    defer ymui.Overlay.end(ctx);

    var buffer: ymui.text_input.TextBuffer = .{
        .bytes = &self.filter_bytes,
        .len = self.filter_len,
    };
    const input = try ymui.Input.new(.none).value(&buffer)
        .tag("font_filter")
        .label("Filter fonts")
        .placeholder("Filter fonts…")
        .enter(.submit)
        .height(.{ .fixed = controls.px(ctx, 26, 1) })
        .show(ctx, @src());
    self.field = input.id;
    if (self.focus_filter) {
        ctx.focus = input.id;
        self.focus_filter = false;
    }
    if (input.changed) {
        self.filter_len = buffer.len;
        self.cursor = 0;
        ctx.refresh(@src());
    }
    if (input.submitted and count > 0) {
        picked = matches[self.cursor];
    }

    const row_h = controls.px(ctx, ROW_HEIGHT, 1);
    const current = self.family(which);
    const shown_rows: u16 = @intCast(@max(1, @min(count, LIST_ROWS_MAX)));
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .rows = shown_rows,
        .row_height = row_h,
        .gap = .menu_row_gap,
        .reveal = self.cursor,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |idx| {
        const at: u32 = @intCast(idx);
        const item = matches[at];
        const label = if (item == 0) sys_label else self.catalog.items[item - 1].name;
        const selected = if (item == 0)
            current.len == 0
        else
            std.ascii.eqlIgnoreCase(current, label);
        const row_id = try ctx.make_id(@src(), .{ .number = item });
        const row_hit = try ymui.element.interact(ctx, @src(), row_id, .{ .tab = null });
        if (row_hit.clicked) picked = item;
        const lit = self.cursor == at;
        try ymui.element.box_open(ctx, row_id, .{
            .tag = if (lit) "font_menu_lit" else "font_menu_item",
            .semantic = .list_item,
            .accessible_label = label,
            .width = .grow,
            .height = .{ .fixed = row_h },
            .align_y = .center,
            .padding_x = .sm,
            .radius = .inner,
            .clip_x = true,
            .fill = if (lit) .selection else if (row_hit.hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), label, .{
            .color = if (selected or lit) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }

    if (picked) |item| {
        const name = if (item == 0) "" else self.catalog.items[item - 1].name;
        self.set_family(which, name);
        self.open = null;
        self.field = .none;
        ctx.focus = field_id;
        ctx.refresh(@src());
    }
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    const limit = haystack.len - needle.len;
    while (start <= limit) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}
