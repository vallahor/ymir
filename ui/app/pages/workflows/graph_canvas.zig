//! Shared interactive dot-grid pan/zoom DAG node-graph canvas for both
//! Workflow Builder (`.builder`) and Live Workflow Run Monitor (`.run`).
//! Uses `titan.canvas_begin` + `canvas.zig` primitives with strict op-budget guards
//! (`OPS_MAX = 512`, `POINTS_MAX = 4096`) and exact Workbench v2 dark/light palette parity.
const std = @import("std");
const titan = @import("titan");

const elements = titan.elements;
const div = elements.div;
const Canvas = titan.Canvas;
const Context = titan.Context;
pub const Error = titan.context.Error || std.mem.Allocator.Error;
const Point = titan.metrics.Point;
const Rect = titan.metrics.Rect;
const Rgba = titan.command.Rgba;
const ColorToken = titan.command.ColorToken;

pub const NODE_W: f32 = 224;
pub const NODE_H: f32 = 184;
pub const PORT_Y: f32 = 84;
pub const COL_STEP: f32 = NODE_W + 96;
pub const ROW_STEP: f32 = NODE_H + 34;

pub const ZOOM_MIN: f32 = 0.45;
pub const ZOOM_MAX: f32 = 1.85;
pub const ZOOM_FIT_MAX: f32 = 1.15;

pub const NODES_MAX = 24;
pub const EDGES_MAX = 48;
pub const GROUPS_MAX = 8;
pub const SATELLITES_MAX = 16;
pub const GROUP_MEMBERS_MAX = NODES_MAX;

const BEZIER_SAMPLES = 16;
const OP_BUDGET_SAFE: u16 = 450;
const OP_BUDGET_HARD: u16 = 490;

pub const Mode = enum(u8) { builder, run };
pub const NodeKind = enum(u8) { defaults, agent, check, gate, parallel, workflow, loop };
pub const NodeStatus = enum(u8) { idle, done, running, waiting, failed };
pub const GroupKind = enum(u8) { parallel, loop, factory };
pub const EdgeKind = enum(u8) { forward, loop };
pub const ExtKind = enum(u8) { search, agent, mcp };
pub const ExtMode = enum(u8) { all, selected, hidden };

pub const Node = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    subtitle: []const u8 = "",
    kind: NodeKind = .agent,
    kind_badge: []const u8 = ".agent",
    status: NodeStatus = .idle,
    status_badge: []const u8 = "",
    model: []const u8 = "",
    worktree_tag: []const u8 = "worktree",
    skills_label: []const u8 = "no skills",
    effort_tag: []const u8 = ".high",
    chip1: []const u8 = "",
    chip2: []const u8 = "",
    chip2_is_rework: bool = false,
    footer_left: []const u8 = "",
    footer_right: []const u8 = "",
    chat_member_idx: ?u32 = null,
    stage_idx: ?usize = null,
    branch_idx: ?usize = null,
    x: f32 = 0,
    y: f32 = 0,
    has_pos: bool = false,
};

pub const Edge = struct {
    from: u16 = 0,
    to: u16 = 0,
    kind: EdgeKind = .forward,
    label: []const u8 = "",
};

pub const Group = struct {
    kind: GroupKind = .parallel,
    label: []const u8 = "",
    members: [GROUP_MEMBERS_MAX]u16 = @splat(0),
    member_count: u8 = 0,

    pub fn push_member(self: *Group, idx: u16) void {
        if (self.member_count >= GROUP_MEMBERS_MAX) return;
        self.members[self.member_count] = idx;
        self.member_count += 1;
    }

    pub fn member_slice(self: *const Group) []const u16 {
        return self.members[0..self.member_count];
    }
};

pub const Satellite = struct {
    node_idx: u16 = 0,
    kind: ExtKind = .search,
    label: []const u8 = "",
    target: []const u8 = "",
};

pub const GraphData = struct {
    nodes: [NODES_MAX]Node = @splat(.{}),
    node_count: u16 = 0,
    edges: [EDGES_MAX]Edge = @splat(.{}),
    edge_count: u16 = 0,
    groups: [GROUPS_MAX]Group = @splat(.{}),
    group_count: u16 = 0,
    satellites: [SATELLITES_MAX]Satellite = @splat(.{}),
    satellite_count: u16 = 0,
    selected_node: u16 = 0,

    pub fn push_node(self: *GraphData, node: Node) ?u16 {
        if (self.node_count >= NODES_MAX) return null;
        const idx = self.node_count;
        self.nodes[idx] = node;
        self.node_count += 1;
        return idx;
    }

    pub fn push_edge(self: *GraphData, edge: Edge) void {
        if (self.edge_count >= EDGES_MAX) return;
        self.edges[self.edge_count] = edge;
        self.edge_count += 1;
    }

    pub fn push_group(self: *GraphData, group: Group) void {
        if (self.group_count >= GROUPS_MAX) return;
        self.groups[self.group_count] = group;
        self.group_count += 1;
    }

    pub fn push_satellite(self: *GraphData, sat: Satellite) void {
        if (self.satellite_count >= SATELLITES_MAX) return;
        self.satellites[self.satellite_count] = sat;
        self.satellite_count += 1;
    }

    pub fn node_slice(self: *const GraphData) []const Node {
        return self.nodes[0..self.node_count];
    }

    pub fn edge_slice(self: *const GraphData) []const Edge {
        return self.edges[0..self.edge_count];
    }

    pub fn group_slice(self: *const GraphData) []const Group {
        return self.groups[0..self.group_count];
    }

    pub fn satellite_slice(self: *const GraphData) []const Satellite {
        return self.satellites[0..self.satellite_count];
    }
};

pub const DragMode = enum(u8) { none, pan, node };

