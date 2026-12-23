//! Review drafts: the saved drafts, oldest first, where the user discards one or more. The
//! notice of the composer opens it when a draft limit is reached. Nothing goes without the
//! Discard button. The arrows, Shift, Cmd or Ctrl, Space and the mouse select; Tab reaches the
//! buttons; Escape and ✕ close it.

const DraftsDialog = @This();
const std = @import("std");
const titan = @import("titan");
const composer_file = @import("../../pages/chat/composer/composer.zig");
const drafts_file = @import("../../state/drafts.zig");
const sidebar = @import("../sidebar/sidebar.zig");

const Allocator = std.mem.Allocator;
const Composer = composer_file.Composer;
const Context = titan.Context;
const DialogHeader = titan.components.DialogHeader;
const List = titan.components.List;
const clip_utf8 = titan.markdown.clip_utf8;
const div = elements.div;
const elements = titan.elements;
const assert = std.debug.assert;

/// The oldest drafts that the list shows; the others come after a discard.
pub const ROWS_MAX = 2 * composer_file.DRAFTS_MAX;
/// A longer first line shows its start.
const LINE_BYTES_MAX = 160;
/// A longer session name shows its start.
const NAME_BYTES_MAX = 256;
/// The card's width, in logical pixels.
const WIDTH = 560;
/// The rows in view.
const ROWS_SHOWN = 6;

open: bool = false,
/// The list takes the keyboard focus when it first shows.
focus_list: bool = false,
/// The drafts that `selection` counts in: another revision selects nothing.
revision: u32 = 0,
selection: List.Selection = .{},

/// What a row says about the session of its draft.
pub const Name = struct {
    title: []const u8,
    /// The project of a new session's draft.
    detail: []const u8 = "",
};

pub fn show(dialog: *DraftsDialog) void {
    dialog.* = .{ .open = true, .focus_list = true, .selection = .{ .cursor = 0 } };
}

/// The first line of `text` that is not blank.
pub fn first_line(text: []const u8) []const u8 {
    const start = std.mem.trimStart(u8, text, " \t\r\n");
    const stop = std.mem.findAny(u8, start, "\r\n") orelse start.len;
    return clip_utf8(start[0..stop], LINE_BYTES_MAX);
}

/// `names` has the name of each of the first drafts, in their order. True: drafts went.
pub fn draw(
    dialog: *DraftsDialog,
    ctx: *Context,
    gpa: Allocator,
    composer: *Composer,
    names: []const Name,
) titan.context.Error!bool {
    assert(names.len <= ROWS_MAX);
    assert(names.len <= composer.drafts.items.len);
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    if (dialog.revision != composer.drafts_revision) {
        dialog.revision = composer.drafts_revision;
        dialog.selection = .{ .cursor = 0 };
    }
    // The card keeps 24 logical pixels from each side of a narrow window.
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(if (pixel) WIDTH * metrics.line / 20 else WIDTH / 10, width_max));
    const inner: titan.element.Sizing = .{
        .fixed = @max(1, width - 2 * metrics.gap(.compact_height)),
    };
    const modal = titan.Dialog.new()
        .tag("drafts_dialog")
        .width(width)
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &dialog.open);
    if (result.card == null) return false;
    defer modal.end(ctx);
    if (try DialogHeader.show(ctx, @src(), "Review drafts", .{
        .width = inner,
        .close_tag = "drafts_close",
    })) {
        dialog.close(ctx);
        return false;
    }
    {
        const column = try elements.open(ctx).begin_and_close(ctx, DialogHeader.body(inner)
            .at(@src()));
        defer column.end(ctx);
        var used_buffer: [96]u8 = undefined;
        const used = std.mem.print(&used_buffer, "{d} of {d} drafts, {d} of {d} KiB. " ++
            "Oldest first.", .{
            composer.drafts.items.len,
            composer_file.DRAFTS_MAX,
            @divCeil(composer.drafts_cost(), 1024),
            composer_file.DRAFTS_BYTES_MAX / 1024,
        }) catch unreachable; // The buffer holds the largest numbers.
        _ = try titan.label(ctx, @src(), used, .{ .role = .small, .tag = "drafts_used" });
        _ = try titan.label(ctx, @src(), "Select the drafts to discard. Shift or " ++
            (if (@import("builtin").os.tag == .macos) "Cmd" else "Ctrl") ++
            " selects more than one.", .{ .role = .small, .color = .muted });
        if (names.len == 0) {
            _ = try titan.label(ctx, @src(), "No saved drafts.", .{ .color = .muted });
        } else try dialog.draw_list(ctx, composer, names, inner.fixed);
    }
    const selected: u32 = @intCast(dialog.selection.selected.count());
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(inner)
        .justify_end().gap(.md).pt(.md));
    defer row.end(ctx);
    var label_buffer: [40]u8 = undefined;
    const label = switch (selected) {
        0 => "Discard",
        1 => "Discard 1 draft",
        else => std.mem.print(&label_buffer, "Discard {d} drafts", .{selected}) catch unreachable,
    };
    if (try titan.Button.draw(ctx, @src(), label, .{
        .tag = "drafts_discard",
        .variant = .danger,
        .size = .large,
        .disabled = selected == 0,
    })) {
        // From the last to the first: a discard moves only the drafts after it.
        for (0..names.len) |step| {
            const index: u32 = @intCast(names.len - 1 - step);
            if (dialog.selection.contains(index)) composer.discard_draft(gpa, index);
        }
        dialog.focus_list = true;
        ctx.refresh(@src());
        return true;
    }
    if (try titan.Button.draw(ctx, @src(), "Close", .{
        .tag = "drafts_cancel",
        .size = .large,
    })) dialog.close(ctx);
    return false;
}

