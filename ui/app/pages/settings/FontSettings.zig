//! Interface and code font family pickers on Settings > Appearance.
const FontSettings = @This();
const std = @import("std");
const titan = @import("titan");
const controls = @import("settings_controls.zig");
const SettingsRow = titan.components.SettingsRow;

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Error = titan.context.Error;
const Select = titan.components.Select;

pub const FAMILY_BYTES_MAX = 128;
pub const FILTER_BYTES_MAX = 64;
pub const CATALOG_MAX = 4096;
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
ui_open: bool = false,
code_open: bool = false,
ui_filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
ui_filter_len: u32 = 0,
code_filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
code_filter_len: u32 = 0,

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
    if (!self.catalog_requested) return false;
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
    const current = self.family(which);
    const dirty = current.len > 0;
    const width = ctx.metrics.control_width(.long);
    const row = try SettingsRow.new(which.row_title())
        .key(.{ .number = @backingInt(which) })
        .description("Any font installed on this Mac")
        .dirty(dirty)
        .control_width(width)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        self.set_family(which, "");
        ctx.refresh(@src());
    }
    try self.draw_select(ctx, which, width);
}

fn draw_select(self: *FontSettings, ctx: *Context, which: Family, width: f32) Error!void {
    var labels: [CATALOG_MAX + 1][]const u8 = undefined;
    labels[0] = which.system_label();
    const current = self.family(which);
    var selected: u32 = if (current.len == 0) 0 else std.math.maxInt(u32);
    var count: u32 = 1;
    for (self.catalog.items) |entry| {
        if (which == .code and !entry.mono) continue;
        if (count >= labels.len) break;
        if (current.len > 0 and std.ascii.eqlIgnoreCase(entry.name, current)) selected = count;
        labels[count] = entry.name;
        count += 1;
    }
    const ok = self.found(which);
    var missing_buf: [MISSING_LABEL_BYTES_MAX]u8 = undefined;
    const shown: []const u8 = if (current.len == 0)
        which.system_label()
    else if (!ok)
        std.mem.print(&missing_buf, "{s} (not found)", .{current}) catch current
    else
        current;
    const filter_bytes = switch (which) {
        .ui => &self.ui_filter_bytes,
        .code => &self.code_filter_bytes,
    };
    const filter_len = switch (which) {
        .ui => &self.ui_filter_len,
        .code => &self.code_filter_len,
    };
    var filter_buf: titan.TextField.TextBuffer = .{
        .bytes = filter_bytes,
        .len = filter_len.*,
    };
    var picker = Select.new(&selected, labels[0..count])
        .filter(&filter_buf)
        .key(.{ .number = @backingInt(which) })
        .tag(which.field_tag())
        .width(width)
        .value_label(shown)
        .search_placeholder("Filter fonts…")
        .empty_label("No matching fonts")
        .tab_navigates(true);
    if (current.len > 0 and !ok) picker = picker.value_color(.warning);
    const result = try picker.show(ctx, @src());
    filter_len.* = filter_buf.len;
    const was_open = switch (which) {
        .ui => &self.ui_open,
        .code => &self.code_open,
    };
    if (result.open and (!self.catalog_loaded or !was_open.*)) self.catalog_requested = true;
    was_open.* = result.open;
    if (result.changed and selected < count) {
        const name = if (selected == 0) "" else labels[selected];
        self.set_family(which, name);
        ctx.refresh(@src());
    }
}