pub const Camera = struct {
    pan_x: f32 = 28,
    pan_y: f32 = 36,
    zoom: f32 = 1.0,
    needs_fit: bool = true,
    drag_mode: DragMode = .none,
    drag_node: u16 = 0,
    drag_start_ptr: Point = .{ .x = 0, .y = 0 },
    drag_start_x: f32 = 0,
    drag_start_y: f32 = 0,
    ext_mode: ExtMode = .selected,
    detail_collapsed: bool = false,

    pub fn zoom_pct(self: *const Camera) u16 {
        return @intFromFloat(@round(std.math.clamp(self.zoom * 100.0, 45.0, 185.0)));
    }

    pub fn set_zoom_pct(self: *Camera, pct: u16) void {
        self.zoom = std.math.clamp(@as(f32, @floatFromInt(pct)) / 100.0, ZOOM_MIN, ZOOM_MAX);
        self.needs_fit = false;
    }

    pub fn zoom_by(self: *Camera, factor: f32, pivot: ?Point) void {
        const old_zoom = self.zoom;
        const next_zoom = std.math.clamp(old_zoom * factor, ZOOM_MIN, ZOOM_MAX);
        if (pivot) |p| {
            const wx = (p.x - self.pan_x) / old_zoom;
            const wy = (p.y - self.pan_y) / old_zoom;
            self.pan_x = p.x - wx * next_zoom;
            self.pan_y = p.y - wy * next_zoom;
        }
        self.zoom = next_zoom;
        self.needs_fit = false;
    }

    pub fn reset(self: *Camera) void {
        self.zoom = 1.0;
        self.pan_x = 28;
        self.pan_y = 36;
        self.needs_fit = false;
    }
};

pub const Action = union(enum) {
    none,
    select_node: u16,
    move_node: struct { node_idx: u16, x: f32, y: f32 },
    open_stage_chat: struct { node_idx: u16, member_idx: ?u32 },
    camera_changed,
    toggle_detail_collapsed,
};

pub const DrawOptions = struct {
    mode: Mode = .builder,
    tag_prefix: []const u8 = "workflows",
    show_hud: bool = true,
    allow_drag_nodes: bool = true,
};

