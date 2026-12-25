//! The Profiler: where a session spent its time, tokens and context. Totals, one bar per turn of
//! the focused run, a time axis with one lane per run, the context of the focused run, the
//! statistics per tool and per run, and the audit of the prompt cache. The numbers come from
//! `x-ymir/session/profile`; `profiler_model.zig` computes what is shown.

const std = @import("std");
const ymir_client = @import("ymir_client");
const titan = @import("titan");
const model_file = @import("profiler_model.zig");
const sidebar = @import("../../layouts/sidebar/sidebar.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const wire = ymir_client.wire;
const Context = titan.Context;
const Id = titan.Id;
const Rect = titan.metrics.Rect;
const ColorToken = titan.command.ColorToken;
const elements = titan.elements;
const element = titan.element;
const div = elements.div;
const components = titan.components;
const page_tabs = @import("../settings/page_tabs.zig");
const Model = model_file.Model;
const Pick = model_file.Pick;
const Scale = model_file.Scale;
const Lane = model_file.Lane;
const Column = model_file.Column;
const Table = model_file.Table;
pub const Error = titan.Canvas.Error;

const MODAL_W = 1400;
const MODAL_H = 920;
/// The server sends no more lanes than this.
const LANES_MAX = 64;
/// Past this many lanes, the runs that workers started start folded.
const FOLD_OVER = 30;
const LIVE_MS = 5_000;
/// Live asks again when a request has no reply for this long (a lost link).
const REPLY_MS_MAX = 30_000;
const DEPTH_SHOWN_MAX = 8;
const DETAIL_BYTES_MAX = 1024;
/// Below these widths the totals take two rows, and the zone details go below the table.
/// Logical pixels, and cells.
const TILES_WIDTH = 760;
const TILES_CELLS = 90;
const SIDE_WIDTH = 1040;
const SIDE_CELLS = 110;
/// The height of the title, the toolbar, the totals, the tabs and the gaps around the parts.
const FRAME_HEIGHT = 216;
const FRAME_LINES = 14;
const FAILED_BYTES_MAX = 160;
const WHEEL_ZOOM = 1.25;
const BUTTON_ZOOM = 0.5;
/// A press that moves less than this is a click.
const DRAG_MIN = 3;

/// Utility surface hosting mode (Modal dialog vs Center pane tab, #3355 / #3359).
pub const SurfaceMode = enum { modal, center_tab };

/// Pending surface or cross-utility navigation action consumed by the host shell (`app.zig`).
pub const SurfaceAction = enum { none, expand_to_tab, pop_to_modal, close, open_usage };

pub const Tab = enum { tools, runs, audit };

const BOTTOM_SIDE: element.Sides = .{ .top = false, .bottom = true, .left = false, .right = false };
const RIGHT_SIDE: element.Sides = .{ .top = false, .bottom = false, .left = false, .right = true };
const TOP_SIDE: element.Sides = .{ .top = true, .bottom = false, .left = false, .right = false };

const Drag = union(enum) {
    none,
    /// Moves the time axis: the pointer and the scale at the press.
    pan: struct { x: f32, scale: Scale, moved: bool = false },
    /// Selects turns of the strip.
    brush: struct { from: u32, to: u32 },
};
/// The sizes of the parts, in layout units.
const Sizes = struct {
    unit: f32,
    strip: f32,
    ruler: f32,
    names: f32,
    lane: f32,
    turn_y: f32,
    turn_h: f32,
    tool_y: f32,
    tool_h: f32,
    depth: f32,
    plot: f32,
    bottom: f32,
    info: f32,
    row: f32,
    /// Zones under this width join.
    narrow: f32,
    tick: f32,

    fn of(metrics: *const titan.metrics.Metrics) Sizes {
        if (metrics.unit != .pixel) return .{
            .unit = 1,
            .strip = 3,
            .ruler = 1,
            .names = 28,
            .lane = 2,
            .turn_y = 0,
            .turn_h = 1,
            .tool_y = 1,
            .tool_h = 1,
            .depth = 1,
            .plot = 3,
            .bottom = 9,
            .info = 40,
            .row = 1,
            .narrow = 2,
            .tick = 10,
        };
        const s = metrics.line / 20;
        return .{
            .unit = s,
            .strip = 54 * s,
            .ruler = 18 * s,
            .names = 210 * s,
            .lane = 34 * s,
            .turn_y = 3 * s,
            .turn_h = 14 * s,
            .tool_y = 19 * s,
            .tool_h = 11 * s,
            .depth = 12 * s,
            .plot = 84 * s,
            .bottom = 230 * s,
            .info = 420 * s,
            .row = metrics.control_height(.default),
            .narrow = 6 * s,
            .tick = 80 * s,
        };
    }
};

pub const ProfilerView = struct {
    open: bool = false,
    /// The profiler is a tab of the center, not a modal.
    popped: bool = false,
    surface_action: SurfaceAction = .none,
    category: model_file.ZoneCategory = .all,
    /// The next sync asks the server for the profile.
    fetch_wanted: bool = false,
    loading: bool = false,
    failed_bytes: [FAILED_BYTES_MAX]u8 = undefined,
    failed_len: u8 = 0,
    session_bytes: [ymir_client.client.SESSION_ID_BYTES_MAX]u8 = undefined,
    session_len: u8 = 0,
    /// Holds the reply and `model`.
    arena: ?std.heap.ArenaAllocator = null,
    model: Model = .{},
    loaded_ms: i64 = 0,
    asked_ms: i64 = 0,
    scale: Scale = .{},
    /// The view follows the whole session until the user zooms or moves it.
    fitted: bool = true,
    focus: u32 = 0,
    picked: ?Pick = null,
    /// The row of `model.tools` that stays bright; the others are dimmed.
    tool: ?u32 = null,
    folded: [LANES_MAX]bool = @splat(false),
    tab: Tab = .tools,
    sorts: std.EnumArray(Table, ?model_file.Sort) = .init(.{
        .tools = .{ .column = .total, .descending = true },
        .runs = null,
    }),
    drag: Drag = .none,
    /// The boxes of the last frame that read the pointer.
    nav: Id = .none,
    strip: Id = .none,
    tracks: [LANES_MAX]Id = @splat(.none),

    pub fn deinit(view: *ProfilerView) void {
        if (view.arena) |*arena| arena.deinit();
        view.* = .{};
    }

    pub fn modal_max_size(metrics: *const titan.metrics.Metrics) titan.metrics.Size {
        if (metrics.unit != .pixel) return .{ .width = 160, .height = 50 };
        const s = metrics.line / 20;
        return .{ .width = MODAL_W * s, .height = MODAL_H * s };
    }

    pub fn open_modal(view: *ProfilerView, session: []const u8) void {
        if (!std.mem.eql(u8, session, view.session_id())) {
            const sorts = view.sorts;
            const popped = view.popped;
            view.deinit();
            view.sorts = sorts;
            view.popped = popped;
            const len = @min(session.len, view.session_bytes.len);
            @memcpy(view.session_bytes[0..len], session[0..len]);
            view.session_len = @intCast(len);
        }
        view.open = true;
        view.surface_action = .none;
        view.refresh();
    }

    /// Returns whether the Profiler is hosted as a modal dialog or a center pane tab.
    pub fn surface_mode(view: *const ProfilerView) SurfaceMode {
        return if (view.popped) .center_tab else .modal;
    }

    /// Switches the hosting surface between `.modal` and `.center_tab` while keeping state.
    pub fn set_surface_mode(view: *ProfilerView, mode: SurfaceMode) void {
        view.popped = mode == .center_tab;
    }

    /// Consumes any pending surface transition or cross-utility navigation request.
    pub fn take_surface_action(view: *ProfilerView) SurfaceAction {
        const action = view.surface_action;
        view.surface_action = .none;
        return action;
    }

    /// Draws the Profiler inside its centered modal dialog shell when in `.modal` mode.
    pub fn draw_modal(
        view: *ProfilerView,
        ctx: *Context,
        live: *bool,
        now_ms: i64,
        inset_px: f32,
    ) Error!components.Dialog.Result {
        var closed_modal = false;
        const modal = components.Dialog.new()
            .inset(inset_px)
            .max_size(modal_max_size(&ctx.metrics))
            .padding(.none)
            .tag("profiler_modal")
            .close_on_escape(false);
        const result = try modal.begin(
            ctx,
            @src(),
            if (view.popped) &closed_modal else &view.open,
        );
        if (result.card != null) {
            defer modal.end(ctx);
            try view.draw(ctx, live, now_ms, result.size);
        }
        return result;
    }

    pub fn close(view: *ProfilerView, ctx: *Context) void {
        view.open = false;
        view.surface_action = .close;
        view.drag = .none;
        ctx.focus = .none;
        ctx.refresh(@src());
    }
    /// Closes the page and its tab if they show another session than `session`.
    pub fn close_other(view: *ProfilerView, session: []const u8) void {
        if (std.mem.eql(u8, session, view.session_id())) return;
        view.open = false;
        view.popped = false;
        view.drag = .none;
        view.fetch_wanted = false;
    }

    fn session_id(view: *const ProfilerView) []const u8 {
        return view.session_bytes[0..view.session_len];
    }

    fn failed(view: *const ProfilerView) []const u8 {
        return view.failed_bytes[0..view.failed_len];
    }

    fn refresh(view: *ProfilerView) void {
        view.fetch_wanted = view.session_len > 0;
        view.loading = view.fetch_wanted;
    }

    /// The session to ask for, once for each wish.
    pub fn take_fetch(view: *ProfilerView) ?[]const u8 {
        if (!view.fetch_wanted) return null;
        view.fetch_wanted = false;
        return view.session_id();
    }

    pub fn set_failed(view: *ProfilerView, message: []const u8) void {
        view.loading = false;
        const len = @min(message.len, view.failed_bytes.len);
        @memcpy(view.failed_bytes[0..len], message[0..len]);
        view.failed_len = @intCast(len);
    }

    /// Takes `arena`, which holds `result`. The focus, the pick and the folded runs stay on
    /// their runs.
    pub fn set_profile(
        view: *ProfilerView,
        arena: std.heap.ArenaAllocator,
        result: wire.XSessionProfileResult,
        now_ms: i64,
    ) Allocator.Error!void {
        var next = arena;
        errdefer next.deinit();
        const model: Model = try .init(next.allocator(), result);
        const old = view.model;
        const first = old.lanes.len == 0;
        var folded: [LANES_MAX]bool = @splat(false);
        for (model.lanes, 0..) |lane, i| {
            if (i >= LANES_MAX) break;
            folded[i] = if (lane_of(&old, lane.run)) |was|
                view.folded[was]
            else
                first and model.lanes.len > FOLD_OVER and lane.depth == 1 and lane.turns.len > 0;
        }
        if (view.picked) |*pick| {
            if (pick.lane < old.lanes.len) {
                if (lane_of(&model, old.lanes[pick.lane].run)) |lane| {
                    const valid = switch (pick.kind) {
                        .turn => pick.index < model.lanes[lane].turns.len,
                        .tool => pick.index < model.lanes[lane].tools.len,
                    };
                    if (valid)
                        pick.lane = lane
                    else
                        view.picked = null;
                } else view.picked = null;
            } else view.picked = null;
        }
        if (view.focus < old.lanes.len)
            view.focus = lane_of(&model, old.lanes[view.focus].run) orelse 0;
        if (view.tool) |tool| {
            view.tool = for (model.tools, 0..) |stat, i| {
                if (std.mem.eql(u8, stat.name, old.tools[tool].name)) break @intCast(i);
            } else null;
        }
        if (view.arena) |*last| last.deinit();
        view.arena = next;
        view.model = model;
        view.folded = folded;
        view.loaded_ms = now_ms;
        view.loading = false;
        view.failed_len = 0;
        view.drag = .none;
        if (view.fitted) view.fit();
    }

    fn lane_of(model: *const Model, run: []const u8) ?u32 {
        for (model.lanes, 0..) |lane, i| {
            if (i < LANES_MAX and std.mem.eql(u8, lane.run, run)) return @intCast(i);
        }
        return null;
    }

    fn fit(view: *ProfilerView) void {
        view.scale = .fit(view.model.start, view.model.end);
        view.fitted = true;
    }

    fn zoom(view: *ProfilerView, ms: f64, factor: f64) void {
        if (view.scale.unset()) return;
        const all: f64 = @floatFromInt(view.model.end - view.model.start);
        view.scale.zoom(ms, factor, all);
        view.fitted = false;
    }

    fn focused(view: *const ProfilerView) *const Lane {
        return &view.model.lanes[@min(view.focus, view.model.lanes.len - 1)];
    }

    // Input

    /// Reads the pointer over the time axis and the strip before they draw.
    fn take_input(view: *ProfilerView, ctx: *Context) void {
        const nav = ctx.target_of(view.nav);
        const strip = ctx.target_of(view.strip);
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .wheel => |wheel| {
                    const box = (nav orelse continue).box;
                    if (!ctx.hovered(nav.?) or !box.contains(wheel.position)) continue;
                    const part = (wheel.position.x - box.x) / box.width;
                    if (wheel.delta.y != 0) {
                        const factor = std.math.pow(f64, WHEEL_ZOOM, wheel.delta.y);
                        view.zoom(view.scale.at(part), factor);
                    }
                    if (wheel.delta.x != 0) {
                        view.scale.move(wheel.delta.x * 0.03 * view.scale.span());
                        view.fitted = false;
                    }
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                },
                .pinch => |pinch| {
                    const box = (nav orelse continue).box;
                    if (!ctx.hovered(nav.?) or pinch.scale <= 0) continue;
                    view.zoom(
                        view.scale.at((pinch.position.x - box.x) / box.width),
                        1 / @as(f64, pinch.scale),
                    );
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                },
                .mouse => |mouse| {
                    if (mouse.button != .left) continue;
                    if (mouse.action == .press) {
                        if (nav != null and ctx.hovered(nav.?) and
                            nav.?.box.contains(mouse.position))
                        {
                            ctx.capture_set(view.nav);
                            view.drag = .{ .pan = .{ .x = mouse.position.x, .scale = view.scale } };
                        } else if (strip != null and ctx.hovered(strip.?) and
                            strip.?.box.contains(mouse.position))
                        {
                            const turn = view.turn_at(strip.?.box, mouse.position.x) orelse
                                continue;
                            ctx.capture_set(view.strip);
                            view.drag = .{ .brush = .{ .from = turn, .to = turn } };
                        } else continue;
                    } else {
                        const drag = view.drag;
                        view.drag = .none;
                        // A press and its release in one frame leave the capture set.
                        ctx.capture_release(view.nav);
                        ctx.capture_release(view.strip);
                        switch (drag) {
                            .none => continue,
                            .pan => |pan| if (!pan.moved) {
                                view.picked = switch (view.zone_at(ctx, mouse.position)) {
                                    .zone => |pick| pick,
                                    .none, .many => null,
                                };
                                if (view.picked) |pick| view.focus = pick.lane;
                            },
                            .brush => |brush| view.show_turns(brush.from, brush.to),
                        }
                    }
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                },
                .motion => |motion| {
                    switch (view.drag) {
                        .none => continue,
                        .pan => |*pan| {
                            const box = (nav orelse continue).box;
                            const dx = motion.position.x - pan.x;
                            if (@abs(dx) >= DRAG_MIN) pan.moved = true;
                            if (!pan.moved) continue;
                            view.scale = pan.scale;
                            view.scale.move(-dx / box.width * pan.scale.span());
                            view.fitted = false;
                        },
                        .brush => |*brush| {
                            const box = (strip orelse continue).box;
                            brush.to = view.turn_at(box, motion.position.x) orelse continue;
                        },
                    }
                    ctx.refresh(@src());
                },
                else => {},
            }
        }
    }

    fn turn_at(view: *const ProfilerView, box: Rect, x: f32) ?u32 {
        const turns: f32 = @floatFromInt(view.focused().turns.len);
        if (turns == 0) return null;
        const at = std.math.clamp((x - box.x) / box.width, 0, 1) * turns;
        return @min(@as(u32, @intFromFloat(at)), @as(u32, @intFromFloat(turns)) - 1);
    }

    fn show_turns(view: *ProfilerView, a: u32, b: u32) void {
        const turns = view.focused().turns;
        const first = turns[@min(a, b)];
        const last = turns[@max(a, b)];
        view.scale = .fit(first.start, @max(last.end, last.answer));
        view.fitted = false;
        if (a == b) view.picked = .{ .kind = .turn, .lane = view.focus, .index = a };
    }

    const Hit = union(enum) { none, zone: Pick, many: u32 };

    fn zone_at(view: *const ProfilerView, ctx: *const Context, at: titan.metrics.Point) Hit {
        const sizes: Sizes = .of(&ctx.metrics);
        for (view.model.lanes, 0..) |*lane, i| {
            if (i >= LANES_MAX) break;
            const target = ctx.target_of(view.tracks[i]) orelse continue;
            if (!target.box.contains(at)) continue;
            const y = at.y - target.box.y;
            const kind: model_file.Kind =
                if (y >= sizes.turn_y and y < sizes.turn_y + sizes.turn_h)
                    .turn
                else if (y >= sizes.tool_y and y < sizes.tool_y + sizes.tool_h)
                    .tool
                else
                    return .none;
            const x = at.x - target.box.x;
            var row = view.blocks(lane, kind, target.box.width, sizes);
            var hit: Hit = .none;
            // Calls that run together overlap: the last one drawn is on top.
            while (row.next()) |block| {
                if (x < block.x0 - 1 or x > block.x1 + 1) continue;
                hit = if (block.count > 1)
                    .{ .many = block.count }
                else
                    .{ .zone = .{ .kind = kind, .lane = @intCast(i), .index = block.first } };
            }
            return hit;
        }
        return .none;
    }

    fn blocks(
        view: *const ProfilerView,
        lane: *const Lane,
        kind: model_file.Kind,
        width: f32,
        sizes: Sizes,
    ) model_file.Blocks {
        return .{
            .lane = lane,
            .kind = kind,
            .scale = view.scale,
            .width = width,
            .narrow = sizes.narrow,
        };
    }

    // Drawing

    pub fn draw(
        view: *ProfilerView,
        ctx: *Context,
        live: *bool,
        now_ms: i64,
        size: titan.metrics.Size,
    ) Error!void {
        defer if (view.fetch_wanted) {
            view.asked_ms = now_ms;
        };
        if (live.*) {
            const wait_ms: i64 = if (view.loading) REPLY_MS_MAX else LIVE_MS;
            const left_ms = @max(view.loaded_ms, view.asked_ms) + wait_ms - now_ms;
            if (left_ms > 0) {
                ctx.wake_at(ctx.now_ms +| @as(u64, @intCast(left_ms)), @src());
            } else {
                view.refresh();
                ctx.refresh(@src());
            }
        }
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var sizes: Sizes = .of(&ctx.metrics);
        // The lanes keep most of a narrow window; the names shrink with an ellipsis.
        sizes.names = @min(sizes.names, @floor(size.width * 0.28));
        const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .w(.{ .fixed = size.width }).h(.{ .fixed = size.height })
            .fill_override(tokens.canvas));
        defer root.end(ctx);
        {
            const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .w(.grow).px(.md).py(.xs).items_center().gap(.sm)
                .fill_override(tokens.surface_2)
                .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
            defer hdr.end(ctx);
            _ = try titan.label(ctx, @src(), "Profiler", .{
                .tag = "profiler_title",
                .role = .ui,
                .color = .strong,
                .mods = .{ .bold = true },
                .wrap = .none,
            });
            var state_buf: [256]u8 = undefined;
            var sw: Writer = .fixed(&state_buf);
            view.write_state(&sw) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            try components.CutLabel.show(ctx, @src(), sw.buffered(), .{
                .tag = "profiler_state",
                .role = .small,
                .color = if (view.failed_len > 0) .danger_text else .muted,
            });
            const show_usage = size.width >= ctx.metrics.px(980, 100);
            if (show_usage and try titan.Button.draw(ctx, @src(), "Usage", .{
                .tag = "profiler_open_usage",
                .variant = .subtle,
                .size = .medium,
                .role = .small,
            })) {
                view.surface_action = .open_usage;
                ctx.refresh(@src());
            }
            const was_popped = view.popped;
            try page_tabs.pop_button(ctx, &view.popped, "profiler_pop_out");
            if (view.popped != was_popped) {
                view.surface_action = if (view.popped) .expand_to_tab else .pop_to_modal;
            }
            // The tab of a popped page has the close button.
            if (!view.popped and try titan.IconButton.button(ctx, @src(), .close, .{
                .tag = "profiler_close",
                .tooltip_text = "Close (Esc)",
                .accessible_label = "Close",
            })) return view.close(ctx);
        }
        if (!view.model.empty()) view.take_input(ctx);
        try view.draw_toolbar(ctx, live, size.width);
        if (view.model.empty()) return view.draw_empty(ctx);

        // A window with too little height scrolls the parts; none of them gets lost.
        const parts = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_parts").w(.grow).h(.grow).min_h(0).overflow_y_scroll());
        defer parts.end(ctx);
        const narrow = size.width < ctx.metrics.px(SIDE_WIDTH, SIDE_CELLS);
        try view.draw_strip(ctx, sizes);
        try view.draw_tiles(ctx, size.width);
        try view.draw_timeline(ctx, sizes);
        try view.draw_plot(ctx, sizes);
        // A low window shortens the table first, down to its head and three rows.
        const above = ctx.metrics.px(FRAME_HEIGHT, FRAME_LINES) + sizes.strip + sizes.ruler +
            2 * sizes.lane + sizes.plot;
        const share = @min(sizes.bottom, size.height * 0.30, size.height - above);
        const high = @max(5 * sizes.row, share);
        const bottom = try elements.open(ctx).begin_and_close(ctx, if (narrow)
            div().at(@src()).flex_col().w(.grow)
        else
            div().at(@src()).flex_row().w(.grow).h(.{ .fixed = high }));
        defer bottom.end(ctx);
        {
            const table_pane = try elements.open(ctx).begin_and_close(
                ctx,
                div().at(@src()).flex_col().w(.grow).h(.{ .fixed = high }).min_w(0)
                    .border(.hairline)
                    .border_sides(if (narrow) BOTTOM_SIDE else RIGHT_SIDE)
                    .border_override(tokens.border_soft),
            );
            defer table_pane.end(ctx);
            try view.draw_tabs(ctx);
            switch (view.tab) {
                .tools => try view.draw_table(ctx, sizes, .tools),
                .runs => try view.draw_table(ctx, sizes, .runs),
                .audit => try view.draw_audit(ctx, sizes, size.width),
            }
        }
        if (view.tab == .audit) return;
        try view.draw_info(ctx, if (narrow) .grow else .{ .fixed = sizes.info });
    }

    fn draw_toolbar(view: *ProfilerView, ctx: *Context, live: *bool, width: f32) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const bar = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .w(.grow).px(.md).py(.xs).items_center().gap(.sm)
            .fill_override(tokens.surface_2)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
        defer bar.end(ctx);
        if (width >= ctx.metrics.px(780, 88)) {
            const cats = std.enums.values(model_file.ZoneCategory);
            for (cats, 0..) |cat, ci| {
                var cat_tag: [24]u8 = undefined;
                const tag_str = std.mem.print(&cat_tag, "profiler_cat_{d}", .{ci}) catch "";
                if (try titan.Button.draw(ctx, @src(), cat.label(), .{
                    .key = .{ .number = ci },
                    .tag = tag_str,
                    .variant = .subtle,
                    .size = .medium,
                    .role = .small,
                    .on = view.category == cat,
                })) {
                    view.category = cat;
                    ctx.refresh(@src());
                }
            }
        }
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Toggle.draw(ctx, @src(), "Live", live, .{ .tag = "profiler_live" })) {
            if (live.*) view.refresh();
            ctx.refresh(@src());
        }
        const still = view.model.empty();
        const middle = view.scale.at(0.5);
        const pixels = ctx.metrics.unit == .pixel;
        inline for (.{
            .{ "Zoom -", "profiler_zoom_out", titan.command.Icon.minus, "Zoom out" },
            .{ "Zoom +", "profiler_zoom_in", titan.command.Icon.plus, "Zoom in" },
            .{ "Fit", "profiler_fit", null, "" },
            .{ "Refresh", "profiler_refresh", null, "" },
        }, 0..) |button, i| {
            const icon: ?titan.command.Icon = button[2];
            const pressed = if (pixels and icon != null)
                try titan.IconButton.button(ctx, @src(), icon.?, .{
                    .key = .{ .number = i },
                    .shape = .fixed,
                    .side = titan.IconButton.side_of(&ctx.metrics, .medium),
                    .tag = button[1],
                    .tooltip_text = button[3],
                    .disabled = still,
                })
            else
                try titan.Button.wide(ctx, @src(), button[0], .{
                    .key = .{ .number = i },
                    .tag = button[1],
                    .variant = .subtle,
                    .disabled = i < 3 and still,
                });
            if (pressed) {
                switch (i) {
                    0 => view.zoom(middle, 1 / BUTTON_ZOOM),
                    1 => view.zoom(middle, BUTTON_ZOOM),
                    2 => view.fit(),
                    3 => view.refresh(),
                    else => comptime unreachable,
                }
                ctx.refresh(@src());
            }
        }
    }

    fn write_state(view: *const ProfilerView, w: *Writer) Writer.Error!void {
        if (view.failed_len > 0)
            return w.print("Could not read the profile: {s}", .{view.failed()});
        if (view.model.empty()) return w.writeAll(if (view.loading) "Reading…" else "");
        const from: i64 = @intFromFloat(@max(view.scale.t0, 0));
        const to: i64 = @intFromFloat(@max(view.scale.t1, 0));
        try model_file.write_date(w, from);
        try w.writeAll(" ");
        try model_file.write_clock(w, from, true);
        try w.writeAll(" → ");
        if (to - from >= std.time.ms_per_day) {
            try model_file.write_date(w, to);
            try w.writeAll(" ");
        }
        try model_file.write_clock(w, to, true);
        try w.writeAll(" · ");
        const shown = @min(to, view.model.end) - @max(from, view.model.start);
        try model_file.write_duration(w, @max(shown, 0));
        try w.writeAll(" shown of ");
        try model_file.write_duration(w, view.model.end - view.model.start);
        if (view.model.truncated) try w.writeAll(" · older calls are not shown");
        if (view.loading) try w.writeAll(" · reading…");
    }

    fn draw_empty(view: *ProfilerView, ctx: *Context) Error!void {
        const read_failed = view.failed_len > 0;
        if (view.loading and !read_failed) {
            return components.LoadingRow.show(ctx, @src(), "Reading the session…", .{
                .tag = "profiler_empty",
            });
        }
        const state = if (read_failed)
            components.EmptyState.failure("The profile is not available")
                .description("Press Retry to read it again.").action("Retry")
        else
            components.EmptyState.new("No model calls to show")
                .description("Send a prompt, then press Refresh.").action("Refresh");
        if (try state.tag("profiler_empty").show(ctx, @src())) {
            view.refresh();
            ctx.refresh(@src());
        }
    }

    fn draw_tiles(view: *ProfilerView, ctx: *Context, width: f32) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const all = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_kpis").w(.grow)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
        defer all.end(ctx);
        const names = [_][]const u8{
            "Cost", "Tokens", "Cache hit", "Max context", "TTFT / Folds", "Turns",
        };
        const narrow = width < ctx.metrics.px(TILES_WIDTH, TILES_CELLS);
        const in_row: usize = if (narrow) 3 else names.len;
        const t = view.model.total;
        var runs: u32 = 0;
        for (view.model.totals) |lane| {
            if (lane.turns > 0) runs += 1;
        }
        var first: usize = 0;
        while (first < names.len) : (first += in_row) {
            const no_sides: element.Sides = .{
                .top = false,
                .bottom = false,
                .left = false,
                .right = false,
            };
            const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(first)
                .flex_row().w(.grow)
                .border(.hairline)
                .border_sides(if (first > 0) TOP_SIDE else no_sides)
                .border_override(tokens.border_soft));
            defer row.end(ctx);
            for (names[first..][0..in_row], first..) |name, i| {
                var value_buffer: [32]u8 = undefined;
                var sub_buffer: [96]u8 = undefined;
                var value: Writer = .fixed(&value_buffer);
                var sub: Writer = .fixed(&sub_buffer);
                write_tile(&value, &sub, i, t, &view.model, runs) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
                const hit = if (i == 2) t.hit() else null;
                const val_color: ColorToken = if (hit) |share| hit_color(share) else .strong;
                const last_in_row = (i - first) + 1 == in_row;
                const cell = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .key(i).semantic(.group).flex_col().flex_1().min_w(0).px(.md).py(.sm).gap(.xs)
                    .fill_override(tokens.canvas)
                    .border(.hairline)
                    .border_sides(if (last_in_row) no_sides else RIGHT_SIDE)
                    .border_override(tokens.border_soft));
                defer cell.end(ctx);
                try components.CutLabel.show(ctx, @src(), name, .{
                    .key = .{ .number = i },
                    .role = .small,
                    .color = .faint_text,
                });
                try components.CutLabel.show(ctx, @src(), value.buffered(), .{
                    .key = .{ .number = i },
                    .role = .ui,
                    .color = val_color,
                    .mods = .{ .bold = true },
                });
                if (sub.buffered().len > 0) {
                    try components.CutLabel.show(ctx, @src(), sub.buffered(), .{
                        .key = .{ .number = i },
                        .role = .small,
                        .color = .muted,
                    });
                }
            }
        }
    }

    fn write_tile(
        value: *Writer,
        sub: *Writer,
        index: usize,
        t: model_file.Totals,
        model: *const Model,
        runs: u32,
    ) Writer.Error!void {
        const main = model.totals[0];
        switch (index) {
            0 => {
                if (t.cost_micros > 0) {
                    try model_file.write_money(value, t.cost_micros);
                    if (t.costs < t.turns) try value.writeAll("+");
                    try model_file.write_count(sub, @intFromFloat(t.equiv));
                    try sub.writeAll(" input-equiv");
                } else {
                    try model_file.write_count(value, @intFromFloat(t.equiv));
                    try sub.writeAll("input-equivalent tokens");
                }
            },
            1 => {
                try model_file.write_count(value, t.tokens());
                try sub.writeAll("in ");
                try model_file.write_count(sub, t.input + t.cache_write);
                try sub.writeAll(" · out ");
                try model_file.write_count(sub, t.output);
            },
            2 => {
                if (t.hit()) |hit|
                    try value.print("{d:.0}%", .{hit * 100})
                else
                    try value.writeAll("-");
                try model_file.write_count(sub, t.cache_read);
                try sub.print(" read · {d} breaks", .{t.breaks});
            },
            3 => {
                try model_file.write_count(value, t.context_max);
                try sub.writeAll("main ");
                try model_file.write_count(sub, main.context_max);
                try sub.print(" · {d} folds", .{t.folds});
            },
            4 => {
                if (model.ttft_p50_ms > 0) {
                    try model_file.write_duration(value, model.ttft_p50_ms);
                    try sub.writeAll("p95 ");
                    try model_file.write_duration(sub, model.ttft_p95_ms);
                    try sub.print(" · {d} folds", .{t.folds});
                } else {
                    try value.print("{d}", .{t.folds});
                    try sub.print("main {d}", .{main.folds});
                }
            },
            5 => {
                try value.print("{d}", .{t.turns});
                try sub.print("{d} runs · ", .{runs});
                try model_file.write_duration(sub, t.busy_ms);
            },
            else => unreachable,
        }
    }

    /// Full-session activity minimap: one bar per turn/bucket with a viewport window overlay.
    fn draw_strip(view: *ProfilerView, ctx: *Context, sizes: Sizes) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .tag("profiler_turn_strip").w(.grow).h(.{ .fixed = sizes.strip })
            .fill_override(tokens.code)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft)
            .overflow_hidden());
        defer box.end(ctx);
        const canvas = try titan.canvas_begin(ctx, @src(), .{
            .label = "Turns of the focused run",
        });
        defer titan.canvas_end(ctx);
        view.strip = canvas.id;
        const area = canvas.last_box orelse return;
        const turns = view.focused().turns;
        if (turns.len == 0 or area.width < 1) return;
        const bars_max: usize = @intFromFloat(@max(1, @floor(area.width / (3 * sizes.unit))));
        const each = std.math.divCeil(usize, turns.len, bars_max) catch unreachable;
        const count = std.math.divCeil(usize, turns.len, each) catch unreachable;
        var top: f64 = 1;
        for (0..count) |i| {
            const rest = turns[i * each ..];
            top = @max(top, bar_cost(rest[0..@min(each, rest.len)]));
        }
        const pitch = area.width / @as(f32, @floatFromInt(turns.len));
        const pad = if (ctx.metrics.unit == .pixel) 4 * sizes.unit else 0;
        const high = area.height - 2 * pad;
        for (0..count) |i| {
            const group = turns[i * each ..][0..@min(each, turns.len - i * each)];
            var hits: model_file.Totals = .{};
            for (group) |turn| {
                hits.input += turn.input;
                hits.cache_read += turn.cache_read;
                hits.cache_write += turn.cache_write;
            }
            const from: f64 = @floatFromInt(group[0].start);
            const final = group[group.len - 1];
            const to: f64 = @floatFromInt(@max(final.end, final.answer));
            const shown = to >= view.scale.t0 and from <= view.scale.t1;
            const share: f32 = @floatCast(bar_cost(group) / top);
            const height = @max(sizes.unit, share * high);
            const x = @as(f32, @floatFromInt(i * each)) * pitch;
            const width = @as(f32, @floatFromInt(group.len)) * pitch;
            try rect(canvas, .{
                .x = x,
                .y = pad + high - height,
                .width = @max(width - @min(sizes.unit, width * 0.3), 0.5),
                .height = height,
            }, .{
                .fill = if (hits.hit()) |hit| hit_color(hit) else .muted,
                .alpha = if (shown) 0.85 else 0.3,
            });
        }
        // Viewport window indicator when zoomed (`prof-mm-win`).
        if (!view.fitted and !view.scale.unset() and turns.len > 0) {
            var win_lo: ?f32 = null;
            var win_hi: f32 = 0;
            for (turns, 0..) |turn, ti| {
                const t_from: f64 = @floatFromInt(turn.start);
                const t_to: f64 = @floatFromInt(@max(turn.end, turn.answer));
                if (t_to >= view.scale.t0 and t_from <= view.scale.t1) {
                    const x0 = @as(f32, @floatFromInt(ti)) * pitch;
                    const x1 = @as(f32, @floatFromInt(ti + 1)) * pitch;
                    if (win_lo == null) win_lo = x0;
                    win_hi = @max(win_hi, x1);
                }
            }
            if (win_lo) |lo| {
                const w = @max(win_hi - lo, 2 * sizes.unit);
                const edge_w = @max(1.5 * sizes.unit, 1);
                try rect(canvas, .{ .x = lo, .y = 0, .width = w, .height = area.height }, .{
                    .fill_rgba = tokens.accent_soft,
                });
                try rect(canvas, .{ .x = lo, .y = 0, .width = edge_w, .height = area.height }, .{
                    .fill_rgba = tokens.accent,
                });
                try rect(canvas, .{
                    .x = @max(lo, lo + w - edge_w),
                    .y = 0,
                    .width = edge_w,
                    .height = area.height,
                }, .{ .fill_rgba = tokens.accent });
            }
        }
        switch (view.drag) {
            .brush => |brush| {
                const a: f32 = @floatFromInt(@min(brush.from, brush.to));
                const b: f32 = @floatFromInt(@max(brush.from, brush.to) + 1);
                try rect(canvas, .{
                    .x = a * pitch,
                    .width = (b - a) * pitch,
                    .height = area.height,
                }, .{ .fill_rgba = tokens.accent_soft });
            },
            .none, .pan => {},
        }
        const strip_target = ctx.target_of(canvas.id) orelse return;
        if (view.drag == .none and ctx.hovered(strip_target)) {
            const at = ctx.pointer_tracked(area);
            const turn = view.turn_at(area, at.x) orelse return;
            try view.draw_tip(ctx, at, .{ .zone = .{
                .kind = .turn,
                .lane = view.focus,
                .index = turn,
            } });
        }
    }

    fn draw_timeline(view: *ProfilerView, ctx: *Context, sizes: Sizes) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const panel = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_timeline_body").w(.grow).h(.grow).min_h(sizes.ruler + 2 * sizes.lane)
            .fill_override(tokens.canvas)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border)
            .overflow_hidden());
        defer panel.end(ctx);
        const panel_box = ctx.box_of(panel.id);

        {
            const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .w(.grow).h(.{ .fixed = sizes.ruler })
                .fill_override(tokens.surface_2)
                .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
            defer row.end(ctx);
            {
                const hdr_lbl = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().at(@src()).flex_row().w(.{ .fixed = sizes.names }).h(.grow)
                        .px(.sm).items_center().border(.hairline)
                        .border_sides(RIGHT_SIDE).border_override(tokens.border_soft),
                );
                defer hdr_lbl.end(ctx);
                _ = try titan.label(ctx, @src(), "Agent Lanes", .{
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
            }
            const canvas = try titan.canvas_begin(ctx, @src(), .{ .label = "Time" });
            defer titan.canvas_end(ctx);
            if (canvas.last_box) |area| try view.draw_ruler(canvas, area, sizes, true);
        }
        const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_lanes").w(.grow).h(.grow).min_h(0).overflow_y_scroll());
        const body_box = ctx.box_of(body.id);
        var hidden_under: ?i64 = null;
        for (view.model.lanes, 0..) |*lane, i| {
            if (i >= LANES_MAX) break;
            view.tracks[i] = .none;
            if (hidden_under) |depth| {
                if (lane.depth > depth) continue;
                hidden_under = null;
            }
            if (view.folded[i] and view.model.has_children(i)) hidden_under = lane.depth;
            try view.draw_lane(ctx, sizes, @intCast(i), body_box);
        }
        body.end(ctx);

        // The part of the lanes right of the names reads the wheel and the drags.
        if (panel_box) |box| {
            const nav_id = try ctx.make_id(@src(), .none);
            const nav = try elements.open(ctx).begin_and_close(ctx, div().with_id(nav_id)
                .tag("profiler_nav").attached().left(sizes.names).top(0).pointer_passthrough()
                .w(.{ .fixed = @max(1, box.width - sizes.names) }).h(.{ .fixed = box.height }));
            nav.end(ctx);
            view.nav = nav_id;
            const area = ctx.box_of(nav_id) orelse return;
            const target = ctx.target_of(nav_id) orelse return;
            if (view.drag != .none or !ctx.hovered(target)) return;
            const at = ctx.pointer_tracked(area);
            try view.draw_tip(ctx, at, view.zone_at(ctx, at));
        }
    }

    fn draw_ruler(
        view: *const ProfilerView,
        canvas: titan.Canvas,
        area: Rect,
        sizes: Sizes,
        labels: bool,
    ) Error!void {
        if (view.scale.unset() or area.width < 1) return;
        const step = view.scale.step(sizes.tick / area.width);
        var tick = view.scale.first_tick(step);
        const ticks_max: usize = @intFromFloat(area.width / sizes.tick + 2);
        for (0..ticks_max) |_| {
            const x: f32 = @floatCast(view.scale.part(@floatFromInt(tick)) * area.width);
            if (x > area.width) break;
            if (labels) {
                var buffer: [16]u8 = undefined;
                var w: Writer = .fixed(&buffer);
                (if (step >= std.time.ms_per_day)
                    model_file.write_date(&w, tick)
                else
                    model_file.write_clock(&w, tick, step < std.time.ms_per_min)) catch unreachable;
                try text(canvas, .{ .x = x + 3 * sizes.unit, .y = 0 }, w.buffered(), .{
                    .role = .small,
                    .color = .muted,
                });
            }
            if (canvas.ctx.metrics.unit == .pixel) try rect(canvas, .{
                .x = x,
                .width = sizes.unit,
                .height = area.height,
            }, .{ .fill = .border, .alpha = 0.6 });
            tick += step;
        }
    }

    fn draw_lane(
        view: *ProfilerView,
        ctx: *Context,
        sizes: Sizes,
        index: u32,
        body: ?Rect,
    ) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const lane = &view.model.lanes[index];
        const hairline: f32 = @floatFromInt(ctx.metrics.border(.hairline));
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
            .flex_row().w(.grow).h(.{ .fixed = sizes.lane + hairline })
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft)
            .bg(if (view.focus == index) .selection else .none));
        defer row.end(ctx);
        try view.draw_lane_name(ctx, sizes, index);
        const canvas = try titan.canvas_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .label = view.model.lane_name(index),
        });
        defer titan.canvas_end(ctx);
        view.tracks[index] = canvas.id;
        const area = canvas.last_box orelse return;
        if (area.width < 1) return;
        if (body) |b| if (area.y > b.y + b.height or area.y + area.height < b.y) return;
        try view.draw_ruler(canvas, area, sizes, false);

        // Vertical context-fold markers on the lane track (calm Targino warm amber).
        for (view.model.folds) |fold| {
            if (fold.lane != index) continue;
            const at = view.scale.part(@floatFromInt(lane.turns[fold.turn].start));
            if (at < 0 or at > 1) continue;
            try rect(canvas, .{
                .x = @as(f32, @floatCast(at)) * area.width,
                .width = @max(1.5 * sizes.unit, 1),
                .height = area.height,
            }, .{ .fill_rgba = tokens.tool, .alpha = 0.72 });
        }

        const hovered: ?Pick = if (view.drag == .none and ctx.pointer_in(area))
            switch (view.zone_at(ctx, ctx.pointer_position)) {
                .zone => |pick| pick,
                .none, .many => null,
            }
        else
            null;
        for ([_]model_file.Kind{ .turn, .tool }) |kind| {
            const y, const h = switch (kind) {
                .turn => .{ sizes.turn_y, sizes.turn_h },
                .tool => .{ sizes.tool_y, sizes.tool_h },
            };
            var blocks_left = view.blocks(lane, kind, area.width, sizes);
            while (blocks_left.next()) |block| {
                const pick: Pick = .{ .kind = kind, .lane = index, .index = block.first };
                const one = block.count == 1;
                const hot = one and std.meta.eql(hovered, pick);
                const picked = one and std.meta.eql(view.picked, pick);
                var fill_rgba = if (index == 0) tokens.accent_fill else tokens.purple;
                var border_rgba = if (index == 0) tokens.accent else tokens.purple;
                var bad = false;
                var measured = true;
                var alpha: f32 = if (!one) 0.42 else if (hot or picked) 0.94 else 0.78;
                switch (kind) {
                    .turn => {
                        measured = lane.turns[block.first].measured;
                        if (view.category != .all and view.category != .llm) alpha *= 0.24;
                    },
                    .tool => {
                        const tool = lane.tools[block.first];
                        const cat = model_file.tool_category(tool.name);
                        fill_rgba = tool_fill_rgba(tool.name, tokens);
                        border_rgba = fill_rgba;
                        bad = tool.@"error";
                        measured = tool.measured and tool.end > 0;
                        if (view.category != .all and view.category != cat) alpha *= 0.24;
                        if (view.tool) |only| {
                            if (!std.mem.eql(u8, view.model.tools[only].name, tool.name))
                                alpha *= 0.24;
                        }
                    },
                }
                const bounds: Rect = .{
                    .x = block.x0,
                    .y = y,
                    .width = @max(block.x1 - block.x0, sizes.unit),
                    .height = h,
                };
                const wide = bounds.width >= 4 * sizes.unit;
                try rect(canvas, bounds, .{
                    .fill_rgba = fill_rgba,
                    .stroke = if (picked) .strong else if (bad and one) .danger else .none,
                    .stroke_rgba = if (picked or (bad and one)) null else border_rgba,
                    .stroke_width = sizes.unit,
                    .alpha = alpha,
                    .radius = if (wide and ctx.metrics.unit == .pixel) 2 * sizes.unit else 0,
                });
                if (one and !measured and ctx.metrics.unit == .pixel) try rect(canvas, .{
                    .x = block.x0,
                    .y = y,
                    .width = @min(2 * sizes.unit, bounds.width),
                    .height = h,
                }, .{ .fill = .faint_text });
                if (one) try zone_label(ctx, canvas, lane, kind, block.first, bounds, sizes);
            }
        }
        for (view.model.folds) |fold| {
            if (fold.lane != index) continue;
            const at = view.scale.part(@floatFromInt(lane.turns[fold.turn].start));
            if (at < 0 or at > 1) continue;
            try rect(canvas, .{
                .x = @as(f32, @floatCast(at)) * area.width,
                .width = 2 * sizes.unit,
                .height = area.height,
            }, .{ .fill = .warning });
        }
    }

    /// The name of a wide zone inside it.
    fn zone_label(
        ctx: *Context,
        canvas: titan.Canvas,
        lane: *const Lane,
        kind: model_file.Kind,
        index: u32,
        bounds: Rect,
        sizes: Sizes,
    ) Error!void {
        // The tool row is lower than a line of text.
        if (kind == .tool and ctx.metrics.unit == .pixel) return;
        var number: [16]u8 = undefined;
        const name = switch (kind) {
            .turn => std.mem.print(&number, "{d}", .{index + 1}) catch unreachable,
            .tool => lane.tools[index].name,
        };
        const x = @max(bounds.x, 0);
        const room = bounds.x + bounds.width - x - 6 * sizes.unit;
        if (ctx.text_size(.small, name).width > room) return;
        try text(canvas, .{ .x = x + 3 * sizes.unit, .y = bounds.y + bounds.height / 2 }, name, .{
            .role = .small,
            .color = .strong,
            .baseline = .middle,
        });
    }

    fn draw_lane_name(view: *ProfilerView, ctx: *Context, sizes: Sizes, index: u32) Error!void {
        const lane = view.model.lanes[index];
        const totals = view.model.totals[index];
        const depth: f32 = @floatFromInt(std.math.clamp(lane.depth, 0, DEPTH_SHOWN_MAX));
        const parent = view.model.has_children(index);
        const arrow_id = try ctx.make_id(@src(), .{ .number = index });
        const arrow = if (parent) try element.interact(ctx, @src(), arrow_id, .{}) else null;
        if (arrow) |hit| if (hit.clicked or hit.activated) {
            view.folded[index] = !view.folded[index];
            ctx.refresh(@src());
        };
        const id = try ctx.make_id(@src(), .{ .number = index });
        const hit = try element.interact(ctx, @src(), id, .{});
        if (hit.clicked or hit.activated) {
            view.focus = index;
            ctx.refresh(@src());
        }
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const pad_x = @max(depth * sizes.depth, 4 * sizes.unit);
        const cell = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).hit(hit)
            .flex_row().w(.{ .fixed = sizes.names }).h(.grow).items_center().gap(.xs)
            .inset_x(pad_x).overflow_hidden()
            .fill_override(if (hit.hovered) tokens.hover else tokens.surface_2)
            .border(.hairline).border_sides(RIGHT_SIDE).border_override(tokens.border_soft));
        defer cell.end(ctx);
        const arrow_side = ctx.metrics.px(24, 1);
        const room = @max(
            1,
            sizes.names - 2 * pad_x - (if (arrow != null) arrow_side + 4 * sizes.unit else 0),
        );
        if (arrow) |on| {
            const box = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(arrow_id).hit(on).semantic(.button)
                    .w(.{ .fixed = arrow_side }).h(.{ .fixed = arrow_side })
                    .items_center().justify_center()
                    .accessible_label(if (view.folded[index]) "Show runs" else "Hide runs"),
            );
            defer box.end(ctx);
            const icon = components.Chevron.icon_of(!view.folded[index]);
            _ = try titan.label(ctx, @src(), icon.glyph(), .{
                .icon = icon,
                .role = .small,
                .color = .muted,
            });
        }
        const meta = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .flex_1().min_w(0).justify_center().overflow_hidden());
        defer meta.end(ctx);
        var cut: [96]u8 = undefined;
        _ = try titan.label(
            ctx,
            @src(),
            sidebar.fit_text(ctx, .small, view.model.lane_name(index), room, &cut),
            .{
                .role = .small,
                .color = if (index == 0) .accent_text else .strong,
                .wrap = .none,
            },
        );
        // A lane of the terminal has one row for its name and one for its numbers.
        var buffer: [96]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        write_lane(&w, lane, totals) catch {
            // A cut line is still true.
        };
        var cut_line: [100]u8 = undefined;
        _ = try titan.label(
            ctx,
            @src(),
            sidebar.fit_text(ctx, .small, w.buffered(), room, &cut_line),
            .{ .role = .small, .color = .faint_text, .wrap = .none },
        );
    }

    fn write_lane(w: *Writer, lane: Lane, totals: model_file.Totals) Writer.Error!void {
        if (lane.unreadable) return w.writeAll("not readable");
        try w.print("{d} turns · ", .{totals.turns});
        try model_file.write_count(w, @intFromFloat(totals.equiv));
        try w.writeAll(" · ");
        if (lane.depth > 0 and lane.end == 0) return w.writeAll(lane.state);
        const end = if (lane.end > 0) lane.end else if (lane.turns.len > 0)
            lane.turns[lane.turns.len - 1].end
        else
            lane.start;
        const start = if (lane.start > 0) lane.start else if (lane.turns.len > 0)
            lane.turns[0].start
        else
            end;
        try model_file.write_duration(w, end - start);
    }

    /// The context of the focused run on the time axis of the lanes.
    fn draw_plot(view: *ProfilerView, ctx: *Context, sizes: Sizes) Error!void {
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .tag("profiler_context_plot").w(.grow).h(.{ .fixed = sizes.plot })
            .fill_override(sem.canvas)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(sem.border)
            .overflow_hidden());
        defer row.end(ctx);
        const lane = view.focused();
        const totals = view.model.totals[@min(view.focus, view.model.totals.len - 1)];
        {
            const names = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
                .w(.{ .fixed = sizes.names }).h(.grow).px(.sm).justify_center().overflow_hidden()
                .fill_override(sem.surface_2)
                .border(.hairline).border_sides(RIGHT_SIDE).border_override(sem.border_soft));
            defer names.end(ctx);
            _ = try titan.label(ctx, @src(), "Context & Folds", .{
                .role = .small,
                .color = .tool,
                .mods = .{ .bold = true },
                .wrap = .none,
            });
            var cut: [96]u8 = undefined;
            _ = try titan.label(ctx, @src(), sidebar.fit_text(
                ctx,
                .small,
                view.model.lane_name(view.focus),
                sizes.names - 16 * sizes.unit,
                &cut,
            ), .{ .role = .small, .color = .strong, .wrap = .none });
            var buffer: [64]u8 = undefined;
            var w: Writer = .fixed(&buffer);
            write_peak(&w, totals.context_max, lane.window) catch unreachable;
            _ = try titan.label(ctx, @src(), w.buffered(), .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
        }
        const canvas = try titan.canvas_begin(ctx, @src(), .{ .label = "Context over time" });
        defer titan.canvas_end(ctx);
        const area = canvas.last_box orelse return;
        if (area.width < 1 or totals.context_max == 0) return;
        try view.draw_ruler(canvas, area, sizes, false);
        const top: f32 = @floatFromInt(totals.context_max);
        const high = area.height * 0.9;
        var held: ?struct { x0: f32, x1: f32, tokens: i64 } = null;
        for (lane.turns, 0..) |turn, i| {
            const next = if (i + 1 < lane.turns.len) lane.turns[i + 1].start else turn.end;
            const tokens = turn.context;
            const x0: f32 = @floatCast(std.math.clamp(
                view.scale.part(@floatFromInt(turn.start)),
                0,
                1,
            ) * area.width);
            const x1: f32 = @floatCast(std.math.clamp(
                view.scale.part(@floatFromInt(next)),
                0,
                1,
            ) * area.width);
            if (x1 <= x0) continue;
            if (held) |*h| {
                if (h.x1 - h.x0 < 4 * sizes.unit) {
                    h.x1 = x1;
                    h.tokens = @max(h.tokens, tokens);
                    continue;
                }
                try plot_bar(canvas, h.x0, h.x1, h.tokens, top, high, area.height, sizes);
            }
            held = .{ .x0 = x0, .x1 = x1, .tokens = tokens };
        }
        if (held) |h| try plot_bar(canvas, h.x0, h.x1, h.tokens, top, high, area.height, sizes);
        for (view.model.folds) |fold| {
            if (fold.lane != view.focus) continue;
            const at = view.scale.part(@floatFromInt(lane.turns[fold.turn].start));
            if (at < 0 or at > 1) continue;
            try rect(canvas, .{
                .x = @as(f32, @floatCast(at)) * area.width,
                .width = 2 * sizes.unit,
                .height = area.height,
            }, .{ .fill_rgba = sem.tool });
        }
    }

    fn write_peak(w: *Writer, most: i64, window: i64) Writer.Error!void {
        try w.writeAll("max ");
        try model_file.write_count(w, most);
        // The model changed to one with a smaller window after the peak.
        if (window < most) return;
        try w.writeAll(" / ");
        try model_file.write_count(w, window);
    }

    fn plot_bar(
        canvas: titan.Canvas,
        x0: f32,
        x1: f32,
        tokens: i64,
        top: f32,
        high: f32,
        bottom: f32,
        sizes: Sizes,
    ) Error!void {
        const sem = titan.themes.tokens_of(&canvas.ctx.options.theme);
        const height = @as(f32, @floatFromInt(tokens)) / top * high;
        const box: Rect = .{ .x = x0, .y = bottom - height, .width = x1 - x0, .height = height };
        try rect(canvas, box, .{ .fill_rgba = sem.tool, .alpha = 0.24 });
        if (canvas.ctx.metrics.unit != .pixel) return;
        try rect(canvas, .{ .x = x0, .y = box.y, .width = box.width, .height = sizes.unit }, .{
            .fill_rgba = sem.tool,
        });
    }

    fn draw_tabs(view: *ProfilerView, ctx: *Context) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .w(.grow).px(.sm).py(.xs).items_center().gap(.sm)
            .fill_override(tokens.surface_2)
            .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
        defer hdr.end(ctx);
        var selected: u32 = @backingInt(view.tab);
        const result = try components.Tabs.new(&selected, &.{ "Tools", "Runs", "Audit" })
            .tag("profiler_tab").accessible_label("Profiler tables").show(ctx, @src());
        if (!result.changed) return;
        view.tab = std.enums.values(Tab)[selected];
        ctx.refresh(@src());
    }

    // Tables

    fn column_width(column: Column) f32 {
        return switch (column) {
            .name => 0,
            .count => 56,
            .total => 78,
            .mean => 72,
            .p95 => 68,
            .max => 68,
            .tokens, .cost => 68,
        };
    }

    fn column_label(table: Table, column: Column) []const u8 {
        return switch (column) {
            .name => if (table == .tools) "Tool" else "Run",
            .count => if (table == .tools) "Calls" else "Turns",
            .total => "Total",
            .mean => "Avg",
            .p95 => "p95",
            .max => "Max",
            .tokens => "Tokens",
            .cost => "Cost",
        };
    }
    fn cell_width(ctx: *const Context, logical: f32) element.Sizing {
        if (logical == 0) return .grow;
        if (ctx.metrics.unit != .pixel) return .{ .fixed = @ceil(logical / 8) };
        return .{ .fixed = logical * ctx.metrics.line / 20 };
    }

    fn draw_cell(
        ctx: *Context,
        key: usize,
        logical: f32,
        bytes: []const u8,
        color: ColorToken,
    ) Error!void {
        if (logical == 0) return components.CutLabel.show(ctx, @src(), bytes, .{
            .key = .{ .number = key },
            .role = .small,
            .color = color,
        });
        const cell = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(key)
            .flex_row().w(cell_width(ctx, logical)).justify_end());
        defer cell.end(ctx);
        _ = try titan.label(ctx, @src(), bytes, .{
            .role = .small,
            .color = color,
            .wrap = .none,
        });
    }

    fn draw_table(view: *ProfilerView, ctx: *Context, sizes: Sizes, table: Table) Error!void {
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .key(@backingInt(table)).flex_col().w(.grow).h(.grow).min_w(0)
            .tag(if (table == .tools) "profiler_tools_body" else "profiler_runs_body"));
        defer box.end(ctx);
        try view.draw_table_head(ctx, sizes, table);
        const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_rows").w(.grow).h(.grow).min_h(0).pt(.xs).gap(.menu_row_gap)
            .overflow_y_scroll());
        defer body.end(ctx);
        const arena = view.arena.?.child_allocator;
        const rows = try view.model.order(arena, table, view.sorts.get(table));
        defer arena.free(rows);
        for (rows, 0..) |row, place| {
            const id = try ctx.make_id(@src(), .{ .number = row });
            const hit = try element.interact(ctx, @src(), id, .{});
            const on = switch (table) {
                .tools => view.tool == row,
                .runs => view.focus == row,
            };
            if (hit.clicked or hit.activated) {
                switch (table) {
                    .tools => view.tool = if (on) null else row,
                    .runs => view.focus = row,
                }
                ctx.refresh(@src());
            }
            const line = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).hit(hit)
                .flex_row().w(.grow).h(.{ .fixed = sizes.row }).items_center().px(.sm)
                .rounded(.chip).tag(if (place == 0) "profiler_first_row" else "")
                .semantic(.list_item).accessible_label(switch (table) {
                    .tools => view.model.tools[row].name,
                    .runs => view.model.lane_name(row),
                })
                .bg(if (on) .selection else if (hit.hovered) .hover else .none));
            defer line.end(ctx);
            try view.draw_dot(ctx, sizes, table, row);
            for (std.enums.values(Column)) |column| {
                var buffer: [32]u8 = undefined;
                var w: Writer = .fixed(&buffer);
                var bytes: []const u8 = undefined;
                if (column == .name) {
                    bytes = switch (table) {
                        .tools => view.model.tools[row].name,
                        .runs => view.model.lane_name(row),
                    };
                } else {
                    write_value(&w, column, view.model.value(table, row, column)) catch unreachable;
                    bytes = w.buffered();
                }
                const failing = table == .tools and column == .count and
                    view.model.tools[row].errors > 0;
                try draw_cell(
                    ctx,
                    @backingInt(column),
                    column_width(column),
                    bytes,
                    if (failing) .danger_text else if (column == .name) .strong else .text,
                );
            }
        }
    }

    fn draw_dot(
        view: *const ProfilerView,
        ctx: *Context,
        sizes: Sizes,
        table: Table,
        row: u32,
    ) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const depth: f32 = switch (table) {
            .tools => 0,
            .runs => @floatFromInt(std.math.clamp(view.model.lanes[row].depth, 0, DEPTH_SHOWN_MAX)),
        };
        if (depth > 0) try blank(ctx, @src(), .{ .fixed = depth * sizes.depth });
        const pixels = ctx.metrics.unit == .pixel;
        const side = if (pixels) 8 * sizes.unit else 1;
        const fill = switch (table) {
            .tools => tool_fill_rgba(view.model.tools[row].name, tokens),
            .runs => if (row == 0) tokens.accent_fill else tokens.purple,
        };
        const dot = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .w(.{ .fixed = side }).h(.{ .fixed = side }).rounded(.round)
            .fill_override(fill));
        dot.end(ctx);
        try blank(ctx, @src(), .{ .fixed = if (pixels) 8 * sizes.unit else 1 });
    }

    fn draw_table_head(view: *ProfilerView, ctx: *Context, sizes: Sizes, table: Table) Error!void {
        const head = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .w(.grow).h(.{ .fixed = sizes.row }).items_center().px(.sm));
        defer head.end(ctx);
        for (std.enums.values(Column)) |column| {
            const id = try ctx.make_id(@src(), .{ .number = @backingInt(column) });
            const hit = try element.interact(ctx, @src(), id, .{});
            const sort = view.sorts.get(table);
            const by = sort != null and sort.?.column == column;
            if (hit.clicked or hit.activated) {
                view.sorts.set(table, .{
                    .column = column,
                    .descending = if (by) !sort.?.descending else column != .name,
                });
                ctx.refresh(@src());
            }
            const logical = column_width(column);
            const window = elements.open(ctx);
            const base = div().with_id(id).hit(hit).semantic(.button)
                .accessible_label(column_label(table, column)).tag(switch (column) {
                    .name => "profiler_sort_name",
                    .count => "profiler_sort_count",
                    .total => "profiler_sort_total",
                    .mean => "profiler_sort_mean",
                    .p95 => "profiler_sort_p95",
                    .max => "profiler_sort_max",
                    .tokens => "profiler_sort_tokens",
                    .cost => "profiler_sort_cost",
                }).flex_row().w(cell_width(ctx, logical));
            const cell = try window.begin_and_close(
                ctx,
                if (logical == 0) base else base.justify_end(),
            );
            defer cell.end(ctx);
            var buffer: [24]u8 = undefined;
            const mark = if (!by) "" else if (sort.?.descending) " ↓" else " ↑";
            const title = column_label(table, column);
            const name = std.mem.print(&buffer, "{s}{s}", .{ title, mark }) catch unreachable;
            _ = try titan.label(ctx, @src(), name, .{
                .role = .small,
                .color = if (by or hit.hovered) .strong else .muted,
                .wrap = .none,
            });
        }
    }

    fn write_value(w: *Writer, column: Column, value: f64) Writer.Error!void {
        if (value < 0) return w.writeAll("-");
        switch (column) {
            .name => unreachable,
            .count => try w.print("{d:.0}", .{value}),
            .total, .mean, .p95, .max => try model_file.write_duration(w, @intFromFloat(value)),
            .tokens, .cost => try model_file.write_count(w, @intFromFloat(value)),
        }
    }

    /// `narrow`: the column stays when the table has little width.
    const AUDIT = [_]struct { name: []const u8, width: f32, narrow: bool = true }{
        .{ .name = "Run", .width = 0 },
        .{ .name = "Turns", .width = 56 },
        .{ .name = "Calls", .width = 56, .narrow = false },
        .{ .name = "Errors", .width = 56 },
        .{ .name = "In", .width = 60, .narrow = false },
        .{ .name = "Out", .width = 60, .narrow = false },
        .{ .name = "Read", .width = 64 },
        .{ .name = "Written", .width = 64, .narrow = false },
        .{ .name = "Hit", .width = 50 },
        .{ .name = "Context", .width = 116 },
        .{ .name = "Growth", .width = 64, .narrow = false },
        .{ .name = "Breaks", .width = 60 },
    };

    /// Per run, all runs first: the tokens, the cache hit, the context from first to last, its
    /// mean growth and the cache breaks. Under the table, each break with its cause.
    /// The width that shows every column of `AUDIT`, with room for the name of a run.
    fn cells_width(ctx: *const Context) f32 {
        var width = ctx.metrics.control_width(.medium);
        for (AUDIT) |column| width += ctx.metrics.px(column.width, column.width / 8);
        return width;
    }
    fn draw_audit(
        view: *ProfilerView,
        ctx: *Context,
        sizes: Sizes,
        width: f32,
    ) Error!void {
        const narrow = width < cells_width(ctx);
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_audit_body").w(.grow).h(.grow).min_w(0));
        defer box.end(ctx);
        {
            const head = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .w(.grow).h(.{ .fixed = sizes.row }).items_center().px(.sm));
            defer head.end(ctx);
            for (AUDIT, 0..) |column, i| {
                if (narrow and !column.narrow) continue;
                try draw_cell(ctx, i, column.width, column.name, .muted);
            }
        }
        const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_rows").w(.grow).h(.grow).min_h(0).pt(.xs).gap(.menu_row_gap)
            .overflow_y_scroll());
        defer body.end(ctx);
        for (0..view.model.totals.len + 1) |i| {
            const t = if (i == 0) view.model.total else view.model.totals[i - 1];
            const line = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(i)
                .flex_row().w(.grow).h(.{ .fixed = sizes.row }).items_center().px(.sm)
                .bg(if (i == view.focus + 1) .selection else .none).rounded(.chip));
            defer line.end(ctx);
            for (AUDIT, 0..) |column, c| {
                if (narrow and !column.narrow) continue;
                var buffer: [48]u8 = undefined;
                var w: Writer = .fixed(&buffer);
                if (c > 0) write_audit(&w, c, t) catch unreachable;
                const bytes = if (c > 0)
                    w.buffered()
                else if (i == 0) "All runs" else view.model.lane_name(i - 1);
                const color: ColorToken = if (c == 0)
                    .strong
                else if (c == 8 and t.hit() != null)
                    hit_color(t.hit().?)
                else if (c == 3 and t.errors > 0) .danger_text else .text;
                try draw_cell(ctx, c, column.width, bytes, color);
            }
        }
        var buffer: [256]u8 = undefined;
        const title = std.mem.print(&buffer, "Cache breaks: {d}", .{view.model.breaks.len}) catch
            unreachable;
        _ = try titan.label(ctx, @src(), title, .{ .role = .small, .color = .muted });
        for (view.model.breaks, 0..) |it, i| {
            const turn = view.model.lanes[it.lane].turns[it.turn];
            var w: Writer = .fixed(&buffer);
            write_break(&w, view.model.lane_name(it.lane), it, turn) catch {
                // A long run name is cut at the buffer.
            };
            const line = try components.ListRow.begin(ctx, @src(), .{
                .key = .{ .number = i },
                .title = w.buffered(),
                .size = .compact,
            });
            if (try components.ListRow.end(ctx, line)) {
                view.focus = it.lane;
                view.show_turns(it.turn, it.turn);
                ctx.refresh(@src());
            }
        }
    }

    fn write_audit(w: *Writer, column: usize, t: model_file.Totals) Writer.Error!void {
        switch (column) {
            1 => try w.print("{d}", .{t.turns}),
            2 => try w.print("{d}", .{t.calls}),
            3 => try w.print("{d}", .{t.errors}),
            4 => try model_file.write_count(w, t.input),
            5 => try model_file.write_count(w, t.output),
            6 => try model_file.write_count(w, t.cache_read),
            7 => try model_file.write_count(w, t.cache_write),
            8 => if (t.hit()) |hit| try w.print("{d:.0}%", .{hit * 100}) else try w.writeAll("-"),
            9 => if (t.context_last == 0) try w.writeAll("-") else {
                try model_file.write_count(w, t.context_first);
                try w.writeAll(" → ");
                try model_file.write_count(w, t.context_last);
            },
            10 => try model_file.write_count(w, t.growth()),
            11 => try w.print("{d}", .{t.breaks}),
            else => unreachable,
        }
    }

    fn write_break(
        w: *Writer,
        name: []const u8,
        it: model_file.Break,
        turn: model_file.Turn,
    ) Writer.Error!void {
        try model_file.write_clock(w, turn.start, true);
        const cause = it.cause.label();
        try w.print(" · turn {d} of {s} · {s} · read ", .{ it.turn + 1, name, cause });
        try model_file.write_count(w, turn.cache_read);
        try w.writeAll(", written ");
        try model_file.write_count(w, turn.cache_write);
        try w.writeAll(" · context ");
        try model_file.write_count(w, it.before);
        try w.writeAll(" → ");
        try model_file.write_count(w, turn.context);
    }

    /// Zone Info inspector: pane header, KV summary, child breakdown, and latency histogram.
    fn draw_info(view: *ProfilerView, ctx: *Context, width: element.Sizing) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_zone_detail").w(width)
            .h(if (width == .grow) .fit else .grow)
            .fill_override(tokens.canvas));
        defer box.end(ctx);
        {
            const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
                .w(.grow).px(.md).py(.xs).items_center().gap(.sm)
                .fill_override(tokens.surface_2)
                .border(.hairline).border_sides(BOTTOM_SIDE).border_override(tokens.border_soft));
            defer hdr.end(ctx);
            _ = try titan.label(ctx, @src(), "Zone Info", .{
                .role = .small,
                .color = .strong,
                .mods = .{ .bold = true },
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            const lane_lbl = if (view.picked) |pick|
                (if (pick.lane < view.model.lanes.len)
                    view.model.lane_name(pick.lane)
                else
                    view.model.lane_name(view.focus))
            else
                view.model.lane_name(view.focus);
            _ = try titan.label(ctx, @src(), lane_lbl, .{
                .role = .small,
                .color = .accent_text,
                .wrap = .none,
            });
        }
        const body = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .w(.grow).h(if (width == .grow) .fit else .grow).min_h(0)
            .p(.sm).gap(.xs).overflow_y_scroll());
        defer body.end(ctx);
        if (view.picked) |pick| {
            var buffer: [DETAIL_BYTES_MAX]u8 = undefined;
            var w: Writer = .fixed(&buffer);
            view.model.describe(&w, pick) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            _ = try titan.label(ctx, @src(), w.buffered(), .{ .role = .small, .color = .strong });
            if (pick.kind == .turn and pick.lane < view.model.lanes.len) {
                try view.draw_child_tools(ctx, pick.lane, pick.index);
            }
        } else _ = try titan.label(
            ctx,
            @src(),
            "Click a zone to inspect duration, TTFT, cache & child spans.",
            .{ .role = .small, .color = .faint_text },
        );
        if (view.model.latency_max_ms > 0) {
            try view.draw_latency_histogram(ctx);
        }
        var foot: [256]u8 = undefined;
        var w: Writer = .fixed(&foot);
        if (view.model.gaps > 0) w.print(
            "{d} unmeasured zones marked on left. ",
            .{view.model.gaps},
        ) catch unreachable;
        w.writeAll("Wheel: zoom · Drag: pan · Click row: filter") catch unreachable;
        _ = try titan.label(ctx, @src(), w.buffered(), .{ .role = .small, .color = .faint_text });
    }

    fn draw_child_tools(
        view: *const ProfilerView,
        ctx: *Context,
        lane_idx: u32,
        turn_idx: u32,
    ) Error!void {
        if (lane_idx >= view.model.lanes.len) return;
        const lane = view.model.lanes[lane_idx];
        if (turn_idx >= lane.turns.len) return;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const turn = lane.turns[turn_idx];
        const turn_dur = @max(turn.end - turn.start, 1);
        var count: usize = 0;
        for (lane.tools) |tool| {
            if (tool.turn == turn_idx) count += 1;
        }
        if (count == 0) return;
        _ = try titan.label(ctx, @src(), "Child zones breakdown", .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        var shown: usize = 0;
        for (lane.tools, 0..) |tool, ti| {
            if (tool.turn != turn_idx) continue;
            if (shown >= 5) break;
            shown += 1;
            const dur = if (tool.measured and tool.end > tool.start) tool.end - tool.start else 0;
            const frac: f32 = @floatCast(std.math.clamp(
                @as(f64, @floatFromInt(dur)) / @as(f64, @floatFromInt(turn_dur)),
                0.06,
                1.0,
            ));
            const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(ti)
                .flex_row().w(.grow).items_center().gap(.xs));
            defer row.end(ctx);
            _ = try titan.label(ctx, @src(), tool.name, .{
                .key = .{ .number = ti },
                .role = .small,
                .color = .text,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .{ .number = ti });
            {
                const bar_w = ctx.metrics.px(80, 10) * frac;
                const bar_h = ctx.metrics.px(4, 1);
                var bt = elements.open(ctx);
                defer bt.close();
                try bt.lower(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = ti }))
                    .w(.{ .fixed = bar_w }).h(.{ .fixed = bar_h })
                    .rounded(.pill)
                    .fill_override(tool_fill_rgba(tool.name, tokens)));
            }
            var dbuf: [24]u8 = undefined;
            var dw: Writer = .fixed(&dbuf);
            model_file.write_duration(&dw, dur) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            _ = try titan.label(ctx, @src(), dw.buffered(), .{
                .key = .{ .number = ti },
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
    }
    fn draw_latency_histogram(view: *const ProfilerView, ctx: *Context) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const hist_h = ctx.metrics.px(44, 3);
        var hdr_buf: [96]u8 = undefined;
        var hw: Writer = .fixed(&hdr_buf);
        write_latency_header(&hw, view.model.ttft_p50_ms, view.model.ttft_p95_ms) catch |err|
            switch (err) {
                error.WriteFailed => {},
            };
        _ = try titan.label(ctx, @src(), hw.buffered(), .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
        const wrap = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
            .tag("profiler_latency_hist").w(.grow).h(.{ .fixed = hist_h })
            .fill_override(tokens.code)
            .border(.hairline).border_override(tokens.border_soft));
        defer wrap.end(ctx);
        const canvas = try titan.canvas_begin(ctx, @src(), .{ .label = "Latency histogram" });
        defer titan.canvas_end(ctx);
        const area = canvas.last_box orelse return;
        if (area.width < 4 or area.height < 4) return;
        var peak: u32 = 1;
        for (view.model.latency_bins) |b| peak = @max(peak, b);
        const slot = area.width / @as(f32, model_file.HIST_BINS);
        const gap = @min(2.0, slot * 0.22);
        const bw = @max(1.0, slot - gap);
        const pad = ctx.metrics.px(3, 0);
        const usable_h = @max(1.0, area.height - 2 * pad);
        for (view.model.latency_bins, 0..) |count, i| {
            if (count == 0) continue;
            const frac = @as(f32, @floatFromInt(count)) / @as(f32, @floatFromInt(peak));
            const bh = @max(2.0, frac * usable_h);
            const bx = @as(f32, @floatFromInt(i)) * slot + gap * 0.5;
            try rect(canvas, .{
                .x = bx,
                .y = area.height - pad - bh,
                .width = bw,
                .height = bh,
            }, .{
                .fill_rgba = if (i < model_file.HIST_BINS / 2) tokens.purple else tokens.accent,
                .alpha = 0.82,
            });
        }
        const ceil_f: f32 = @floatFromInt(@max(view.model.latency_max_ms, 1));
        const p50_f: f32 = @floatFromInt(view.model.ttft_p50_ms);
        const p95_f: f32 = @floatFromInt(view.model.ttft_p95_ms);
        const max_x = @max(0, area.width - 1.5);
        const p50_x = @min(std.math.clamp(p50_f / ceil_f, 0, 1) * area.width, max_x);
        const p95_x = @min(std.math.clamp(p95_f / ceil_f, 0, 1) * area.width, max_x);
        try rect(canvas, .{ .x = p50_x, .y = 0, .width = 1.5, .height = area.height }, .{
            .fill_rgba = tokens.success,
        });
        try rect(canvas, .{ .x = p95_x, .y = 0, .width = 1.5, .height = area.height }, .{
            .fill_rgba = tokens.tool,
        });
    }
    /// A card beside the pointer with what is under it.
    fn draw_tip(
        view: *const ProfilerView,
        ctx: *Context,
        at: titan.metrics.Point,
        hit: Hit,
    ) Error!void {
        var buffer: [DETAIL_BYTES_MAX]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        switch (hit) {
            .none => return,
            .many => |count| w.print("{d} zones here: zoom in to see them", .{count}) catch
                unreachable,
            .zone => |pick| view.model.describe(&w, pick) catch {
                // A long argument is cut at the buffer.
            },
        }
        const sizes: Sizes = .of(&ctx.metrics);
        const line_h = ctx.text_size(.small, "X").height;
        const pixels = ctx.metrics.unit == .pixel;
        const wide_max: f32 = if (pixels) 420 * sizes.unit else 50;
        const pad: f32 = if (pixels) 8 * sizes.unit else 1;
        var wide: f32 = 0;
        var count: f32 = 0;
        var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
        while (lines.next()) |line| {
            wide = @max(wide, ctx.text_size(.small, line).width);
            count += 1;
        }
        const width = @min(wide, wide_max) + 2 * pad + 2;
        const height = count * line_h + 2 * pad;
        const window = ctx.metrics.size;
        const x = if (at.x + 2 * pad + width > window.width) at.x - pad - width else at.x + 2 * pad;
        const below = at.y + 2 * pad;
        const y = if (below + height > window.height) at.y - pad - height else below;
        const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("profiler_tip").anchored().left(@max(x, 0)).top(@max(y, 0)).layer(.tooltip)
            .pointer_passthrough().w(.{ .fixed = width }).inset_x(pad).inset_y(pad)
            .bg(.raised).border_1().border_color(.border).rounded(.chip));
        defer card.end(ctx);
        lines.reset();
        var index: u32 = 0;
        while (lines.next()) |line| : (index += 1) {
            var cut: [DETAIL_BYTES_MAX]u8 = undefined;
            _ = try titan.label(ctx, @src(), sidebar.fit_text(ctx, .small, line, wide_max, &cut), .{
                .key = .{ .number = index },
                .role = .small,
                .color = if (index == 0) .strong else .text,
                .wrap = .none,
            });
        }
    }
};

