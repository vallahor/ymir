//! Settings → Storage: what ymir and its helpers keep on disk, with a way to see it and to drop
//! what ymir can rebuild. The GUI loop measures the sizes when the page opens and on Refresh,
//! and does the Show and Delete requests.
const StoragePage = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");

pub const Size = union(enum) { bytes: u64, missing, unreadable, limit };
pub const Sizes = struct { state: Size, pastes: Size };
/// A folder of the page: the global state root, its `pastes` folder.
pub const Item = enum { sessions, pastes };
state: union(enum) { idle, requested, ready: Sizes } = .idle,
/// Show in Finder, asked by a click.
show: ?Item = null,
/// Delete the pasted texts older than a day, asked by a click.
drop: bool = false,

pub fn take_show(page: *StoragePage) ?Item {
    defer page.show = null;
    return page.show;
}

pub fn take_drop(page: *StoragePage) bool {
    defer page.drop = false;
    return page.drop;
}

/// reference: src/gui/app_storage.odin:105 (page_storage); EN strings of
/// src/i18n/i18n.odin:2382-2390.
pub fn draw(page: *StoragePage, ctx: *ymui.Context) ymui.context.Error!void {
    if (page.state == .idle) page.state = .requested;
    _ = try ymui.label(
        ctx,
        @src(),
        "What ymir and its helpers keep on this Mac. Every session is kept whole, " ++
            "with its pictures and tool outputs.",
        .{ .role = .small, .color = .muted },
    );
    const sizes: ?Sizes = switch (page.state) {
        .idle => unreachable,
        .requested => null,
        .ready => |sizes| sizes,
    };
    for (std.enums.values(Item)) |item| {
        const size: ?Size = if (sizes) |found| switch (item) {
            .sessions => found.state,
            .pastes => found.pastes,
        } else null;
        try page.row(ctx, item, size);
    }
    if (try controls.text_button(ctx, @src(), "Refresh sizes", .{ .tag = "storage_refresh" })) {
        page.state = .requested;
        ctx.refresh(@src());
    }
}

fn row(page: *StoragePage, ctx: *ymui.Context, item: Item, size: ?Size) ymui.context.Error!void {
    const key: ymui.id.Key = .{ .number = @backingInt(item) };
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .key = key,
        .title = switch (item) {
            .sessions => "Sessions",
            .pastes => "Pasted texts",
        },
        .description = switch (item) {
            .sessions => "Your chats. ymir never deletes them; delete old ones in Finder.",
            .pastes => "Long pastes saved as files for the agent to read. " ++
                "Delete keeps the last day's.",
        },
    });
    defer controls.settings_row_end(ctx);
    var buffer: [32]u8 = undefined;
    const value = if (size) |found| switch (found) {
        .bytes => |bytes| size_text(&buffer, bytes),
        .missing => "None",
        .unreadable => "Cannot read folder",
        .limit => "Folder exceeds scan limit",
    } else "Measuring…";
    _ = try ymui.label(ctx, @src(), value, .{ .key = key, .role = .small, .color = .muted });
    const bytes: u64 = if (size) |found| switch (found) {
        .bytes => |bytes| bytes,
        else => 0,
    } else 0;
    const exists = if (size) |found| found != .missing else false;
    if (item == .pastes and bytes > 0) {
        if (try controls.text_button(ctx, @src(), "Delete", .{ .tag = "storage_delete" })) {
            page.drop = true;
            ctx.refresh(@src());
        }
    }
    if (exists) {
        const tag = switch (item) {
            .sessions => "storage_show_sessions",
            .pastes => "storage_show_pastes",
        };
        if (try controls.text_button(ctx, @src(), "Show", .{ .key = key, .tag = tag })) {
            page.show = item;
            ctx.refresh(@src());
        }
    }
}

/// reference: src/gui/app_files.odin:233 (size_text): GB and MB with one decimal, else whole KB
/// rounded up.
pub fn size_text(buffer: *[32]u8, bytes: u64) []const u8 {
    const gib: u64 = 1 << 30;
    const mib: u64 = 1 << 20;
    if (bytes >= mib) {
        const unit: u64 = if (bytes >= gib) gib else mib;
        const name = if (bytes >= gib) "GB" else "MB";
        const value = @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(unit));
        return std.mem.print(buffer, "{d:.1} {s}", .{ value, name }) catch unreachable;
    }
    return std.mem.print(buffer, "{d} KB", .{(bytes + 1023) / 1024}) catch unreachable;
}
