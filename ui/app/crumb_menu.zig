//! The breadcrumb menu selects an owner from the subscribed root's roster.
const std = @import("std");
const ymui = @import("ymui");
const Tabs = @import("worker_tabs.zig").Tabs;
const Sizes = @import("frame_layout.zig").Sizes;
const Context = ymui.Context;
const Id = ymui.Id;
const Error = ymui.context.Error;
const ROWS_VISIBLE_MAX = 8;
const WORKER_TAG_PREFIX = "crumb_pick_";
const TAG_BYTES_MAX = WORKER_TAG_PREFIX.len + @import("ymir_client").client.SESSION_ID_BYTES_MAX;

pub const Choice = union(enum) { main, worker: u32 };
pub const Menu = struct {
    anchor: Id = .none,
    session: Id = .none,
    worker: Id = .none,
    card: Id = .none,
    cursor: u32 = 0,

    pub fn toggle(menu: *Menu, ctx: *Context, id: Id, workers: *const Tabs) void {
        menu.* = if (menu.anchor == id) .{} else .{
            .anchor = id,
            .cursor = if (workers.active) |tab| workers.index_at(tab) + 1 else 0,
        };
        ctx.refresh(@src());
    }

    fn pick(menu: *Menu, ctx: *Context, row: u32) Choice {
        menu.* = .{};
        ctx.refresh(@src());
        return if (row == 0) .main else .{ .worker = row - 1 };
    }

    /// The open menu takes its input before the pane underneath it.
    pub fn input(menu: *Menu, ctx: *Context, count: u32) ?Choice {
        if (menu.anchor == .none) return null;
        menu.cursor = @min(menu.cursor, count);
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    ctx.handle(event, @src());
                    if (key.action != .press and key.code != .up and key.code != .down) continue;
                    switch (key.code) {
                        .up => menu.cursor -|= 1,
                        .down => menu.cursor = @min(count, menu.cursor + 1),
                        .tab => menu.cursor = if (key.mods.shift)
                            menu.cursor -| 1
                        else
                            @min(count, menu.cursor + 1),
                        .home => menu.cursor = 0,
                        .end => menu.cursor = count,
                        .enter => if (count != 0) return menu.pick(ctx, menu.cursor),
                        .escape => menu.* = .{},
                        else => {},
                    }
                },
                .wheel => |wheel| {
                    if (!inside(ctx, menu.card, wheel.position)) continue;
                    ctx.handle(event, @src());
                    if (wheel.delta.y > 0) menu.cursor = @min(count, menu.cursor + 1);
                    if (wheel.delta.y < 0) menu.cursor -|= 1;
                },
                .mouse => |mouse| {
                    if (mouse.action != .press) continue;
                    if (inside(ctx, menu.anchor, mouse.position)) continue;
                    if (inside(ctx, menu.card, mouse.position)) continue;
                    ctx.handle(event, @src());
                    menu.* = .{};
                },
                .paste, .compose => ctx.handle(event, @src()),
                .focus_lost => menu.* = .{},
                else => continue,
            }
            ctx.refresh(@src());
            if (menu.anchor == .none) break;
        }
        return null;
    }

    /// Only build a window of rows. A session id keys each clickable worker across resyncs.
    pub fn draw(
        menu: *Menu,
        ctx: *Context,
        sizes: Sizes,
        workers: *const Tabs,
        session: []const u8,
        main_note: []const u8,
    ) Error!?Choice {
        const anchor = ctx.box_of(menu.anchor) orelse return null;
        const width = @min(ctx.metrics.size.width, sizes.crumb_max);
        const y = anchor.y + anchor.height;
        menu.card = try ymui.layer_begin(ctx, @src(), .{
            .origin = .{ .x = @min(anchor.x, ctx.metrics.size.width - width), .y = y },
            .trap = true,
            .card = .{
                .tag = "crumb_choices",
                .direction = .column,
                .width = .{ .fixed = width },
                .padding = .sm,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            },
        });
        defer ymui.layer_end(ctx);
        const count: u32 = @as(u32, workers.count) + 1;
        menu.cursor = @min(menu.cursor, count - 1);
        const padding: f32 = @floatFromInt(ctx.metrics.space(.sm));
        const available = @max(0, ctx.metrics.size.height - y - 2 * padding);
        const fit = @max(1, @floor(available / sizes.chip));
        const visible: u32 = @intFromFloat(@min(ROWS_VISIBLE_MAX, fit));
        const first = menu.cursor -| (visible - 1);
        const active = if (workers.active) |tab| workers.index_at(tab) + 1 else 0;
        for (first..@min(count, first + visible)) |i| {
            const row: u32 = @intCast(i);
            const main = row == 0;
            const name = if (main) "Main" else workers.session_id(row - 1);
            const key: ymui.id.Key = if (main) .none else .{ .text = name };
            const id = try ctx.make_id(@src(), key);
            const hit = try ymui.element.interact(ctx, @src(), id, .{
                .tab = null,
                .disabled = workers.count == 0,
            });
            // Row tags use the same durable identity as the interaction, not the list offset.
            var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
            const tag = if (main) "crumb_main" else std.mem.print(
                &tag_bytes,
                WORKER_TAG_PREFIX ++ "{s}",
                .{name},
            ) catch unreachable; // Sized for the prefix and the longest accepted id.
            try ymui.element.box_open(ctx, id, .{
                .tag = tag,
                .semantic = .list_item,
                .width = .grow,
                .height = .{ .fixed = sizes.chip },
                .align_y = .center,
                .gap = .sm,
                .padding_x = .sm,
                .clip_x = true,
                .fill = if (hit.hovered) .hover else if (row == menu.cursor) .selection else .none,
            });
            if (row == active) {
                const icon: ymui.command.Icon = .check;
                _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon });
            }
            _ = try ymui.label(ctx, @src(), name, .{ .wrap = .none });
            if (main) _ = try ymui.label(ctx, @src(), session, .{ .wrap = .none });
            const note = if (main) main_note else @tagName(workers.states[row - 1]);
            _ = try ymui.label(ctx, @src(), note, .{ .color = .muted, .wrap = .none });
            ymui.box_end(ctx);
            if (hit.fired()) return menu.pick(ctx, row);
        }
        if (workers.count == 0) {
            _ = try ymui.label(ctx, @src(), "No workers", .{
                .color = .muted,
                .tag = "crumb_empty",
            });
        }
        return null;
    }
};

fn inside(ctx: *Context, id: Id, point: ymui.metrics.Point) bool {
    const rect = ctx.box_of(id) orelse return false;
    return rect.contains(point);
}