/// What the visible rows read, for one frame.
const Rows = struct {
    composer: *const Composer,
    names: []const Name,
    clicked: bool = false,
    ctx: *const Context,
    /// The room for text in a row.
    width: f32,
    age: [sidebar.TAG_BYTES_MAX]u8 = undefined,
    title: [NAME_BYTES_MAX]u8 = undefined,
    line: [LINE_BYTES_MAX + 3]u8 = undefined,

    /// Two lines: the session with the age at the right end, then the first line of the draft.
    fn row(rows: *Rows, index: u32, slot: List.RowSlot) elements.Element {
        if (slot.click != null) rows.clicked = true;
        const composer = rows.composer;
        const draft = composer.drafts.items[index];
        const name = rows.names[index];
        const ctx = rows.ctx;
        const at = age(&rows.age, composer.wall_ms, draft.at_ms);
        const title_width = rows.width - ctx.text_size(.small, at).width - ctx.metrics.gap(.md);
        const shown = sidebar.fit_text(ctx, .ui, name.title, title_width, &rows.title);
        const title = div().w(.grow).items_center().gap(.md).overflow_x_hidden()
            .child(elements.text(shown).text_color(slot.color).whitespace_nowrap());
        if (name.detail.len > 0) _ = title.child(muted(name.detail));
        const full = first_line(composer.draft_text(draft));
        const line = sidebar.fit_text(ctx, .small, full, rows.width, &rows.line);
        const row_box = div().w(.grow).flex_col().overflow_x_hidden()
            .child(div().w(.grow).items_center().gap(.md).child(title)
                .child(muted(at).tag("drafts_age")))
            .child(muted(line));
        if (shown.ptr != name.title.ptr) return row_box.tooltip(name.title);
        return if (line.ptr != full.ptr) row_box.tooltip(full) else row_box;
    }

    fn muted(text: []const u8) elements.Element {
        return elements.text(text).text_sm().text_color(.muted).whitespace_nowrap();
    }
};

fn draw_list(
    dialog: *DraftsDialog,
    ctx: *Context,
    composer: *const Composer,
    names: []const Name,
    width: f32,
) titan.context.Error!void {
    var rows_buffer: [ROWS_MAX]List.Row = undefined;
    const list_rows = rows_buffer[0..names.len];
    for (list_rows, names) |*list_row, name| {
        list_row.* = .{ .label = name.title, .tag = "drafts_row" };
    }
    const inset = if (ctx.metrics.unit == .pixel) 2 * ctx.metrics.gap(.sm) else 0;
    var rows: Rows = .{
        .composer = composer,
        .names = names,
        .ctx = ctx,
        // The scroll bar and the insets of a row take less than two lines.
        .width = @max(1, width - 2 * ctx.metrics.line),
    };
    {
        var tree = elements.open(ctx);
        defer tree.close();
        var box = try tree.begin(ctx, div().at(@src()).w(.grow).flex_col());
        defer box.end(ctx);
        try box.lower(ctx, List.virtual(Rows, "drafts", list_rows, &dialog.selection, .{
            .rows = @min(ROWS_SHOWN, @as(u16, @intCast(names.len))),
            .row_height = 2 * ctx.metrics.line + inset,
            .mode = .multiple,
        }, &rows, Rows.row).tag("drafts_list"));
    }
    const list = ctx.find_tag("drafts_list") orelse return ctx.refresh(@src());
    if (dialog.focus_list or rows.clicked) {
        dialog.focus_list = false;
        ctx.focus = list;
        ctx.refresh(@src());
    }
}

fn age(buffer: *[sidebar.TAG_BYTES_MAX]u8, now_ms: i64, at_ms: i64) []const u8 {
    if (at_ms <= 0 or now_ms <= 0) return "";
    return sidebar.age_short(@divFloor(now_ms -| at_ms, 1000), buffer);
}

fn close(dialog: *DraftsDialog, ctx: *Context) void {
    dialog.open = false;
    ctx.refresh(@src());
}