fn rgba(r: u8, g: u8, b: u8, a: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn with_alpha(c: Rgba, a: u8) Rgba {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

/// Assigns clean left-to-right topological DAG coordinates to nodes without explicit positions.
pub fn auto_layout(data: *GraphData) void {
    const n = data.node_count;
    if (n == 0) return;

    var col: [NODES_MAX]u16 = @splat(0);

    // Relax forward edges (bounded DAG longest-path columns).
    var pass: usize = 0;
    while (pass < n) : (pass += 1) {
        var changed = false;
        for (data.edge_slice()) |ed| {
            if (ed.kind == .loop or ed.from >= n or ed.to >= n or ed.from == ed.to) continue;
            if (col[ed.to] <= col[ed.from]) {
                col[ed.to] = col[ed.from] + 1;
                changed = true;
            }
        }
        if (!changed) break;
    }

    // Ensure non-root nodes stay to the right of root WorkflowSpec (col 0).
    if (data.nodes[0].kind == .defaults) {
        for (1..n) |i| {
            if (col[i] == 0) col[i] = 1;
        }
    }

    // Align members of the same parallel group into one vertical column.
    for (data.group_slice()) |g| {
        if (g.kind != .parallel or g.member_count < 2) continue;
        var max_col: u16 = 1;
        for (g.member_slice()) |mid| {
            if (mid < n and col[mid] > max_col) max_col = col[mid];
        }
        for (g.member_slice()) |mid| {
            if (mid < n) col[mid] = max_col;
        }
    }

    // Count rows per column and compute max stack height for vertical centering.
    var col_counts: [NODES_MAX]u16 = @splat(0);
    var max_rows: u16 = 1;
    for (0..n) |i| {
        const c = @min(col[i], NODES_MAX - 1);
        col_counts[c] += 1;
        if (col_counts[c] > max_rows) max_rows = col_counts[c];
    }
    const total_h = @as(f32, @floatFromInt(max_rows)) * NODE_H +
        @as(f32, @floatFromInt(max_rows -| 1)) * (ROW_STEP - NODE_H);
    const base_top: f32 = 88;

    var col_seen: [NODES_MAX]u16 = @splat(0);
    for (0..n) |i| {
        const c = @min(col[i], NODES_MAX - 1);
        const row = col_seen[c];
        col_seen[c] += 1;
        if (data.nodes[i].has_pos) continue;

        const cnt = col_counts[c];
        const col_h = @as(f32, @floatFromInt(cnt)) * NODE_H +
            @as(f32, @floatFromInt(cnt -| 1)) * (ROW_STEP - NODE_H);
        const start_y = base_top + (total_h - col_h) * 0.5;
        data.nodes[i].x = 28 + @as(f32, @floatFromInt(c)) * COL_STEP;
        data.nodes[i].y = start_y + @as(f32, @floatFromInt(row)) * ROW_STEP;
    }
}

/// Fits the entire graph cleanly inside the given viewport box.
pub fn fit_to_view(cam: *Camera, data: *const GraphData, area: Rect) void {
    if (data.node_count == 0 or area.width < 40 or area.height < 40) {
        cam.reset();
        return;
    }
    var min_x: f32 = 1e9;
    var min_y: f32 = 1e9;
    var max_x: f32 = -1e9;
    var max_y: f32 = -1e9;
    for (data.node_slice()) |node| {
        min_x = @min(min_x, node.x);
        min_y = @min(min_y, node.y);
        max_x = @max(max_x, node.x + NODE_W);
        max_y = @max(max_y, node.y + NODE_H);
    }
    // Account for group padding and loop arches above nodes.
    min_x -= 24;
    min_y -= 48;
    max_x += 24;
    max_y += 28;

    const bw = @max(NODE_W, max_x - min_x);
    const bh = @max(NODE_H, max_y - min_y);
    const pad_x: f32 = 24;
    const pad_y: f32 = 20;
    const avail_w = @max(40, area.width - 2 * pad_x);
    const avail_h = @max(40, area.height - 2 * pad_y);
    const z = std.math.clamp(@min(avail_w / bw, avail_h / bh), ZOOM_MIN, ZOOM_FIT_MAX);
    cam.zoom = z;
    cam.pan_x = if (bw * z <= avail_w)
        (area.width - bw * z) * 0.5 - min_x * z
    else
        pad_x - min_x * z;
    cam.pan_y = if (bh * z <= avail_h)
        (area.height - bh * z) * 0.5 - min_y * z
    else
        pad_y - min_y * z;
    cam.needs_fit = false;
}

fn world_to_screen(cam: *const Camera, wx: f32, wy: f32) Point {
    return .{
        .x = wx * cam.zoom + cam.pan_x,
        .y = wy * cam.zoom + cam.pan_y,
    };
}

fn screen_to_world(cam: *const Camera, local_x: f32, local_y: f32) Point {
    return .{
        .x = (local_x - cam.pan_x) / cam.zoom,
        .y = (local_y - cam.pan_y) / cam.zoom,
    };
}

/// Draws the interactive dot-grid pan/zoom DAG canvas + bottom overlay HUD bar.
pub fn draw(
    ctx: *Context,
    data: *GraphData,
    cam: *Camera,
    opts: DrawOptions,
) Error!Action {
    auto_layout(data);
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const is_light = tokens.canvas.r > 128;

    var action: Action = .none;

    var stage_tree = elements.open(ctx);
    const stage = try stage_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_board")
        .flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
        .rounded(.field).border_1()
        .fill_override(tokens.canvas).border_rgba(tokens.border_soft)
        .overflow_hidden());
    defer stage.end(ctx);

    var hud_w: f32 = 800;
    {
        // Canvas drawing surface
        const canvas = titan.canvas_begin(ctx, @src(), .{
            .tag = "wf_graph_canvas",
            .label = "Workflow graph canvas",
            .width = .grow,
            .height = .grow,
        }) catch |err| switch (err) {
            error.CanvasFull, error.InvalidGeometry => return action,
            else => |e| return e,
        };
        defer Canvas.canvas_end(ctx);

        if (canvas.rect()) |area| {
            hud_w = area.width;
            if (cam.needs_fit and area.width >= 60 and area.height >= 60) {
                fit_to_view(cam, data, area);
            }

            const evt_action = handle_canvas_events(ctx, canvas.id, area, data, cam, opts);
            if (evt_action != .none) action = evt_action;

            paint_scene(canvas, area, data, cam, tokens, is_light) catch |err| switch (err) {
                error.CanvasFull, error.InvalidGeometry => {},
                else => |e| return e,
            };
        }
    }

    if (opts.show_hud) {
        const hud_action = try draw_bottom_hud(ctx, data, cam, opts, tokens, hud_w);
        if (hud_action != .none) action = hud_action;
    }
    return action;
}

fn handle_canvas_events(
    ctx: *Context,
    canvas_id: titan.Id,
    area: Rect,
    data: *GraphData,
    cam: *Camera,
    opts: DrawOptions,
) Action {
    var action: Action = .none;
    const target = ctx.target_of(canvas_id) orelse return .none;
    if (ctx.ids.getPtr(canvas_id)) |decl| decl.pointer = true;

    for (ctx.frame_events()) |*ev| {
        if (ev.handled) continue;
        switch (ev.data) {
            .wheel => |wheel| {
                if (!area.contains(wheel.position)) continue;
                if (ctx.pointer_match(target) != .yes) continue;
                const local = Point{
                    .x = wheel.position.x - area.x,
                    .y = wheel.position.y - area.y,
                };
                if (wheel.mods.super or wheel.mods.ctrl) {
                    const factor: f32 = if (wheel.delta.y < 0) 1.12 else 0.89;
                    cam.zoom_by(factor, local);
                } else {
                    cam.pan_x -= wheel.delta.x * 24.0;
                    cam.pan_y -= wheel.delta.y * 24.0;
                    cam.needs_fit = false;
                }
                ev.handled = true;
                ctx.refresh(@src());
                action = .camera_changed;
            },
            .pinch => |pinch| {
                if (!area.contains(pinch.position)) continue;
                if (ctx.pointer_match(target) != .yes) continue;
                const local = Point{
                    .x = pinch.position.x - area.x,
                    .y = pinch.position.y - area.y,
                };
                if (pinch.scale > 0.1 and pinch.scale < 10.0) {
                    cam.zoom_by(pinch.scale, local);
                    ev.handled = true;
                    ctx.refresh(@src());
                    action = .camera_changed;
                }
            },
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (mouse.action == .press) {
                    if (!area.contains(mouse.position)) continue;
                    if (ctx.pointer_match(target) != .yes) continue;

                    const local = Point{
                        .x = mouse.position.x - area.x,
                        .y = mouse.position.y - area.y,
                    };
                    const world = screen_to_world(cam, local.x, local.y);

                    if (hit_test_node(data, world)) |hit| {
                        const node = &data.nodes[hit];
                        // Click in node footer right `Chat →` region emits `.open_stage_chat`.
                        const in_chat_btn = node.chat_member_idx != null and
                            world.x >= node.x + NODE_W - 76 and
                            world.y >= node.y + NODE_H - 30;
                        ev.handled = true;
                        ctx.refresh(@src());
                        if (in_chat_btn) {
                            data.selected_node = hit;
                            action = .{ .open_stage_chat = .{
                                .node_idx = hit,
                                .member_idx = node.chat_member_idx,
                            } };
                        } else {
                            data.selected_node = hit;
                            action = .{ .select_node = hit };
                            if (opts.mode == .builder and opts.allow_drag_nodes) {
                                cam.drag_mode = .node;
                                cam.drag_node = hit;
                                cam.drag_start_ptr = mouse.position;
                                cam.drag_start_x = node.x;
                                cam.drag_start_y = node.y;
                                ctx.capture_set(canvas_id);
                            }
                        }
                    } else if (mouse.clicks >= 2) {
                        fit_to_view(cam, data, area);
                        ev.handled = true;
                        ctx.refresh(@src());
                        action = .camera_changed;
                    } else {
                        cam.drag_mode = .pan;
                        cam.drag_start_ptr = mouse.position;
                        cam.drag_start_x = cam.pan_x;
                        cam.drag_start_y = cam.pan_y;
                        cam.needs_fit = false;
                        ctx.capture_set(canvas_id);
                        ev.handled = true;
                        ctx.refresh(@src());
                    }
                } else if (mouse.action == .release) {
                    if (ctx.capture == canvas_id or cam.drag_mode != .none) {
                        cam.drag_mode = .none;
                        if (ctx.capture == canvas_id) ctx.capture_release(canvas_id);
                        ev.handled = true;
                        ctx.refresh(@src());
                    }
                }
            },
            .motion => |motion| {
                if (cam.drag_mode == .none or ctx.capture != canvas_id) continue;
                const dx = motion.position.x - cam.drag_start_ptr.x;
                const dy = motion.position.y - cam.drag_start_ptr.y;
                if (cam.drag_mode == .pan) {
                    cam.pan_x = cam.drag_start_x + dx;
                    cam.pan_y = cam.drag_start_y + dy;
                    cam.needs_fit = false;
                    ev.handled = true;
                    ctx.refresh(@src());
                    action = .camera_changed;
                } else if (cam.drag_mode == .node and cam.drag_node < data.node_count) {
                    const nx = @round(cam.drag_start_x + dx / cam.zoom);
                    const ny = @round(cam.drag_start_y + dy / cam.zoom);
                    data.nodes[cam.drag_node].x = nx;
                    data.nodes[cam.drag_node].y = ny;
                    data.nodes[cam.drag_node].has_pos = true;
                    ev.handled = true;
                    ctx.refresh(@src());
                    action = .{ .move_node = .{ .node_idx = cam.drag_node, .x = nx, .y = ny } };
                }
            },
            else => {},
        }
    }
    return action;
}

