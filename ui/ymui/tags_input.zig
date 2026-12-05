//! A text entry with removable chips. The caller owns the tags and the draft.
const std = @import("std");
const Input = @import("input.zig");
const Tag = @import("kit/tag.zig");
const badges = @import("badge.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const ids = @import("id.zig");
const text_input = @import("text_input.zig");

pub const Tags = @import("Tags.zig");
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    input_tag: []const u8 = "",
    remove_tags: []const []const u8 = &.{},
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    placeholder: []const u8 = "Add a tag",
    count_max: u8 = Tags.COUNT_MAX,
    tone: badges.Tone = .neutral,
};

pub const Result = struct {
    added: bool = false,
    removed: ?u8 = null,
    rejection: ?Tags.AddError = null,
};

/// Enter adds a nonempty, unique tag; Backspace on an empty draft removes the last tag.
/// Left on an empty draft focuses the last chip. Left and Right move between chips.
/// Each remove button is a tab stop. `remove_tags` names them by position.
pub fn tags_input(
    ctx: *Context,
    src: SourceLocation,
    tags: *Tags,
    draft: *text_input.TextBuffer,
    options: Options,
) Error!Result {
    std.debug.assert(options.count_max <= Tags.COUNT_MAX);
    std.debug.assert(tags.count <= Tags.COUNT_MAX);
    std.debug.assert(options.remove_tags.len <= Tags.COUNT_MAX);
    const group = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .direction = .column,
        .gap = .sm,
        .semantic = .group,
    });
    defer element.box_end(ctx);

    const input_src = @src();
    const input_id = ids.make(group, input_src, .none);
    var result: Result = .{};
    if (tags.count > 0 and !options.disabled and ctx.focus == input_id and draft.len == 0) {
        if (take_backspace(ctx, src)) {
            result.removed = tags.count - 1;
            tags.remove(result.removed.?);
        }
    }
    if (tags.count > 0) {
        const width = switch (options.width) {
            .fixed => |fixed| fixed,
            else => if (ctx.box_of(group)) |box| box.width else width: {
                ctx.refresh(src);
                break :width ctx.metrics.size.width;
            },
        };
        const chip_group: ChipGroup = .{
            .width = width,
            .input = input_id,
            .group = group,
            .draft_empty = draft.len == 0,
        };
        if (try chips(ctx, tags, options, chip_group)) |removed| {
            tags.remove(removed);
            result.removed = removed;
            ctx.focus = input_id;
        }
    }
    const entry = try Input.new(.none).value(draft)
        .tag(options.input_tag)
        .placeholder(options.placeholder)
        .placeholder_focused(true)
        .disabled(options.disabled)
        .tab_index(options.tab_index)
        .show(ctx, input_src);
    if (entry.submitted) {
        const text = std.mem.trim(u8, draft.text(), " \t\r\n");
        if (tags.count >= options.count_max) {
            result.rejection = error.TagsFull;
        } else if (tags.add(text)) {
            draft.set("") catch unreachable; // Empty text fits every draft.
            result.added = true;
        } else |err| {
            result.rejection = err;
        }
    }
    if (result.added or result.removed != null) ctx.refresh(src);
    return result;
}

fn take_backspace(ctx: *Context, src: SourceLocation) bool {
    if (ctx.composing_at_begin or ctx.composition()[0].len > 0) return false;
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (key.code == .backspace and key.mods.is_none()) {
                    ctx.handle(event, src);
                    return true;
                }
                // Let the field handle text or other edits that precede Backspace.
                return false;
            },
            .paste, .compose => return false,
            else => {},
        }
    }
    return false;
}

const ChipGroup = struct {
    width: f32,
    input: ids.Id,
    group: ids.Id,
    draft_empty: bool,
};

fn chips(ctx: *Context, tags: *const Tags, options: Options, group: ChipGroup) Error!?u8 {
    const row_src = @src();
    const chip_src = @src();
    const layout = chip_rows(ctx, tags, group.width);
    if (!options.disabled) {
        var buttons: [Tags.COUNT_MAX]ids.Id = undefined;
        for (layout[0..tags.count], buttons[0..tags.count], 0..) |row, *button, index| {
            const parent = ids.make(group.group, row_src, .{ .number = row });
            button.* = Tag.remove_id(parent, chip_src, .{
                .text = tags.at(@intCast(index)),
            });
        }
        chip_keys(ctx, chip_src, group, buttons[0..tags.count]);
    }
    var next: u8 = 0;
    var removed: ?u8 = null;
    for (0..tags.count) |row| {
        if (next == tags.count) break;
        _ = try element.box_begin(ctx, row_src, .{
            .key = .{ .number = row },
            .gap = .xs,
            .align_y = .center,
            .width = .grow,
            .clip_x = true,
        });
        defer element.box_end(ctx);
        for (next..tags.count) |index| {
            if (layout[index] != row) break;
            next += 1;
            if (try draw_chip(ctx, chip_src, tags.at(@intCast(index)), index, options)) {
                removed = @intCast(index);
            }
        }
    }
    return removed;
}

fn chip_rows(ctx: *const Context, tags: *const Tags, width: f32) [Tags.COUNT_MAX]u8 {
    std.debug.assert(tags.count <= Tags.COUNT_MAX);
    const gap = ctx.metrics.gap(.xs);
    const insets = 2 * ctx.metrics.gap(.sm) + gap;
    const close_width = ctx.metrics.control_height(.compact);
    var rows: [Tags.COUNT_MAX]u8 = undefined;
    var row: u8 = 0;
    var used: f32 = 0;
    for (rows[0..tags.count], 0..) |*entry, index| {
        const text = tags.at(@intCast(index));
        const chip_width = ctx.text_size(.small, text).width + close_width + insets;
        if (used > 0 and used + gap + chip_width > width) {
            row += 1;
            used = 0;
        }
        used += if (used == 0) chip_width else gap + chip_width;
        entry.* = row;
    }
    return rows;
}

fn chip_keys(ctx: *Context, src: SourceLocation, group: ChipGroup, buttons: []const ids.Id) void {
    if (ctx.composing_at_begin or ctx.composition()[0].len > 0) return;
    var index = std.mem.findScalar(ids.Id, buttons, ctx.focus) orelse buttons.len;
    if (index == buttons.len and (ctx.focus != group.input or !group.draft_empty)) return;
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled) continue;
        switch (input.data) {
            .key => |key| {
                if (!key.mods.is_none()) return;
                index = switch (key.code) {
                    .left => index -| 1,
                    .right => if (index < buttons.len) index + 1 else return,
                    else => return,
                };
                const target = if (index < buttons.len) buttons[index] else group.input;
                ctx.focus_from_keyboard(target, src);
                ctx.handle(input, src);
            },
            .paste, .compose, .mouse => return,
            else => {},
        }
    }
}

fn draw_chip(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    index: usize,
    options: Options,
) Error!bool {
    var label: ["Remove ".len + Tags.BYTES_MAX]u8 = undefined;
    const remove_label = std.mem.print(&label, "Remove {s}", .{text}) catch unreachable;
    const res = try Tag.draw(ctx, src, text, .{
        .key = .{ .text = text },
        .remove_tag = if (index < options.remove_tags.len) options.remove_tags[index] else "",
        .remove_label = remove_label,
        .disabled = options.disabled,
        .tone = options.tone,
        .tab_index = options.tab_index,
    });
    return res.removed;
}
