//! A text entry with removable chips. The caller owns the tags and the draft.
const std = @import("std");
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
        if (try chips(ctx, tags, options, width)) |removed| {
            tags.remove(removed);
            result.removed = removed;
            ctx.focus = input_id;
        }
    }
    const entry = try text_input.text_input(ctx, input_src, draft, .{
        .tag = options.input_tag,
        .placeholder = options.placeholder,
        .placeholder_focused = true,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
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

fn chips(ctx: *Context, tags: *const Tags, options: Options, width: f32) Error!?u8 {
    std.debug.assert(tags.count <= Tags.COUNT_MAX);
    const gap = ctx.metrics.gap(.xs);
    const insets = 2 * ctx.metrics.gap(.sm) + gap;
    const close_width = ctx.metrics.control_height(.compact);
    var next: u8 = 0;
    var removed: ?u8 = null;
    for (0..tags.count) |row| {
        if (next == tags.count) break;
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = row },
            .gap = .xs,
            .align_y = .center,
            .width = .grow,
            .clip_x = true,
        });
        defer element.box_end(ctx);
        var used: f32 = 0;
        for (next..tags.count) |index| {
            const text = tags.at(@intCast(index));
            const chip_width = ctx.text_size(.small, text).width + close_width + insets;
            if (used > 0 and used + gap + chip_width > width) break;
            used += if (used == 0) chip_width else gap + chip_width;
            next += 1;
            var label: ["Remove ".len + Tags.BYTES_MAX]u8 = undefined;
            const remove_label = std.mem.print(&label, "Remove {s}", .{text}) catch unreachable;
            if (try badges.tag(ctx, @src(), text, .{
                .key = .{ .text = text },
                .remove_tag = if (index < options.remove_tags.len)
                    options.remove_tags[index]
                else
                    "",
                .remove_label = remove_label,
                .disabled = options.disabled,
                .tone = options.tone,
                .tab_index = options.tab_index,
            })) removed = @intCast(index);
        }
    }
    return removed;
}