fn hit_test_node(data: *const GraphData, world: Point) ?u16 {
    var i: usize = data.node_count;
    while (i > 0) {
        i -= 1;
        const n = &data.nodes[i];
        if (world.x >= n.x and world.x <= n.x + NODE_W and
            world.y >= n.y and world.y <= n.y + NODE_H)
        {
            return @intCast(i);
        }
    }
    return null;
}

fn draw_bottom_hud(
    ctx: *Context,
    data: *const GraphData,
    cam: *Camera,
    opts: DrawOptions,
    tokens: titan.themes.SemanticTokens,
    avail_w: f32,
) Error!Action {
    var action: Action = .none;
    var hud_tree = elements.open(ctx);
    const bar = try hud_tree.begin_free(ctx, div().at(@src())
        .tag("wf_canvas_hud_bar")
        .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.xs)
        .border_1().border_sides(.{ .top = true })
        .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
        .overflow_x_hidden());
    defer bar.end(ctx);

    // Bottom-left pan/zoom hint (shown only when canvas is wide enough so HUD buttons never clip)
    if (avail_w >= 820) {
        _ = try titan.label(ctx, @src(), "Drag / 2-finger pan · Pinch or ⌘+Scroll zoom · Dbl-click to fit", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });
    } else if (avail_w >= 640) {
        _ = try titan.label(ctx, @src(), "Drag pan · ⌘+Scroll zoom", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });
    }
    try titan.spacer(ctx, @src(), .none);

    // External tool satellites toggle: Tools (N): All | Sel | Hide
    if (avail_w >= 460) {
        var ext_lbl_buf: [24]u8 = undefined;
        const ext_lbl = std.mem.print(&ext_lbl_buf, "Tools ({d}):", .{data.satellite_count}) catch "Tools:";
        _ = try titan.label(ctx, @src(), ext_lbl, .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });
        const ext_items = [_]struct { mode: ExtMode, label: []const u8, tag: []const u8 }{
            .{ .mode = .all, .label = "All", .tag = "wf_hud_ext_all" },
            .{ .mode = .selected, .label = "Sel", .tag = "wf_hud_ext_sel" },
            .{ .mode = .hidden, .label = "Hide", .tag = "wf_hud_ext_hide" },
        };
        for (ext_items, 0..) |item, idx| {
            const active = cam.ext_mode == item.mode;
            if (try titan.Button.draw(ctx, @src(), item.label, .{
                .key = .{ .number = idx },
                .tag = item.tag,
                .variant = if (active) .secondary else .subtle,
                .size = .compact,
                .role = .small,
            })) {
                cam.ext_mode = item.mode;
                ctx.refresh(@src());
                action = .camera_changed;
            }
        }
    }

    // Zoom controls (- 100% + Fit)
    var tag_buf: [48]u8 = undefined;
    if (try titan.Button.draw(ctx, @src(), "−", .{
        .tag = hud_tag(&tag_buf, opts.tag_prefix, "zoom_out"),
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        cam.zoom_by(0.88, null);
        ctx.refresh(@src());
        action = .camera_changed;
    }
    var z_buf: [12]u8 = undefined;
    const z_txt = std.mem.print(&z_buf, "{d}%", .{cam.zoom_pct()}) catch "100%";
    if (try titan.Button.draw(ctx, @src(), z_txt, .{
        .tag = hud_tag(&tag_buf, opts.tag_prefix, "zoom_reset"),
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        cam.reset();
        ctx.refresh(@src());
        action = .camera_changed;
    }
    if (try titan.Button.draw(ctx, @src(), "+", .{
        .tag = hud_tag(&tag_buf, opts.tag_prefix, "zoom_in"),
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        cam.zoom_by(1.14, null);
        ctx.refresh(@src());
        action = .camera_changed;
    }
    if (try titan.Button.draw(ctx, @src(), "Fit", .{
        .tag = hud_tag(&tag_buf, opts.tag_prefix, "zoom_fit"),
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        cam.reset();
        cam.needs_fit = true;
        ctx.refresh(@src());
        action = .camera_changed;
    }

    const collapse_lbl = if (cam.detail_collapsed) "Show Panel" else "Full Canvas";
    if (try titan.Button.draw(ctx, @src(), collapse_lbl, .{
        .tag = hud_tag(&tag_buf, opts.tag_prefix, "full_canvas"),
        .variant = if (cam.detail_collapsed) .secondary else .subtle,
        .size = .compact,
        .role = .small,
    })) {
        cam.detail_collapsed = !cam.detail_collapsed;
        ctx.refresh(@src());
        action = .toggle_detail_collapsed;
    }

    return action;
}

fn hud_tag(buf: *[48]u8, prefix: []const u8, suffix: []const u8) []const u8 {
    return std.mem.print(buf, "{s}_{s}", .{ prefix, suffix }) catch suffix;
}

fn paint_scene(
    canvas: Canvas,
    area: Rect,
    data: *const GraphData,
    cam: *const Camera,
    tokens: titan.themes.SemanticTokens,
    is_light: bool,
) Canvas.Error!void {
    var ops_used: u16 = 0;

    // 1. Dot-grid via horizontal dashed lines (~20-28 ops for entire canvas!).
    const step = std.math.clamp(20.0 * cam.zoom, 18.0, 42.0);
    const off_x = @mod(cam.pan_x, step);
    const off_y = @mod(cam.pan_y, step);
    const x0 = if (off_x >= 0) off_x else off_x + step;
    var y = if (off_y >= 0) off_y else off_y + step;
    const grid_color = if (is_light) rgba(0xb0, 0xb8, 0xc4, 0x80) else with_alpha(tokens.border_soft, 0xd0);
    var grid_rows: u16 = 0;
    while (y < area.height and grid_rows < 36 and ops_used < OP_BUDGET_SAFE) : ({
        y += step;
        grid_rows += 1;
    }) {
        if (area.width > x0 + 2) {
            try canvas.line(
                .{ .x = x0, .y = y },
                .{ .x = area.width, .y = y },
                .{
                    .color = .border,
                    .color_rgba = grid_color,
                    .width = 1.5,
                    .dash = .{ .on = 1.5, .off = @max(4.0, step - 1.5) },
                },
            );
            ops_used += 1;
        }
    }

    // 2. Dashed Group Boxes (parallel purple #806292, loop amber #c58d5d, factory green #82af5f).
    for (data.group_slice()) |g| {
        if (g.member_count == 0 or ops_used + 6 >= OP_BUDGET_SAFE) break;
        var min_x: f32 = 1e9;
        var min_y: f32 = 1e9;
        var max_x: f32 = -1e9;
        var max_y: f32 = -1e9;
        var valid: usize = 0;
        for (g.member_slice()) |mid| {
            if (mid >= data.node_count) continue;
            const m = &data.nodes[mid];
            min_x = @min(min_x, m.x);
            min_y = @min(min_y, m.y);
            max_x = @max(max_x, m.x + NODE_W);
            max_y = @max(max_y, m.y + NODE_H);
            valid += 1;
        }
        if (valid == 0) continue;

        const tl = world_to_screen(cam, min_x - 18, min_y - 24);
        const br = world_to_screen(cam, max_x + 18, max_y + 18);
        const gbox = Rect{
            .x = tl.x,
            .y = tl.y,
            .width = @max(20, br.x - tl.x),
            .height = @max(20, br.y - tl.y),
        };
        if (!rect_intersects(gbox, area)) continue;

        const accent_col = switch (g.kind) {
            .parallel => rgba(0x80, 0x62, 0x92, 0xff),
            .loop => rgba(0xc5, 0x8d, 0x5d, 0xff),
            .factory => rgba(0x82, 0xaf, 0x5f, 0xff),
        };
        const border_col = with_alpha(accent_col, 130);
        const fill_col = with_alpha(accent_col, 14);
        const pill_bg = if (is_light) rgba(0xff, 0xff, 0xff, 0xf2) else rgba(0x14, 0x10, 0x15, 0xf2);

        try canvas.draw_rect(gbox, .{
            .fill = .surface,
            .fill_rgba = fill_col,
            .radius = 12 * cam.zoom,
        });
        ops_used += 1;

        try draw_dashed_rounded_rect(canvas, gbox, 12 * cam.zoom, border_col);
        ops_used += 1;

        if (g.label.len > 0) {
            const label = clip_text(g.label, 34);
            const tsize = canvas.ctx.text_size(.small, label);
            const pill = Rect{
                .x = gbox.x + 12 * cam.zoom,
                .y = gbox.y - 10,
                .width = tsize.width + 14,
                .height = 18,
            };
            try canvas.draw_rect(pill, .{
                .fill = .surface,
                .fill_rgba = pill_bg,
                .stroke = .border,
                .stroke_rgba = with_alpha(accent_col, 155),
                .stroke_width = 1,
                .radius = 9,
            });
            ops_used += 2;
            try canvas.text(
                .{ .x = pill.x + 7, .y = pill.y + pill.height * 0.5 },
                label,
                .{ .role = .small, .color = if (g.kind == .loop) .warning else if (g.kind == .factory) .success else .accent_text, .baseline = .middle },
            );
            ops_used += 1;
        }
    }

    // 3. Cubic Bezier Wires (forward & loop-back arches) + centered pill labels.
    for (data.edge_slice()) |ed| {
        if (ed.from >= data.node_count or ed.to >= data.node_count) continue;
        if (ops_used + 4 >= OP_BUDGET_SAFE) break;

        const a = &data.nodes[ed.from];
        const b = &data.nodes[ed.to];
        var pts: [BEZIER_SAMPLES]Point = undefined;
        var mid_pt: Point = undefined;

        if (ed.kind == .loop) {
            const p0 = world_to_screen(cam, a.x + NODE_W * 0.50, a.y);
            const p3 = world_to_screen(cam, b.x + NODE_W * 0.85, b.y);
            const arch_wy = @max(18.0, @min(a.y, b.y) - 68.0);
            const p1 = world_to_screen(cam, a.x + NODE_W * 0.50, arch_wy);
            const p2 = world_to_screen(cam, b.x + NODE_W * 0.85, arch_wy);
            sample_cubic_bezier(&pts, p0, p1, p2, p3);
            mid_pt = world_to_screen(cam, (a.x + NODE_W * 0.50 + b.x + NODE_W * 0.85) * 0.5, arch_wy + 16.0);
            try canvas.polyline(&pts, .{
                .color = .warning,
                .color_rgba = rgba(0xc5, 0x8d, 0x5d, 0xe0),
                .width = 1.7,
                .dash = .{ .on = 5, .off = 4 },
            });
            ops_used += 1;
        } else {
            const p0 = world_to_screen(cam, a.x + NODE_W, a.y + PORT_Y);
            const p3 = world_to_screen(cam, b.x, b.y + PORT_Y);
            const dx = @max(44.0 * cam.zoom, @abs(p3.x - p0.x) * 0.44);
            const p1 = Point{ .x = p0.x + dx, .y = p0.y };
            const p2 = Point{ .x = p3.x - dx, .y = p3.y };
            sample_cubic_bezier(&pts, p0, p1, p2, p3);
            mid_pt = .{ .x = (p0.x + p3.x) * 0.5, .y = (p0.y + p3.y) * 0.5 };
            const wire_col = if (a.status == .done)
                rgba(0x82, 0xaf, 0x5f, 0xd8)
            else
                rgba(0xc0, 0x75, 0x85, 0xd8);
            try canvas.polyline(&pts, .{
                .color = .accent,
                .color_rgba = wire_col,
                .width = 1.8,
            });
            ops_used += 1;
        }

        if (ed.label.len > 0 and ops_used + 3 < OP_BUDGET_SAFE and point_in_area(mid_pt, area, 60)) {
            var lbl_buf: [40]u8 = undefined;
            const lbl = if (ed.kind == .loop)
                (std.mem.print(&lbl_buf, "↺ {s}", .{clip_text(ed.label, 24)}) catch ed.label)
            else
                clip_text(ed.label, 24);
            const ts = canvas.ctx.text_size(.small, lbl);
            const pill = Rect{
                .x = mid_pt.x - (ts.width + 12) * 0.5,
                .y = mid_pt.y - 9,
                .width = ts.width + 12,
                .height = 18,
            };
            try canvas.draw_rect(pill, .{
                .fill = .surface,
                .fill_rgba = tokens.surface_2,
                .stroke = .border,
                .stroke_rgba = if (ed.kind == .loop) rgba(0xc5, 0x8d, 0x5d, 0x90) else tokens.border_soft,
                .stroke_width = 1,
                .radius = 9,
            });
            ops_used += 2;
            try canvas.text(
                .{ .x = mid_pt.x, .y = mid_pt.y },
                lbl,
                .{
                    .role = .small,
                    .color = if (ed.kind == .loop) .warning else .muted,
                    .anchor = .middle,
                    .baseline = .middle,
                },
            );
            ops_used += 1;
        }
    }

    // 4. Optional External Tool Satellites (toggled by HUD Tools: All | Sel | Hide).
    if (cam.ext_mode != .hidden) {
        var sat_slot_per_node: [NODES_MAX]u8 = @splat(0);
        for (data.satellite_slice()) |sat| {
            if (sat.node_idx >= data.node_count or ops_used + 4 >= OP_BUDGET_SAFE) break;
            if (cam.ext_mode == .selected and sat.node_idx != data.selected_node) continue;

            const n = &data.nodes[sat.node_idx];
            const slot = sat_slot_per_node[sat.node_idx];
            sat_slot_per_node[sat.node_idx] += 1;
            const sat_wx = n.x + NODE_W * 0.5;
            const sat_wy = n.y + NODE_H + 34.0 + @as(f32, @floatFromInt(slot)) * 32.0;
            const p0 = world_to_screen(cam, sat_wx, n.y + NODE_H);
            const p1 = world_to_screen(cam, sat_wx, sat_wy);
            if (!point_in_area(p1, area, 120)) continue;

            const sat_col = switch (sat.kind) {
                .agent => rgba(0xd1, 0x6d, 0x8a, 0xc8),
                .mcp => rgba(0x9c, 0x7b, 0xb5, 0xc8),
                .search => rgba(0xc5, 0x8d, 0x5d, 0xc8),
            };
            try canvas.line(p0, p1, .{
                .color = .warning,
                .color_rgba = sat_col,
                .width = 1.4,
                .dash = .{ .on = 3, .off = 3 },
            });
            ops_used += 1;

            var sat_buf: [48]u8 = undefined;
            const prefix = switch (sat.kind) {
                .search => "Search",
                .agent => "Agent",
                .mcp => "MCP",
            };
            const txt = std.mem.print(&sat_buf, "{s} · {s}", .{ prefix, clip_text(sat.label, 24) }) catch prefix;
            const ts = canvas.ctx.text_size(.small, txt);
            const pill = Rect{
                .x = p1.x - (ts.width + 16) * 0.5,
                .y = p1.y,
                .width = ts.width + 16,
                .height = 22,
            };
            try canvas.draw_rect(pill, .{
                .fill = .raised,
                .fill_rgba = tokens.raised,
                .stroke = .border,
                .stroke_rgba = sat_col,
                .stroke_width = 1,
                .radius = 11,
            });
            ops_used += 2;
            try canvas.text(
                .{ .x = pill.x + pill.width * 0.5, .y = pill.y + pill.height * 0.5 },
                txt,
                .{ .role = .small, .color = .text, .anchor = .middle, .baseline = .middle },
            );
            ops_used += 1;
        }
    }

    // 5. Stage Node Cards (`224x184` world units, `radius = 11`).
    for (data.node_slice(), 0..) |*node, i| {
        if (ops_used + 16 >= OP_BUDGET_HARD) break;
        const tl = world_to_screen(cam, node.x, node.y);
        const w = NODE_W * cam.zoom;
        const h = NODE_H * cam.zoom;
        const card = Rect{ .x = tl.x, .y = tl.y, .width = w, .height = h };
        if (!rect_intersects(card, area)) continue;

        const selected = i == data.selected_node;
        try paint_node_card(canvas, card, node, selected, cam.zoom, tokens, is_light, &ops_used);
    }
}

fn paint_node_card(
    canvas: Canvas,
    card: Rect,
    node: *const Node,
    selected: bool,
    zoom: f32,
    tokens: titan.themes.SemanticTokens,
    is_light: bool,
    ops_used: *u16,
) Canvas.Error!void {
    const pad = @max(6.0, 10.0 * zoom);
    const radius = @max(5.0, 11.0 * zoom);

    // Outer glow for selected node
    if (selected and ops_used.* + 1 < OP_BUDGET_HARD) {
        try canvas.draw_rect(.{
            .x = card.x - 3,
            .y = card.y - 3,
            .width = card.width + 6,
            .height = card.height + 6,
        }, .{
            .stroke = .accent,
            .stroke_rgba = rgba(0xc0, 0x75, 0x85, 0x58),
            .stroke_width = 2,
            .radius = radius + 2,
        });
        ops_used.* += 1;
    }

    // Card background + status border
    const card_bg = if (is_light) rgba(0xff, 0xff, 0xff, 0xff) else rgba(0x17, 0x12, 0x18, 0xff);
    const border_col = if (selected)
        rgba(0xc0, 0x75, 0x85, 0xff)
    else switch (node.status) {
        .done => rgba(0x82, 0xaf, 0x5f, 0xa6),
        .running => rgba(0xd1, 0x6d, 0x8a, 0xd9),
        .waiting => rgba(0xc5, 0x8d, 0x5d, 0xcc),
        .failed => with_alpha(tokens.danger, 0xd8),
        .idle => tokens.border,
    };
    try canvas.draw_rect(card, .{
        .fill = .surface,
        .fill_rgba = card_bg,
        .stroke = .border,
        .stroke_rgba = border_col,
        .stroke_width = if (selected) 2 else 1,
        .radius = radius,
    });
    ops_used.* += 2;

    const inner_w = @max(24.0, card.width - 2 * pad);
    const max_chars: usize = @max(8, @as(usize, @intFromFloat(@floor(inner_w / 7.0))));

    // Row 1: Top kind pill + right status badge
    const top_y = card.y + pad;
    const pill_h = @max(11.0, card.height * 0.095);
    const kind_txt = clip_text(node.kind_badge, @min(max_chars, 20));
    const kind_ts = canvas.ctx.text_size(.small, kind_txt);
    const pill_w = @min(inner_w * 0.68, kind_ts.width + 10);
    const pill_fill = switch (node.kind) {
        .defaults => tokens.purple_soft,
        .agent => tokens.accent_soft,
        .check => tokens.success_soft,
        .gate, .loop => tokens.warning_soft,
        .parallel, .workflow => tokens.surface_2,
    };
    const pill_color: ColorToken = switch (node.kind) {
        .defaults => .accent_text,
        .agent => .accent_text,
        .check => .success,
        .gate, .loop => .warning,
        .parallel, .workflow => .muted,
    };
    try canvas.draw_rect(.{
        .x = card.x + pad,
        .y = top_y,
        .width = pill_w,
        .height = pill_h,
    }, .{
        .fill = .surface,
        .fill_rgba = pill_fill,
        .radius = 5,
    });
    ops_used.* += 1;
    try canvas.text(.{ .x = card.x + pad + 5, .y = top_y + pill_h * 0.5 }, kind_txt, .{
        .role = .small,
        .color = pill_color,
        .baseline = .middle,
    });
    ops_used.* += 1;

    if (node.status_badge.len > 0) {
        const st_color: ColorToken = switch (node.status) {
            .done => .success,
            .running => .accent_text,
            .waiting => .warning,
            .failed => .danger,
            .idle => .muted,
        };
        try canvas.text(
            .{ .x = card.x + card.width - pad, .y = top_y + pill_h * 0.5 },
            clip_text(node.status_badge, 12),
            .{ .role = .small, .color = st_color, .anchor = .end, .baseline = .middle },
        );
        ops_used.* += 1;
    }

    // Row 2: Title + muted 1-line subtitle
    const title_y = top_y + pill_h + card.height * 0.03;
    try canvas.text(
        .{ .x = card.x + pad, .y = title_y },
        clip_text(node.title, max_chars),
        .{ .role = .ui, .color = .strong, .baseline = .top },
    );
    ops_used.* += 1;

    const sub_y = title_y + card.height * 0.095;
    if (node.subtitle.len > 0 and ops_used.* + 1 < OP_BUDGET_HARD) {
        try canvas.text(
            .{ .x = card.x + pad, .y = sub_y },
            clip_text(node.subtitle, max_chars + 2),
            .{ .role = .small, .color = .muted, .baseline = .top },
        );
        ops_used.* += 1;
    }

    // Row 3: Context inner box (`#0e0a0f` bg, 1px `#261b25` border, `radius = 6`)
    const ctx_y = sub_y + card.height * 0.095;
    const ctx_h = @max(22.0, card.height * 0.24);
    if (ops_used.* + 6 < OP_BUDGET_HARD) {
        const ctx_bg = if (is_light) rgba(0xf8, 0xf9, 0xfb, 0xff) else rgba(0x0e, 0x0a, 0x0f, 0xd0);
        const ctx_rect = Rect{
            .x = card.x + pad,
            .y = ctx_y,
            .width = inner_w,
            .height = ctx_h,
        };
        try canvas.draw_rect(ctx_rect, .{
            .fill = .surface,
            .fill_rgba = ctx_bg,
            .stroke = .border,
            .stroke_rgba = tokens.border_soft,
            .stroke_width = 1,
            .radius = 6,
        });
        ops_used.* += 2;

        const r1_y = ctx_rect.y + ctx_rect.height * 0.28;
        const r2_y = ctx_rect.y + ctx_rect.height * 0.72;
        const half_chars = @max(6, max_chars -| 9);

        const model_txt = if (node.model.len > 0) node.model else "default";
        var m_buf: [48]u8 = undefined;
        const m_line = std.mem.print(&m_buf, "◆ {s}", .{clip_text(model_txt, half_chars)}) catch model_txt;
        try canvas.text(.{ .x = ctx_rect.x + 6, .y = r1_y }, m_line, .{
            .role = .small,
            .color = .text,
            .baseline = .middle,
        });
        ops_used.* += 1;
        if (node.worktree_tag.len > 0) {
            try canvas.text(.{ .x = ctx_rect.x + ctx_rect.width - 6, .y = r1_y }, clip_text(node.worktree_tag, 10), .{
                .role = .small,
                .color = .muted,
                .anchor = .end,
                .baseline = .middle,
            });
            ops_used.* += 1;
        }

        var sk_buf: [48]u8 = undefined;
        const sk_line = std.mem.print(&sk_buf, "⚡ {s}", .{clip_text(node.skills_label, half_chars)}) catch node.skills_label;
        try canvas.text(.{ .x = ctx_rect.x + 6, .y = r2_y }, sk_line, .{
            .role = .small,
            .color = .muted,
            .baseline = .middle,
        });
        ops_used.* += 1;
        if (node.effort_tag.len > 0) {
            try canvas.text(.{ .x = ctx_rect.x + ctx_rect.width - 6, .y = r2_y }, clip_text(node.effort_tag, 8), .{
                .role = .small,
                .color = .muted,
                .anchor = .end,
                .baseline = .middle,
            });
            ops_used.* += 1;
        }
    }

    // Row 4: Routing / IO chips row (always rendered proportionally inside card)
    const chip_y = ctx_y + ctx_h + card.height * 0.03;
    const chip_h = @max(11.0, card.height * 0.095);
    if (node.chip1.len > 0 and ops_used.* + 4 < OP_BUDGET_HARD) {
        const c1 = clip_text(node.chip1, @min(max_chars, 18));
        const c1_w = @min(inner_w * 0.62, canvas.ctx.text_size(.small, c1).width + 10);
        try canvas.draw_rect(.{
            .x = card.x + pad,
            .y = chip_y,
            .width = c1_w,
            .height = chip_h,
        }, .{
            .fill = .surface,
            .fill_rgba = tokens.surface_2,
            .radius = 4,
        });
        ops_used.* += 1;
        try canvas.text(.{ .x = card.x + pad + 5, .y = chip_y + chip_h * 0.5 }, c1, .{
            .role = .small,
            .color = .muted,
            .baseline = .middle,
        });
        ops_used.* += 1;

        if (node.chip2.len > 0 and card.x + pad + c1_w + 26 < card.x + card.width - pad and ops_used.* + 2 < OP_BUDGET_HARD) {
            const rem_w = (card.x + card.width - pad) - (card.x + pad + c1_w + 4);
            const c2 = clip_text(node.chip2, 14);
            const c2_w = @min(rem_w, canvas.ctx.text_size(.small, c2).width + 10);
            if (c2_w > 18) {
                try canvas.draw_rect(.{
                    .x = card.x + pad + c1_w + 4,
                    .y = chip_y,
                    .width = c2_w,
                    .height = chip_h,
                }, .{
                    .fill = .surface,
                    .fill_rgba = tokens.surface_2,
                    .radius = 4,
                });
                ops_used.* += 1;
                try canvas.text(.{ .x = card.x + pad + c1_w + 9, .y = chip_y + chip_h * 0.5 }, c2, .{
                    .role = .small,
                    .color = if (node.chip2_is_rework) .warning else .muted,
                    .baseline = .middle,
                });
                ops_used.* += 1;
            }
        }
    }

    // Row 5: Footer divider + left elapsed/cost + right `Chat →` / target
    const foot_div_y = card.y + card.height - @max(22.0, 26.0 * zoom);
    if (ops_used.* + 3 < OP_BUDGET_HARD) {
        try canvas.line(
            .{ .x = card.x + pad, .y = foot_div_y },
            .{ .x = card.x + card.width - pad, .y = foot_div_y },
            .{ .color = .border, .color_rgba = tokens.border_soft, .width = 1 },
        );
        ops_used.* += 1;
        const foot_y = foot_div_y + (card.y + card.height - foot_div_y) * 0.5;
        if (node.footer_left.len > 0) {
            try canvas.text(
                .{ .x = card.x + pad, .y = foot_y },
                clip_text(node.footer_left, @max(6, max_chars -| 7)),
                .{ .role = .small, .color = .faint, .baseline = .middle },
            );
            ops_used.* += 1;
        }
        if (node.footer_right.len > 0) {
            try canvas.text(
                .{ .x = card.x + card.width - pad, .y = foot_y },
                clip_text(node.footer_right, 12),
                .{
                    .role = .small,
                    .color = if (node.chat_member_idx != null) .accent_text else .faint,
                    .anchor = .end,
                    .baseline = .middle,
                },
            );
            ops_used.* += 1;
        }
    }

    // Left & right circular port dots (r = 4)
    if (ops_used.* + 2 < OP_BUDGET_HARD) {
        const port_y = card.y + PORT_Y * zoom;
        const pr: f32 = 4.0;
        if (node.kind != .defaults) {
            try canvas.draw_rect(.{
                .x = card.x - pr,
                .y = port_y - pr,
                .width = pr * 2,
                .height = pr * 2,
            }, .{
                .fill = .surface,
                .fill_rgba = rgba(0x8d, 0x81, 0x7e, 0xff),
                .radius = pr,
            });
            ops_used.* += 1;
        }
        try canvas.draw_rect(.{
            .x = card.x + card.width - pr,
            .y = port_y - pr,
            .width = pr * 2,
            .height = pr * 2,
        }, .{
            .fill = .success,
            .fill_rgba = rgba(0x82, 0xaf, 0x5f, 0xff),
            .radius = pr,
        });
        ops_used.* += 1;
    }
}

fn sample_cubic_bezier(out: *[BEZIER_SAMPLES]Point, p0: Point, p1: Point, p2: Point, p3: Point) void {
    const denom: f32 = @floatFromInt(BEZIER_SAMPLES - 1);
    for (out, 0..) |*pt, i| {
        const t = @as(f32, @floatFromInt(i)) / denom;
        const u = 1.0 - t;
        const uu = u * u;
        const tt = t * t;
        const uuu = uu * u;
        const ttt = tt * t;
        pt.* = .{
            .x = uuu * p0.x + 3.0 * uu * t * p1.x + 3.0 * u * tt * p2.x + ttt * p3.x,
            .y = uuu * p0.y + 3.0 * uu * t * p1.y + 3.0 * u * tt * p2.y + ttt * p3.y,
        };
    }
}

fn draw_dashed_rounded_rect(canvas: Canvas, r: Rect, radius_in: f32, col: Rgba) Canvas.Error!void {
    const rad = @min(radius_in, @min(r.width, r.height) * 0.5);
    var pts: [21]Point = undefined;
    const x0 = r.x;
    const y0 = r.y;
    const x1 = r.x + r.width;
    const y1 = r.y + r.height;
    const k: f32 = rad * 0.2929;

    // 4 corners x 5 points + close = 21 points (1 op!).
    pts[0] = .{ .x = x0 + rad, .y = y0 };
    pts[1] = .{ .x = x1 - rad, .y = y0 };
    pts[2] = .{ .x = x1 - k, .y = y0 + k };
    pts[3] = .{ .x = x1, .y = y0 + rad };
    pts[4] = .{ .x = x1, .y = y1 - rad };
    pts[5] = .{ .x = x1 - k, .y = y1 - k };
    pts[6] = .{ .x = x1 - rad, .y = y1 };
    pts[7] = .{ .x = x0 + rad, .y = y1 };
    pts[8] = .{ .x = x0 + k, .y = y1 - k };
    pts[9] = .{ .x = x0, .y = y1 - rad };
    pts[10] = .{ .x = x0, .y = y0 + rad };
    pts[11] = .{ .x = x0 + k, .y = y0 + k };
    pts[12] = pts[0];

    try canvas.polyline(pts[0..13], .{
        .color = .border,
        .color_rgba = col,
        .width = 1.2,
        .dash = .{ .on = 5, .off = 4 },
    });
}

fn rect_intersects(a: Rect, area: Rect) bool {
    return a.x + a.width >= -16 and a.x <= area.width + 16 and
        a.y + a.height >= -16 and a.y <= area.height + 16;
}

fn point_in_area(p: Point, area: Rect, margin: f32) bool {
    return p.x >= -margin and p.x <= area.width + margin and
        p.y >= -margin and p.y <= area.height + margin;
}

fn clip_text(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    return titan.markdown.clip_utf8(s, max_bytes);
}