fn bar_cost(turns: []const model_file.Turn) f64 {
    var sum: f64 = 0;
    for (turns) |turn| sum += model_file.equiv(turn);
    return sum;
}

fn write_latency_header(w: *Writer, p50_ms: i64, p95_ms: i64) Writer.Error!void {
    try w.writeAll("Latency · p50 ");
    try model_file.write_duration(w, p50_ms);
    try w.writeAll(" · p95 ");
    try model_file.write_duration(w, p95_ms);
}

fn hit_color(hit: f64) ColorToken {
    return if (hit >= 0.8) .success else if (hit >= 0.5) .warning else .danger;
}

const Family = enum { bash, codemode, read, ls, edit, write, grep, find, lsp, check };

fn tool_fill_rgba(name: []const u8, tokens: titan.themes.SemanticTokens) titan.command.Rgba {
    const family = std.meta.stringToEnum(Family, name) orelse {
        const others = [_]titan.command.Rgba{
            tokens.tool,
            tokens.ink_id,
            tokens.purple,
            tokens.success,
        };
        var hash: u32 = 0;
        for (name) |byte| hash = hash *% 31 +% byte;
        return others[hash % others.len];
    };
    return switch (family) {
        .bash => tokens.warning,
        .codemode => tokens.tool,
        .read, .ls => tokens.ink_id,
        .edit, .write => tokens.success,
        .grep, .find, .lsp => tokens.purple,
        .check => tokens.purple,
    };
}
/// An empty box of a fixed width.
fn blank(ctx: *Context, comptime src: std.lang.SourceLocation, width: element.Sizing) Error!void {
    const box = try elements.open(ctx).begin_and_close(ctx, div().at(src).w(width));
    box.end(ctx);
}

