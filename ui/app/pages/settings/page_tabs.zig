//! The utility pages (Settings, Usage, Profiler, Workflows) open as modals. The user can pop one
//! out to a tab over the chat and dock it again: only the frame around the page changes, so its
//! state stays.
const std = @import("std");
const titan = @import("titan");

const elements = titan.elements;
const div = elements.div;
const Context = titan.Context;
const Error = titan.context.Error;

pub const Page = enum(u8) {
    settings,
    usage,
    profiler,
    workflows,

    pub fn label(page: Page) []const u8 {
        return switch (page) {
            .settings => "Settings",
            .usage => "Usage",
            .profiler => "Profiler",
            .workflows => "Workflows",
        };
    }
};

pub const PageSet = std.EnumSet(Page);

/// The tabs of one frame. The buttons in a page change its own flag, and the next frame moves it.
pub const Frame = struct {
    popped: PageSet = .empty,
    /// The page that fills the center; null: the chat does.
    active: ?Page = null,

    /// The height of the tab strip; 0 with no popped page.
    pub fn height(frame: *const Frame, ctx: *const Context) f32 {
        if (frame.popped.count() == 0) return 0;
        return ctx.metrics.control_height(.medium) + 2 * ctx.metrics.gap(.xs);
    }
};

pub const Response = union(enum) {
    none,
    chat,
    select: Page,
    close: Page,
};

/// The strip above the center: the chat, then each popped page with its close button.
pub fn draw_strip(ctx: *Context, frame: *const Frame) Error!Response {
    var response: Response = .none;
    const strip = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("page_tabs").w(.grow).h(.{ .fixed = frame.height(ctx) })
        .px(.sm).gap(.xs).items_center());
    defer strip.end(ctx);
    if (try titan.Button.draw(ctx, @src(), "Chat", .{
        .tag = "page_tab_chat",
        .variant = .subtle,
        .size = .medium,
        .on = frame.active == null,
    })) response = .chat;
    var pages = frame.popped.iterator();
    while (pages.next()) |page| {
        const key: titan.Key = .{ .number = @backingInt(page) };
        if (try titan.Button.draw(ctx, @src(), page.label(), .{
            .key = key,
            .tag = switch (page) {
                inline else => |each| "page_tab_" ++ @tagName(each),
            },
            .variant = .subtle,
            .size = .medium,
            .on = frame.active == page,
        })) response = .{ .select = page };
        if (try titan.IconButton.button(ctx, @src(), .close, .{
            .key = key,
            .tag = switch (page) {
                inline else => |each| "page_tab_close_" ++ @tagName(each),
            },
            .tooltip_text = "Close tab",
            .accessible_label = switch (page) {
                inline else => |each| "Close " ++ @tagName(each) ++ " tab",
            },
        })) response = .{ .close = page };
    }
    return response;
}

pub fn pop_icon(popped: bool) titan.command.Icon {
    return if (popped) .collapse_all else .expand;
}

pub fn pop_label(popped: bool) []const u8 {
    return if (popped) "Dock to modal" else "Pop out to tab";
}

/// The header button that moves a page between its modal and its tab.
pub fn pop_button(ctx: *Context, popped: *bool, tag: []const u8) Error!void {
    if (ctx.metrics.unit != .pixel) return;
    if (!try titan.IconButton.button(ctx, @src(), pop_icon(popped.*), .{
        .tag = tag,
        .tooltip_text = pop_label(popped.*),
        .accessible_label = pop_label(popped.*),
    })) return;
    popped.* = !popped.*;
    ctx.focus = .none;
    ctx.refresh(@src());
}