/// A full canvas drops what is left: the axis stays usable.
fn rect(canvas: titan.Canvas, bounds: Rect, options: titan.Canvas.RectOptions) Error!void {
    canvas.draw_rect(bounds, options) catch |err| switch (err) {
        error.CanvasFull => {},
        else => |rest| return rest,
    };
}

fn text(
    canvas: titan.Canvas,
    at: titan.metrics.Point,
    bytes: []const u8,
    options: titan.Canvas.TextOptions,
) Error!void {
    canvas.text(at, bytes, options) catch |err| switch (err) {
        error.CanvasFull => {},
        else => |rest| return rest,
    };
}
test "profiler view: a failed read names the failure, not an empty profile" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 900, .height = 600 }, 1));
    defer t.deinit();
    var view: ProfilerView = .{};
    defer view.deinit();
    const Screen = struct {
        view: *ProfilerView,
        pub fn run(self: *@This(), c: *Context) Error!void {
            try self.view.draw_empty(c);
        }
    };
    var screen: Screen = .{ .view = &view };
    _ = try t.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "No model calls to show") != null);
    view.failed_len = 1;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "The profile is not available") != null);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "No model calls to show") == null);
}

test "profiler view: set_profile clears stale picked turn index and draw_info stays safe" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 900, .height = 600 }, 1));
    defer t.deinit();
    var view: ProfilerView = .{};
    defer view.deinit();

    const two_turns = [_]wire.XProfileLane{.{
        .run = "s_1",
        .turns = &.{
            .{ .start = 1_000, .first = 1_200, .answer = 2_000, .end = 3_000, .measured = true },
            .{ .start = 3_000, .first = 3_200, .answer = 4_000, .end = 5_000, .measured = true },
        },
    }};
    const arena1: std.heap.ArenaAllocator = .init(gpa);
    try view.set_profile(arena1, .{ .lanes = &two_turns }, 5_000);
    view.picked = .{ .kind = .turn, .lane = 0, .index = 1 };

    const one_turn = [_]wire.XProfileLane{.{
        .run = "s_1",
        .turns = &.{
            .{ .start = 1_000, .first = 1_200, .answer = 2_000, .end = 3_000, .measured = true },
        },
    }};
    const arena2: std.heap.ArenaAllocator = .init(gpa);
    try view.set_profile(arena2, .{ .lanes = &one_turn }, 6_000);
    try std.testing.expectEqual(@as(?Pick, null), view.picked);

    // Also confirm draw_info guards an out-of-bounds pick index defensively.
    view.picked = .{ .kind = .turn, .lane = 0, .index = 5 };
    const Screen = struct {
        view: *ProfilerView,
        pub fn run(self: *@This(), c: *Context) Error!void {
            try self.view.draw_info(c, .grow);
        }
    };
    var screen: Screen = .{ .view = &view };
    _ = try t.settle(ctx, &screen);
}

test "profiler view: SurfaceMode transitions and cross-jump actions" {
    var view: ProfilerView = .{};
    defer view.deinit();
    try std.testing.expectEqual(SurfaceMode.modal, view.surface_mode());
    view.set_surface_mode(.center_tab);
    try std.testing.expectEqual(SurfaceMode.center_tab, view.surface_mode());
    try std.testing.expect(view.popped);
    view.set_surface_mode(.modal);
    try std.testing.expectEqual(SurfaceMode.modal, view.surface_mode());
    try std.testing.expect(!view.popped);
    view.surface_action = .open_usage;
    try std.testing.expectEqual(SurfaceAction.open_usage, view.take_surface_action());
    try std.testing.expectEqual(SurfaceAction.none, view.take_surface_action());
}
