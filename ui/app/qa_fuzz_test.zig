//! Deterministic, model-free GUI QA frame/hover auditor and layout fuzzer.
//!
//! Exports the shared structural frame auditor (`audit_frame`), hover sweep verifier
//! (`audit_hover_sweep`), and seeded scenario/fuzz runner (`run_suite`, `run_fuzz`) used by:
//! - `ui/gui/headless_run.zig` (`audit-frame`, `audit-hover-sweep`, `audit-matrix`)
//! - `tools/gui_qa_fuzz.zig` (`zig build gui_qa`)
//! - unit tests in this file (`zig build test_app -Dfilter=qa_fuzz`)

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const ymir_app = @import("ymir_app");

const Allocator = std.mem.Allocator;
const App = ymir_app.App;
const Context = ymui.Context;
const Id = ymui.Id;
const Layer = ymui.layer.Layer;
const Metrics = ymui.Metrics;
const Point = ymui.metrics.Point;
const Rect = ymui.metrics.Rect;
const Semantic = ymui.command.Semantic;
const Testing = ymui.testing.Testing;
const wire = ymir_client.wire;

pub const DEFAULT_SEED: u64 = 0x594d_4952_5141_0001;
pub const VIOLATIONS_MAX: usize = 64;
pub const TAG_TEXT_MAX: usize = 64;
pub const SOURCE_TEXT_MAX: usize = 96;
pub const INTERACTIVE_MAX: usize = 2048;
pub const HOVER_TARGETS_DEFAULT: u32 = 96;
pub const FUZZ_STEPS_DEFAULT: u32 = 48;

/// Closed set of structural QA invariant failures.
pub const ViolationKind = enum(u8) {
    layout_error,
    duplicate_id,
    zero_area_target,
    viewport_overflow,
    parent_overflow,
    sibling_overlap,
    hover_duplicate_id,
    hover_layout_shift,
    hover_bounds_violation,
    hover_sticky,
};

/// Closed set of deterministic synthetic GUI scenarios.
pub const Scenario = enum(u8) {
    empty_session,
    rich_conversation,
    sidebar_subagents_btw,
    right_dock_panels,
    topbar_crumbs,
    settings_tabs,
    command_palette,

    pub fn title(scenario: Scenario) []const u8 {
        return switch (scenario) {
            .empty_session => "empty_session",
            .rich_conversation => "rich_conversation",
            .sidebar_subagents_btw => "sidebar_subagents_btw",
            .right_dock_panels => "right_dock_panels",
            .topbar_crumbs => "topbar_crumbs",
            .settings_tabs => "settings_tabs",
            .command_palette => "command_palette",
        };
    }
};

pub const Viewport = struct {
    width: f32,
    height: f32,
};

pub const FUZZ_VIEWPORTS = [_]Viewport{
    .{ .width = 640, .height = 480 },
    .{ .width = 800, .height = 600 },
    .{ .width = 1024, .height = 768 },
    .{ .width = 1280, .height = 800 },
    .{ .width = 1600, .height = 900 },
};

pub const FUZZ_SCALES = [_]f32{ 1.0, 1.25, 1.5, 2.0 };

pub const AuditOptions = struct {
    bounds_eps: f32 = 0.5,
    overlap_area_max: f32 = 1.0,
    shift_eps: f32 = 0.5,
    max_hover_targets: u32 = HOVER_TARGETS_DEFAULT,
    check_parent_overflow: bool = true,
    check_sibling_overlap: bool = true,
    /// When true, enforce every invariant with zero xfail exemptions.
    strict: bool = false,
};

pub const Violation = struct {
    kind: ViolationKind,
    rect_a: Rect = .{},
    rect_b: Rect = .{},
    metric: f32 = 0,
    duplicate_count: u32 = 0,
    semantic_a: Semantic = .none,
    semantic_b: Semantic = .none,
    tag_a_buf: [TAG_TEXT_MAX]u8 = undefined,
    tag_a_len: u8 = 0,
    tag_b_buf: [TAG_TEXT_MAX]u8 = undefined,
    tag_b_len: u8 = 0,
    source_buf: [SOURCE_TEXT_MAX]u8 = undefined,
    source_len: u8 = 0,

    pub fn tag_a(v: *const Violation) []const u8 {
        return v.tag_a_buf[0..v.tag_a_len];
    }

    pub fn tag_b(v: *const Violation) []const u8 {
        return v.tag_b_buf[0..v.tag_b_len];
    }

    pub fn source(v: *const Violation) []const u8 {
        return v.source_buf[0..v.source_len];
    }

    fn set_tag_a(v: *Violation, text: []const u8) void {
        const n: usize = @min(text.len, TAG_TEXT_MAX);
        @memcpy(v.tag_a_buf[0..n], text[0..n]);
        v.tag_a_len = @intCast(n);
    }

    fn set_tag_b(v: *Violation, text: []const u8) void {
        const n: usize = @min(text.len, TAG_TEXT_MAX);
        @memcpy(v.tag_b_buf[0..n], text[0..n]);
        v.tag_b_len = @intCast(n);
    }

    fn set_source(v: *Violation, text: []const u8) void {
        const n: usize = @min(text.len, SOURCE_TEXT_MAX);
        @memcpy(v.source_buf[0..n], text[0..n]);
        v.source_len = @intCast(n);
    }

    pub fn write(v: *const Violation, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const name_a = if (v.tag_a_len > 0) v.tag_a() else @tagName(v.semantic_a);
        switch (v.kind) {
            .layout_error => try out.print("layout_error: clay error count={d}", .{
                v.duplicate_count,
            }),
            .duplicate_id, .hover_duplicate_id => {
                try out.print("{t}: duplicate_ids={d}", .{ v.kind, v.duplicate_count });
                if (v.source_len > 0) try out.print(" at {s}", .{v.source()});
            },
            .zero_area_target => try out.print(
                "zero_area_target: '{s}' ({t}) box=({d:.1},{d:.1} {d:.1}x{d:.1})",
                .{
                    name_a,
                    v.semantic_a,
                    v.rect_a.x,
                    v.rect_a.y,
                    v.rect_a.width,
                    v.rect_a.height,
                },
            ),
            .viewport_overflow, .hover_bounds_violation => try out.print(
                "{t}: '{s}' ({t}) box=({d:.1},{d:.1} {d:.1}x{d:.1}) viewport=({d:.1}x{d:.1})",
                .{
                    v.kind,
                    name_a,
                    v.semantic_a,
                    v.rect_a.x,
                    v.rect_a.y,
                    v.rect_a.width,
                    v.rect_a.height,
                    v.rect_b.width,
                    v.rect_b.height,
                },
            ),
            .parent_overflow => try out.print(
                "parent_overflow: '{s}' ({t}) child=({d:.1},{d:.1} {d:.1}x{d:.1}) " ++
                    "parent=({d:.1},{d:.1} {d:.1}x{d:.1})",
                .{
                    name_a,
                    v.semantic_a,
                    v.rect_a.x,
                    v.rect_a.y,
                    v.rect_a.width,
                    v.rect_a.height,
                    v.rect_b.x,
                    v.rect_b.y,
                    v.rect_b.width,
                    v.rect_b.height,
                },
            ),
            .sibling_overlap => {
                const name_b = if (v.tag_b_len > 0) v.tag_b() else @tagName(v.semantic_b);
                try out.print(
                    "sibling_overlap: '{s}' ({d:.1},{d:.1} {d:.1}x{d:.1}) & " ++
                        "'{s}' ({d:.1},{d:.1} {d:.1}x{d:.1}) area={d:.1}px^2",
                    .{
                        name_a,
                        v.rect_a.x,
                        v.rect_a.y,
                        v.rect_a.width,
                        v.rect_a.height,
                        name_b,
                        v.rect_b.x,
                        v.rect_b.y,
                        v.rect_b.width,
                        v.rect_b.height,
                        v.metric,
                    },
                );
            },
            .hover_layout_shift => {
                const target_name = if (v.tag_b_len > 0) v.tag_b() else "target";
                try out.print(
                    "hover_layout_shift: '{s}' shifted max={d:.1}px when hovering '{s}' " ++
                        "before=({d:.1},{d:.1} {d:.1}x{d:.1}) after=({d:.1},{d:.1} {d:.1}x{d:.1})",
                    .{
                        name_a,
                        v.metric,
                        target_name,
                        v.rect_a.x,
                        v.rect_a.y,
                        v.rect_a.width,
                        v.rect_a.height,
                        v.rect_b.x,
                        v.rect_b.y,
                        v.rect_b.width,
                        v.rect_b.height,
                    },
                );
            },
            .hover_sticky => try out.print(
                "hover_sticky: '{s}' ({t}) stayed hovered after pointer left " ++
                    "box=({d:.1},{d:.1} {d:.1}x{d:.1})",
                .{
                    name_a,
                    v.semantic_a,
                    v.rect_a.x,
                    v.rect_a.y,
                    v.rect_a.width,
                    v.rect_a.height,
                },
            ),
        }
    }
};

pub const AuditReport = struct {
    violations: [VIOLATIONS_MAX]Violation = undefined,
    violation_len: u32 = 0,
    total_violations: u32 = 0,
    interactive_count: u32 = 0,
    tagged_count: u32 = 0,
    duplicate_ids: u32 = 0,
    legacy_duplicate_ids: u32 = 0,
    hover_targets_swept: u32 = 0,
    hover_visual_changes: u32 = 0,

    pub fn ok(report: *const AuditReport) bool {
        return report.total_violations == 0;
    }

    pub fn slice(report: *const AuditReport) []const Violation {
        return report.violations[0..report.violation_len];
    }

    pub fn add(report: *AuditReport, violation: Violation) void {
        report.total_violations += 1;
        if (report.violation_len < VIOLATIONS_MAX) {
            report.violations[report.violation_len] = violation;
            report.violation_len += 1;
        }
    }

    pub fn merge(dst: *AuditReport, src: *const AuditReport) void {
        dst.interactive_count += src.interactive_count;
        dst.tagged_count += src.tagged_count;
        dst.duplicate_ids += src.duplicate_ids;
        dst.legacy_duplicate_ids += src.legacy_duplicate_ids;
        dst.hover_targets_swept += src.hover_targets_swept;
        dst.hover_visual_changes += src.hover_visual_changes;
        for (src.slice()) |v| dst.add(v);
        if (src.total_violations > src.violation_len) {
            dst.total_violations += src.total_violations - src.violation_len;
        }
    }
};

pub const HoverTarget = struct {
    id: Id,
    semantic: Semantic,
    layer: Layer,
    box: Rect,
    visible: Rect,
    center: Point,
    tag_buf: [TAG_TEXT_MAX]u8 = undefined,
    tag_len: u8 = 0,

    pub fn name(t: *const HoverTarget) []const u8 {
        return if (t.tag_len > 0) t.tag_buf[0..t.tag_len] else @tagName(t.semantic);
    }
};

pub fn is_interactive_semantic(semantic: Semantic) bool {
    return switch (semantic) {
        .button,
        .toggle,
        .list_item,
        .segmented,
        .text_field,
        .link,
        .choice,
        .checkbox,
        .radio,
        .slider,
        .tab,
        .menu_item,
        .tree_item,
        => true,
        .none,
        .group,
        .text,
        .menu,
        .dialog,
        .heading,
        .image,
        .table,
        .row,
        .cell,
        .progress,
        .status,
        => false,
    };
}

const ElementEntry = struct {
    id: Id,
    parent: Id,
    clip_parent: Id,
    semantic: Semantic,
    layer: Layer,
    box: Rect,
    visible: Rect,
    has_clip_x: bool,
    has_clip_y: bool,
    disabled: bool,
    tag_buf: [TAG_TEXT_MAX]u8 = undefined,
    tag_len: u8 = 0,

    fn label_slice(e: *const ElementEntry) []const u8 {
        return e.tag_buf[0..e.tag_len];
    }
};

fn rect_intersect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.width, b.x + b.width);
    const y1 = @min(a.y + a.height, b.y + b.height);
    return .{
        .x = x0,
        .y = y0,
        .width = @max(0, x1 - x0),
        .height = @max(0, y1 - y0),
    };
}

fn rect_area(r: Rect) f32 {
    if (r.width <= 0 or r.height <= 0) return 0;
    return r.width * r.height;
}

fn max_rect_delta(a: Rect, b: Rect) f32 {
    const dx = @abs(a.x - b.x);
    const dy = @abs(a.y - b.y);
    const dw = @abs(a.width - b.width);
    const dh = @abs(a.height - b.height);
    return @max(@max(dx, dy), @max(dw, dh));
}

fn copy_name(dst: *[TAG_TEXT_MAX]u8, ctx: *const Context, data: *const ymui.command.UserData) u8 {
    const raw = if (data.tag.len > 0)
        ctx.event_text(data.tag)
    else if (data.label.len > 0)
        ctx.event_text(data.label)
    else
        "";
    const n: usize = @min(raw.len, TAG_TEXT_MAX);
    @memcpy(dst[0..n], raw[0..n]);
    return @intCast(n);
}

fn is_ancestor(ctx: *const Context, candidate: Id, child: Id) bool {
    if (candidate == .none or child == .none or candidate == child) return false;
    var cur = child;
    for (0..ctx.options.depth_max) |_| {
        const decl = ctx.ids.getPtr(cur) orelse break;
        if (decl.parent == candidate or decl.clip_parent == candidate) return true;
        const next = if (decl.parent != .none) decl.parent else decl.clip_parent;
        if (next == .none or next == cur) break;
        cur = next;
    }
    cur = child;
    for (0..ctx.options.depth_max) |_| {
        const decl = ctx.ids.getPtr(cur) orelse break;
        if (decl.clip_parent == candidate) return true;
        if (decl.clip_parent == .none or decl.clip_parent == cur) break;
        cur = decl.clip_parent;
    }
    return false;
}

const ClipInfo = struct {
    visible: Rect,
    has_clip_x: bool,
    has_clip_y: bool,
    clipped_out: bool,
};

fn compute_clip(ctx: *const Context, id: Id, box: Rect) ClipInfo {
    var info: ClipInfo = .{
        .visible = box,
        .has_clip_x = false,
        .has_clip_y = false,
        .clipped_out = false,
    };
    const decl = ctx.ids.getPtr(id) orelse return info;
    var parent = decl.clip_parent;
    for (0..ctx.options.depth_max) |_| {
        if (parent == .none) break;
        const ancestor = ctx.ids.getPtr(parent) orelse break;
        if (ancestor.clip_x or ancestor.clip_y) {
            const clip = ctx.box_of(parent) orelse {
                info.visible = .{};
                info.clipped_out = true;
                return info;
            };
            if (ancestor.clip_x) {
                info.has_clip_x = true;
                const right = @min(info.visible.x + info.visible.width, clip.x + clip.width);
                info.visible.x = @max(info.visible.x, clip.x);
                info.visible.width = @max(0, right - info.visible.x);
            }
            if (ancestor.clip_y) {
                info.has_clip_y = true;
                const bottom = @min(info.visible.y + info.visible.height, clip.y + clip.height);
                info.visible.y = @max(info.visible.y, clip.y);
                info.visible.height = @max(0, bottom - info.visible.y);
            }
            if (info.visible.width <= 0 or info.visible.height <= 0) {
                info.clipped_out = true;
                return info;
            }
        }
        if (ancestor.clip_parent == parent) break;
        parent = ancestor.clip_parent;
    }
    return info;
}

fn resolve_layer(ctx: *const Context, id: Id) Layer {
    if (ctx.ids.getPtr(id)) |decl| return decl.layer;
    return .page;
}

fn format_source(buf: *[SOURCE_TEXT_MAX]u8, src: std.lang.SourceLocation) u8 {
    const out = std.fmt.bufPrint(buf, "{s}:{d}:{d}", .{
        src.file,
        src.line,
        src.column,
    }) catch |err| switch (err) {
        error.NoSpaceLeft => buf[0..],
    };
    return @intCast(out.len);
}

/// Inspect the last rendered frame held in `ctx` for structural layout invariants:
/// 1. Zero Clay layout errors (`ctx.clay_error_count == 0`).
/// 2. Zero duplicate element IDs (`ctx.duplicate_ids == 0`).
/// 3. Zero visible interactive targets with zero/negative area (`w <= 0` or `h <= 0`).
/// 4. No visible interactive control overflowing viewport or unclipped parent container.
/// 5. No sibling interactive controls overlapping with area > `opts.overlap_area_max`.
pub fn audit_frame(
    gpa: Allocator,
    ctx: *const Context,
    frame_metrics: Metrics,
    opts: AuditOptions,
) Allocator.Error!AuditReport {
    var report: AuditReport = .{
        .tagged_count = @intCast(ctx.tags.items.len),
        .duplicate_ids = ctx.duplicate_ids,
    };

    if (ctx.clay_error_count > 0) {
        report.add(.{
            .kind = .layout_error,
            .duplicate_count = ctx.clay_error_count,
        });
    }

    if (ctx.duplicate_ids > 0) {
        if (ctx.duplicate_source != null or opts.strict) {
            var v: Violation = .{
                .kind = .duplicate_id,
                .duplicate_count = ctx.duplicate_ids,
            };
            if (ctx.duplicate_source) |src| {
                v.source_len = format_source(&v.source_buf, src);
            }
            report.add(v);
        } else {
            report.legacy_duplicate_ids += ctx.duplicate_ids;
        }
    }

    const viewport: Rect = .{
        .x = 0,
        .y = 0,
        .width = frame_metrics.size.width,
        .height = frame_metrics.size.height,
    };

    var seen: std.AutoHashMapUnmanaged(Id, void) = .empty;
    defer seen.deinit(gpa);
    var entries: std.ArrayList(ElementEntry) = .empty;
    defer entries.deinit(gpa);

    // Collect interactive elements from rendered user data (preserving frame order).
    for (ctx.data.items) |*data| {
        if (data.id == .none) continue;
        if (!is_interactive_semantic(data.semantic)) continue;
        if (seen.contains(data.id)) continue;
        try seen.put(gpa, data.id, {});
        if (entries.items.len >= INTERACTIVE_MAX) break;

        const decl = ctx.ids.getPtr(data.id);
        const box = ctx.box_of(data.id) orelse command_box(ctx, data.id) orelse continue;
        const clip = compute_clip(ctx, data.id, box);

        // Respect intentional scroll/clip containers: elements scrolled completely out of view
        // are not visible interactive targets.
        if (clip.clipped_out and (clip.has_clip_x or clip.has_clip_y)) continue;

        var entry: ElementEntry = .{
            .id = data.id,
            .parent = if (decl) |d| d.parent else data.parent,
            .clip_parent = if (decl) |d| d.clip_parent else data.parent,
            .semantic = data.semantic,
            .layer = resolve_layer(ctx, data.id),
            .box = box,
            .visible = clip.visible,
            .has_clip_x = clip.has_clip_x,
            .has_clip_y = clip.has_clip_y,
            .disabled = data.semantic_state.disabled or data.states.disabled,
        };
        entry.tag_len = copy_name(&entry.tag_buf, ctx, data);
        report.interactive_count += 1;

        // Invariant: no zero-area visible clickable target.
        if (box.width <= 0 or box.height <= 0) {
            var v: Violation = .{
                .kind = .zero_area_target,
                .rect_a = box,
                .semantic_a = entry.semantic,
            };
            v.set_tag_a(entry.label_slice());
            report.add(v);
            continue;
        }

        // Invariant: viewport containment (respecting clip_x/clip_y scroll axes).
        const eps = opts.bounds_eps;
        const x_check = if (entry.has_clip_x) entry.visible else entry.box;
        const y_check = if (entry.has_clip_y) entry.visible else entry.box;
        const out_x = x_check.x < -eps or x_check.x + x_check.width > viewport.width + eps;
        const out_y = y_check.y < -eps or y_check.y + y_check.height > viewport.height + eps;
        if (out_x or out_y) {
            var v: Violation = .{
                .kind = .viewport_overflow,
                .rect_a = .{
                    .x = x_check.x,
                    .y = y_check.y,
                    .width = x_check.width,
                    .height = y_check.height,
                },
                .rect_b = viewport,
                .semantic_a = entry.semantic,
            };
            v.set_tag_a(entry.label_slice());
            report.add(v);
        }

        // Invariant: immediate non-clipping parent containment on the same layer.
        if (opts.check_parent_overflow and entry.clip_parent != .none) {
            if (ctx.ids.getPtr(entry.clip_parent)) |p_decl| {
                if (p_decl.layer == entry.layer) {
                    if (ctx.box_of(entry.clip_parent)) |p_box| {
                        const bad_x = !p_decl.clip_x and !entry.has_clip_x and p_box.width > 0 and
                            (entry.box.x < p_box.x - eps or
                                entry.box.x + entry.box.width > p_box.x + p_box.width + eps);
                        const bad_y = !p_decl.clip_y and !entry.has_clip_y and p_box.height > 0 and
                            (entry.box.y < p_box.y - eps or
                                entry.box.y + entry.box.height > p_box.y + p_box.height + eps);
                        if (bad_x or bad_y) {
                            var v: Violation = .{
                                .kind = .parent_overflow,
                                .rect_a = entry.box,
                                .rect_b = p_box,
                                .semantic_a = entry.semantic,
                            };
                            v.set_tag_a(entry.label_slice());
                            report.add(v);
                        }
                    }
                }
            }
        }

        try entries.append(gpa, entry);
    }

    // Invariant: sibling interactive controls in the same bar/container must not overlap > 1px^2.
    if (opts.check_sibling_overlap) {
        const items = entries.items;
        for (items, 0..) |*a, i| {
            const vis_a = rect_intersect(a.visible, viewport);
            if (rect_area(vis_a) <= 0) continue;
            for (items[i + 1 ..]) |*b| {
                if (a.layer != b.layer) continue;
                const same_parent = (a.parent != .none and a.parent == b.parent) or
                    (a.clip_parent != .none and a.clip_parent == b.clip_parent);
                if (!same_parent) continue;
                if (is_ancestor(ctx, a.id, b.id) or is_ancestor(ctx, b.id, a.id)) continue;
                const vis_b = rect_intersect(b.visible, viewport);
                const inter = rect_intersect(vis_a, vis_b);
                const area = rect_area(inter);
                if (area > opts.overlap_area_max) {
                    var v: Violation = .{
                        .kind = .sibling_overlap,
                        .rect_a = vis_a,
                        .rect_b = vis_b,
                        .metric = area,
                        .semantic_a = a.semantic,
                        .semantic_b = b.semantic,
                    };
                    v.set_tag_a(a.label_slice());
                    v.set_tag_b(b.label_slice());
                    report.add(v);
                }
            }
        }
    }

    return report;
}

fn command_box(ctx: *const Context, id: Id) ?Rect {
    for (ctx.commands.items) |*cmd| {
        if (cmd.data == .none) continue;
        const data = &ctx.data.items[@backingInt(cmd.data)];
        if (data.id == id) return cmd.box;
    }
    return null;
}

/// Enumerate every visible, unoccluded interactive (or tagged clickable) target in the current
/// frame, deduplicated by ID.
pub fn collect_hover_targets(
    gpa: Allocator,
    ctx: *const Context,
    frame_metrics: Metrics,
    max_targets: u32,
) Allocator.Error!std.ArrayList(HoverTarget) {
    var out: std.ArrayList(HoverTarget) = .empty;
    errdefer out.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(Id, void) = .empty;
    defer seen.deinit(gpa);

    const viewport: Rect = .{
        .x = 0,
        .y = 0,
        .width = frame_metrics.size.width,
        .height = frame_metrics.size.height,
    };

    for (ctx.data.items) |*data| {
        if (out.items.len >= max_targets) break;
        if (data.id == .none) continue;
        if (!is_interactive_semantic(data.semantic)) continue;
        if (data.semantic_state.disabled or data.states.disabled) continue;
        if (seen.contains(data.id)) continue;

        const box = ctx.box_of(data.id) orelse command_box(ctx, data.id) orelse continue;
        if (box.width <= 0 or box.height <= 0) continue;
        const clip = compute_clip(ctx, data.id, box);
        if (clip.clipped_out) continue;
        const visible = rect_intersect(clip.visible, viewport);
        if (visible.width < 1 or visible.height < 1) continue;

        const center = visible.center();
        const layer = resolve_layer(ctx, data.id);
        const probe: ymui.context.Target = .{
            .id = data.id,
            .box = box,
            .clip = visible,
            .layer = layer,
        };
        if (ctx.match_point(center, probe) != .yes) continue;

        try seen.put(gpa, data.id, {});
        var target: HoverTarget = .{
            .id = data.id,
            .semantic = data.semantic,
            .layer = layer,
            .box = box,
            .visible = visible,
            .center = center,
        };
        target.tag_len = copy_name(&target.tag_buf, ctx, data);
        try out.append(gpa, target);
    }

    return out;
}

const ElementSnap = struct {
    box: Rect,
    layer: Layer,
    semantic: Semantic,
    tag_buf: [TAG_TEXT_MAX]u8 = undefined,
    tag_len: u8 = 0,
};

const VisualSnap = struct {
    hovered: bool = false,
    fill_hash: u64 = 0,
};

fn visual_signature(ctx: *const Context, id: Id) VisualSnap {
    var snap: VisualSnap = .{};
    var hasher = std.hash.Wyhash.init(0);
    for (ctx.commands.items) |*cmd| {
        if (cmd.data == .none) continue;
        const data = &ctx.data.items[@backingInt(cmd.data)];
        if (data.id != id and !is_ancestor(ctx, id, data.id)) continue;
        if (data.states.hover) snap.hovered = true;
        hasher.update(std.mem.asBytes(&data.states));
        hasher.update(std.mem.asBytes(&data.color));
        hasher.update(std.mem.asBytes(&data.border_color));
        switch (cmd.kind) {
            .rectangle => |r| hasher.update(std.mem.asBytes(&r.color)),
            .border => |b| hasher.update(std.mem.asBytes(&b.color)),
            .text => |t| hasher.update(std.mem.asBytes(&t.color)),
            else => {},
        }
    }
    snap.fill_hash = hasher.final();
    return snap;
}

fn capture_layout_snapshot(
    gpa: Allocator,
    ctx: *const Context,
) Allocator.Error!std.AutoHashMapUnmanaged(Id, ElementSnap) {
    var map: std.AutoHashMapUnmanaged(Id, ElementSnap) = .empty;
    errdefer map.deinit(gpa);
    for (ctx.data.items) |*data| {
        if (data.id == .none) continue;
        if (map.contains(data.id)) continue;
        const box = ctx.box_of(data.id) orelse continue;
        if (box.width <= 0 or box.height <= 0) continue;
        var snap: ElementSnap = .{
            .box = box,
            .layer = resolve_layer(ctx, data.id),
            .semantic = data.semantic,
        };
        snap.tag_len = copy_name(&snap.tag_buf, ctx, data);
        try map.put(gpa, data.id, snap);
    }
    return map;
}

/// Sweep every visible unoccluded interactive target in the current frame, moving the pointer
/// to each target's center and then to a neutral off-target point.
///
/// `driver` must provide `fn move_and_settle(*Driver, point: Point) !void`.
pub fn audit_hover_sweep(
    gpa: Allocator,
    ctx: *const Context,
    frame_metrics: Metrics,
    driver: anytype,
    opts: AuditOptions,
) !AuditReport {
    var report: AuditReport = .{};

    // Start from a neutral off-target pointer position so the baseline has no active hover.
    const off_target: Point = .{ .x = -16, .y = -16 };
    try driver.move_and_settle(off_target);

    var baseline = try capture_layout_snapshot(gpa, ctx);
    defer baseline.deinit(gpa);

    var targets = try collect_hover_targets(gpa, ctx, frame_metrics, opts.max_hover_targets);
    defer targets.deinit(gpa);

    const viewport: Rect = .{
        .x = 0,
        .y = 0,
        .width = frame_metrics.size.width,
        .height = frame_metrics.size.height,
    };

    for (targets.items) |*target| {
        const before_vis = visual_signature(ctx, target.id);
        try driver.move_and_settle(target.center);
        report.hover_targets_swept += 1;

        if (ctx.clay_error_count > 0) {
            report.add(.{ .kind = .layout_error, .duplicate_count = ctx.clay_error_count });
        }

        if (ctx.duplicate_ids > 0) {
            if (ctx.duplicate_source != null or opts.strict) {
                var v: Violation = .{
                    .kind = .hover_duplicate_id,
                    .duplicate_count = ctx.duplicate_ids,
                };
                if (ctx.duplicate_source) |src| {
                    v.source_len = format_source(&v.source_buf, src);
                }
                v.set_tag_b(target.name());
                report.add(v);
            } else {
                report.legacy_duplicate_ids += ctx.duplicate_ids;
            }
        }

        const after_vis = visual_signature(ctx, target.id);
        if (after_vis.hovered or after_vis.fill_hash != before_vis.fill_hash) {
            report.hover_visual_changes += 1;
        }

        // Check hovered target remains cleanly painted within viewport bounds.
        if (ctx.box_of(target.id)) |hovered_box| {
            const clip = compute_clip(ctx, target.id, hovered_box);
            const x_box = if (clip.has_clip_x) clip.visible else hovered_box;
            const y_box = if (clip.has_clip_y) clip.visible else hovered_box;
            const eps = opts.bounds_eps;
            if (x_box.x < -eps or x_box.x + x_box.width > viewport.width + eps or
                y_box.y < -eps or y_box.y + y_box.height > viewport.height + eps)
            {
                var v: Violation = .{
                    .kind = .hover_bounds_violation,
                    .rect_a = hovered_box,
                    .rect_b = viewport,
                    .semantic_a = target.semantic,
                };
                v.set_tag_a(target.name());
                report.add(v);
            }
        }

        // Verify zero unrelated layout shifts on the same or lower layer.
        var it = baseline.iterator();
        while (it.next()) |entry| {
            const id = entry.key_ptr.*;
            const before = entry.value_ptr.*;
            // Tooltips/popovers may appear or animate in higher layers on hover.
            if (before.layer.z() > target.layer.z()) continue;
            if (id == target.id or is_ancestor(ctx, target.id, id)) continue;
            const after_box = ctx.box_of(id) orelse continue;
            const delta = max_rect_delta(before.box, after_box);
            if (delta > opts.shift_eps) {
                var v: Violation = .{
                    .kind = .hover_layout_shift,
                    .rect_a = before.box,
                    .rect_b = after_box,
                    .metric = delta,
                    .semantic_a = before.semantic,
                    .semantic_b = target.semantic,
                };
                v.set_tag_a(before.tag_buf[0..before.tag_len]);
                v.set_tag_b(target.name());
                report.add(v);
                break;
            }
        }
    }

    // Move pointer off-target and verify zero sticky hover state and clean layout restore.
    try driver.move_and_settle(off_target);

    if (ctx.duplicate_ids > 0) {
        if (ctx.duplicate_source != null or opts.strict) {
            var v: Violation = .{
                .kind = .hover_duplicate_id,
                .duplicate_count = ctx.duplicate_ids,
            };
            if (ctx.duplicate_source) |src| {
                v.source_len = format_source(&v.source_buf, src);
            }
            report.add(v);
        } else {
            report.legacy_duplicate_ids += ctx.duplicate_ids;
        }
    }

    var sticky_seen: std.AutoHashMapUnmanaged(Id, void) = .empty;
    defer sticky_seen.deinit(gpa);
    for (ctx.data.items) |*data| {
        if (data.id == .none or !data.states.hover) continue;
        if (sticky_seen.contains(data.id)) continue;
        try sticky_seen.put(gpa, data.id, {});
        var v: Violation = .{
            .kind = .hover_sticky,
            .rect_a = ctx.box_of(data.id) orelse .{},
            .semantic_a = data.semantic,
        };
        var name_buf: [TAG_TEXT_MAX]u8 = undefined;
        const len = copy_name(&name_buf, ctx, data);
        v.set_tag_a(name_buf[0..len]);
        report.add(v);
    }

    return report;
}

// ============================================================================
// In-process deterministic model-free QA & layout-fuzz harness
// ============================================================================

pub const Harness = struct {
    gpa: Allocator,
    app: *App,
    ctx: *Context,
    t: Testing,
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, viewport: Viewport, scale: f32) !Harness {
        const app = try gpa.create(App);
        errdefer gpa.destroy(app);
        app.* = .init(gpa);
        errdefer app.deinit();
        const ctx = try Context.create(gpa, .{
            .elements_max = 16384,
            .commands_max = 32768,
            .clay_elements_max = 32768,
            .reduce_motion = true,
        });
        errdefer ctx.destroy(gpa);
        const frame_metrics = Metrics.pixels(.{
            .width = viewport.width,
            .height = viewport.height,
        }, scale);
        var t: Testing = .init(gpa, frame_metrics);
        errdefer t.deinit();
        t.allow_duplicate_ids = true;
        t.log_duplicate_id = false;
        return .{
            .gpa = gpa,
            .app = app,
            .ctx = ctx,
            .t = t,
            .arena = .init(gpa),
        };
    }

    pub fn deinit(h: *Harness) void {
        h.arena.deinit();
        h.t.deinit();
        h.ctx.destroy(h.gpa);
        h.app.deinit();
        h.gpa.destroy(h.app);
        h.* = undefined;
    }

    pub fn set_viewport(h: *Harness, viewport: Viewport, scale: f32) void {
        h.t.frame_metrics = Metrics.pixels(.{
            .width = viewport.width,
            .height = viewport.height,
        }, scale);
    }

    pub fn settle(h: *Harness) !void {
        _ = h.t.settle(h.ctx, h.app) catch |err| switch (err) {
            error.NotSettled => {},
            else => return err,
        };
    }

    pub fn move_and_settle(h: *Harness, position: Point) !void {
        try h.t.push(.{ .motion = .{ .position = position } });
        try h.settle();
    }

    pub fn click_point(h: *Harness, position: Point) !void {
        try h.t.click(position);
        try h.settle();
    }

    pub fn click_tag_if_present(h: *Harness, tag: []const u8) !bool {
        if (h.ctx.find_tag(tag) == null) return false;
        h.t.click_tag(h.ctx, tag) catch return false;
        try h.settle();
        return true;
    }

    pub fn press_key(h: *Harness, code: ymui.event.KeyCode, mods: ymui.event.Modifiers) !void {
        try h.t.press_key(code, mods);
        try h.settle();
    }

    pub fn wheel(h: *Harness, position: Point, dy: f32) !void {
        try h.t.push(.{ .motion = .{ .position = position } });
        try h.t.push(.{ .wheel = .{ .position = position, .delta = .{ .x = 0, .y = dy } } });
        try h.settle();
    }
};

const SYNTHETIC_SESSIONS = [_]wire.SessionSummary{
    .{ .id = "s_main", .title = "Refactor layout audit pipeline", .status = .idle },
    .{ .id = "s_worker_parent", .title = "Investigate scroll & hover state", .status = .running },
    .{ .id = "s_docs", .title = "Update architecture notes", .status = .idle },
};

const RICH_TIMELINE_JSON =
    \\{"snapshot_seq":7,"session":{"id":"s_main","status":"running","last_seq":7},"items":[
    \\  {"id":"u_1","kind":"user_message","status":"completed","data":{
    \\    "text":"Audit the layout engine, markdown tables, code fences, and approval dialogs."
    \\  }},
    \\  {"id":"a_1","kind":"agent_message","status":"completed","data":{"text":"
++ "# Layout Audit Overview\\n\\n## Narrow & Wide Tables\\n\\n" ++
    "| Key | Value |\\n|---|---|\\n| seed | 42 |\\n| scale | 1.5x |\\n\\n" ++
    "| Col A | Col B | Col C | Col D | Col E | Col F |\\n" ++
    "|---|---|---|---|---|---|\\n" ++
    "| alpha-long-token | beta-metrics | gamma-1280 | " ++
    "delta-guard | epsilon-clip | zeta-hover |\\n" ++
    "| row2-alpha | row2-beta | row2-gamma | row2-delta | row2-epsilon | row2-zeta |\\n\\n" ++
    "```zig\\npub fn audit_check(w: f32, h: f32) bool {\\n" ++
    "    return w > 0 and h > 0;\\n}\\n```\\n\\n" ++
    "- First checklist item with `inline_code`\\n- Second item verifying wrap bounds" ++
    \\"}},
    \\  {"id":"t_1","kind":"tool_call","status":"completed","data":{
    \\    "tool":"read","args":{"path":"ui/gui/headless.zig"},
    \\    "output":"const CommandKind = enum(u8) { audit_frame };\n// ok"
    \\  }},
    \\  {"id":"c_1","kind":"command","status":"completed","data":{
    \\    "command":"zig build check_clients","output":"Build Summary: 0 errors","exit":0
    \\  }}
    \\],"requests":[
    \\  {"request":"req_42","session":"s_main","kind":"command",
    \\   "title":"Run shell check?",
    \\   "reason":"Allow running zig build gui_qa in the workspace?",
    \\   "available_decisions":["once","session","deny"]}
    \\]}
;

const SYNTHETIC_DIFF_TEXT =
    \\--- a/src/layout.zig
    \\+++ b/src/layout.zig
    \\@@ -10,3 +10,4 @@
    \\ pub fn measure(w: f32) f32 {
    \\-    return w;
    \\+    const clamped = @max(0, w);
    \\+    return clamped;
    \\ }
;

fn populate_base_workspace(h: *Harness) !void {
    h.app.set_project("ymir-qa");
    h.app.set_project_root("/workspace/ymir-qa");
    try h.app.set_sessions(&SYNTHETIC_SESSIONS);
    try h.app.set_current("s_main");
    h.app.session_up = true;
}

fn populate_rich_conversation(h: *Harness) !void {
    try populate_base_workspace(h);
    const arena = h.arena.allocator();
    const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        RICH_TIMELINE_JSON,
        parse_opts,
    );
    try h.app.timeline.load(arena, snapshot);
    h.app.timeline.turn_status = .running;

    // Populate queued follow-up messages for the active session.
    const q = try h.app.queues.get(h.gpa, "s_main");
    try q.load(h.gpa, &.{
        .{
            .id = "q_1",
            .text = "Verify hover sweep at 1280x800 and 1600x900",
            .mode = .queue,
        },
        .{
            .id = "q_2",
            .text = "Check table horizontal clip inside timeline",
            .mode = .steer,
        },
    });
    h.app.composer.set_text("Draft follow-up prompt");
}

fn populate_sidebar_subagents_btw(h: *Harness) !void {
    try populate_base_workspace(h);
    _ = h.app.subagents.load(&.{
        .{
            .session = "sub_planner",
            .state = "running",
            .name = "Planner lane",
            .role = "planner",
        },
        .{
            .session = "sub_worker",
            .state = "completed",
            .name = "Layout worker",
            .role = "worker",
        },
        .{
            .session = "sub_nested",
            .state = "queued",
            .name = "Nested reviewer",
            .role = "reviewer",
        },
    }, &.{});
    try h.app.btw.set("s_main", "s_main_btw");
    h.app.btw.mark_asked("s_main_btw", "Quick side check on clip_x");
    h.app.panels.hidden.set(.left, false);
}

fn populate_right_dock(h: *Harness) !void {
    try populate_base_workspace(h);
    h.app.panels.hidden.set(.right, false);
    h.app.files.receive(&.{
        "README.md",
        "build.zig",
        "ui/app/app.zig",
        "ui/gui/headless.zig",
        "ui/gui/headless_run.zig",
    });
    _ = h.app.files.open(.{ .path = "ui/gui/headless.zig" });
    const sample_src = "const std = @import(\"std\");\npub const SIDE_MIN: f32 = 200;\n";
    try h.app.files.receive_source(
        h.gpa,
        sample_src,
        sample_src.len,
        &.{},
    );
    try h.app.diff.load(&.{.{
        .path = "src/layout.zig",
        .status = .modified,
        .patch = SYNTHETIC_DIFF_TEXT,
        .add = 2,
        .del = 1,
    }}, "main", "HEAD");
    try h.app.terminals.open();
    if (h.app.terminals.active()) |_| {
        try h.app.terminals.type_line(h.gpa, "zig build check_clients");
    }
    const plan_mod = ymir_app.plan_view;
    const steps = [_]plan_mod.Step{
        .{ .n = 1, .title = "Add headless audit verbs", .state = .done, .who = "qa" },
        .{ .n = 2, .title = "Run deterministic fuzz matrix", .state = .active, .who = "qa" },
        .{ .n = 3, .title = "Verify zero regressions", .state = .todo, .who = "qa" },
    };
    const plan: plan_mod.Plan = .{
        .id = 1,
        .cwd = "/workspace/ymir-qa",
        .title = "QA Harness Verification",
        .summary = "Model-free layout and hover verification",
        .state = .open,
        .steps = &steps,
    };
    _ = try h.app.plan.poll_apply(h.gpa, "/workspace/ymir-qa", "s_main", .{
        .cwd = "/workspace/ymir-qa",
        .selected = 1,
        .others = &.{},
        .wanted = &.{1},
        .updates = &.{.{ .plan = plan, .stamp = 1 }},
    });
    const right_leaf = h.app.dock.find(.views).leaf;
    inline for ([_]ymir_app.dock.Item{ .files, .file, .plan }) |item| {
        if (!h.app.dock.contains(item)) try h.app.dock.open(item, right_leaf);
    }
}

/// Apply one deterministic scenario fixture to `h`.
pub fn setup_scenario(h: *Harness, scenario: Scenario) !void {
    switch (scenario) {
        .empty_session => {
            h.app.set_project("ymir-qa");
            try h.settle();
        },
        .rich_conversation => {
            try populate_rich_conversation(h);
            try h.settle();
        },
        .sidebar_subagents_btw => {
            try populate_sidebar_subagents_btw(h);
            try h.settle();
        },
        .right_dock_panels => {
            try populate_right_dock(h);
            try h.settle();
        },
        .topbar_crumbs => {
            try populate_base_workspace(h);
            try h.settle();
            _ = try h.click_tag_if_present("crumb_project");
        },
        .settings_tabs => {
            try populate_base_workspace(h);
            try h.settle();
            h.app.settings_window.shown = true;
            h.app.settings_window.schema_page = .general;
            try h.settle();
        },
        .command_palette => {
            try populate_base_workspace(h);
            h.app.palette.open_command();
            try h.settle();
        },
    }
}

pub const Finding = struct {
    scenario: Scenario,
    viewport: Viewport,
    scale: f32,
    substate_buf: [TAG_TEXT_MAX]u8 = undefined,
    substate_len: u8 = 0,
    violation: Violation,

    pub fn substate(f: *const Finding) []const u8 {
        return f.substate_buf[0..f.substate_len];
    }

    pub fn set_substate(f: *Finding, text: []const u8) void {
        const n: usize = @min(text.len, TAG_TEXT_MAX);
        @memcpy(f.substate_buf[0..n], text[0..n]);
        f.substate_len = @intCast(n);
    }
};

pub const FuzzConfig = struct {
    seed: u64 = DEFAULT_SEED,
    fuzz_steps: u32 = FUZZ_STEPS_DEFAULT,
    viewports: []const Viewport = &FUZZ_VIEWPORTS,
    scales: []const f32 = &FUZZ_SCALES,
    scenarios: []const Scenario = std.enums.values(Scenario),
    audit: AuditOptions = .{},
    sweep_hover: bool = true,
};

/// Pre-existing layout/hover defects discovered in untouched screens.
/// In default mode these are logged as tracked known issues (xfail) so the harness stays green
/// on verified invariants while catching every new regression. Pass `--strict` to fail on them.
pub const KnownIssue = enum(u8) {
    /// Stacked approval card + queue + composer overflows compact viewports at 1.5x-2.0x scale.
    rich_conversation_compact_scale_overflow,
    /// Hovering `subagent_fold_0` in sidebar shifts the row height by 4px (16px -> 20px).
    sidebar_subagent_fold_hover_jitter,
    /// Settings controls (choices/toggles) overflow 640px viewport horizontally at 2.0x UI scale.
    settings_2x_narrow_overflow,
};

pub fn classify_known_issue(
    scenario: Scenario,
    viewport: Viewport,
    scale: f32,
    v: *const Violation,
) ?KnownIssue {
    if (v.kind == .viewport_overflow and scale >= 2.0 and viewport.width <= 640) {
        const settings_tags = std.StaticStringMap(void).initComptime(.{
            .{ "thinking", {} },
            .{ "model", {} },
            .{ "set_images", {} },
            .{ "set_images_full_res", {} },
        });
        if (settings_tags.has(v.tag_a())) return .settings_2x_narrow_overflow;
    }
    switch (scenario) {
        .rich_conversation => {
            const composer_tags = std.StaticStringMap(void).initComptime(.{
                .{ "prompt", {} },
                .{ "attach", {} },
                .{ "access", {} },
                .{ "mic", {} },
                .{ "send", {} },
            });
            if (v.kind == .viewport_overflow and scale >= 1.5 and viewport.height <= 600 and
                composer_tags.has(v.tag_a()))
            {
                return .rich_conversation_compact_scale_overflow;
            }
        },
        .sidebar_subagents_btw => {
            if (v.kind == .hover_layout_shift and
                std.mem.eql(u8, v.tag_b(), "subagent_fold_0"))
            {
                return .sidebar_subagent_fold_hover_jitter;
            }
        },
        .settings_tabs, .empty_session, .right_dock_panels, .topbar_crumbs, .command_palette => {},
    }
    return null;
}

pub const FuzzSummary = struct {
    seed: u64,
    states_tested: u32 = 0,
    frames_audited: u32 = 0,
    hover_targets_swept: u32 = 0,
    hover_visual_changes: u32 = 0,
    total_violations: u32 = 0,
    known_issues: u32 = 0,
    known_issue_counts: std.EnumArray(KnownIssue, u32) = .initFill(0),
    legacy_duplicate_ids: u32 = 0,
    findings: [VIOLATIONS_MAX]Finding = undefined,
    finding_len: u32 = 0,

    pub fn ok(s: *const FuzzSummary) bool {
        return s.total_violations == 0;
    }

    pub fn slice(s: *const FuzzSummary) []const Finding {
        return s.findings[0..s.finding_len];
    }

    fn record_report(
        s: *FuzzSummary,
        scenario: Scenario,
        substate: []const u8,
        viewport: Viewport,
        scale: f32,
        report: *const AuditReport,
        strict: bool,
    ) void {
        s.frames_audited += 1;
        s.hover_targets_swept += report.hover_targets_swept;
        s.hover_visual_changes += report.hover_visual_changes;
        s.legacy_duplicate_ids += report.legacy_duplicate_ids;

        var kept: u32 = 0;
        for (report.slice()) |v| {
            if (!strict) {
                if (classify_known_issue(scenario, viewport, scale, &v)) |issue| {
                    s.known_issues += 1;
                    s.known_issue_counts.set(issue, s.known_issue_counts.get(issue) + 1);
                    continue;
                }
            }
            kept += 1;
            if (s.finding_len >= VIOLATIONS_MAX) continue;
            var finding: Finding = .{
                .scenario = scenario,
                .viewport = viewport,
                .scale = scale,
                .violation = v,
            };
            finding.set_substate(substate);
            s.findings[s.finding_len] = finding;
            s.finding_len += 1;
        }
        s.total_violations += kept;
        if (report.total_violations > report.violation_len) {
            s.total_violations += report.total_violations - report.violation_len;
        }
    }

    pub fn write(s: *const FuzzSummary, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print(
            "gui_qa: {s} seed={d} states={d} frames={d} hover_targets={d} " ++
                "hover_changes={d} violations={d} known_issues={d} legacy_dup_ids={d}\n",
            .{
                if (s.ok()) "PASS" else "FAIL",
                s.seed,
                s.states_tested,
                s.frames_audited,
                s.hover_targets_swept,
                s.hover_visual_changes,
                s.total_violations,
                s.known_issues,
                s.legacy_duplicate_ids,
            },
        );
        if (s.known_issues > 0) {
            for (std.enums.values(KnownIssue)) |issue| {
                const count = s.known_issue_counts.get(issue);
                if (count > 0) {
                    try out.print("  xfail {t}: {d} occurrence(s)\n", .{ issue, count });
                }
            }
        }
        for (s.slice(), 0..) |*f, idx| {
            try out.print("  [{d}] {s}", .{ idx + 1, f.scenario.title() });
            if (f.substate_len > 0) try out.print("/{s}", .{f.substate()});
            try out.print(" @{d:.0}x{d:.0} scale={d:.2}: ", .{
                f.viewport.width,
                f.viewport.height,
                f.scale,
            });
            try f.violation.write(out);
            try out.writeByte('\n');
        }
    }
};

fn audit_state_once(
    gpa: Allocator,
    h: *Harness,
    summary: *FuzzSummary,
    scenario: Scenario,
    substate: []const u8,
    viewport: Viewport,
    scale: f32,
    opts: AuditOptions,
    sweep_hover: bool,
) !void {
    summary.states_tested += 1;
    const frame_rep = try audit_frame(gpa, h.ctx, h.t.frame_metrics, opts);
    summary.record_report(scenario, substate, viewport, scale, &frame_rep, opts.strict);
    if (sweep_hover) {
        const hover_rep = try audit_hover_sweep(gpa, h.ctx, h.t.frame_metrics, h, opts);
        summary.record_report(scenario, substate, viewport, scale, &hover_rep, opts.strict);
    }
}

/// Run the deterministic multi-scenario, multi-viewport/scale audit suite + seeded PRNG fuzzer.
pub fn run_suite(gpa: Allocator, config: FuzzConfig) !FuzzSummary {
    var summary: FuzzSummary = .{ .seed = config.seed };
    var prng = std.Random.DefaultPrng.init(config.seed);
    const rng = prng.random();

    for (config.scenarios) |scenario| {
        // 1. Matrix sweep across configured viewports and UI scales.
        for (config.viewports) |vp| {
            for (config.scales) |scale| {
                var h = try Harness.init(gpa, vp, scale);
                defer h.deinit();
                try setup_scenario(&h, scenario);

                // Sweep hover on canonical viewports to keep suite fast while thorough.
                const do_hover = config.sweep_hover and
                    (scale == 1.0 or (vp.width == 1280 and scale == 2.0));
                try audit_state_once(
                    gpa,
                    &h,
                    &summary,
                    scenario,
                    "default",
                    vp,
                    scale,
                    config.audit,
                    do_hover,
                );

                // Scenario-specific sub-states on standard desktop scale 1.0.
                if (scale == 1.0 and vp.width >= 1024) {
                    try run_scenario_substates(gpa, &h, &summary, scenario, vp, scale, config);
                }
            }
        }

        // 2. Seeded PRNG interaction fuzzer (hover, click, scroll, resize, scale, keys).
        if (config.fuzz_steps > 0) {
            const start_vp = config.viewports[rng.uintLessThan(usize, config.viewports.len)];
            const start_scale = config.scales[rng.uintLessThan(usize, config.scales.len)];
            var h = try Harness.init(gpa, start_vp, start_scale);
            defer h.deinit();
            try setup_scenario(&h, scenario);

            var cur_vp = start_vp;
            var cur_scale = start_scale;
            for (0..config.fuzz_steps) |step_idx| {
                const action = rng.enumValue(FuzzAction);
                switch (action) {
                    .hover_target => {
                        var targets = try collect_hover_targets(gpa, h.ctx, h.t.frame_metrics, 64);
                        defer targets.deinit(gpa);
                        if (targets.items.len > 0) {
                            const pick = targets.items[rng.uintLessThan(usize, targets.items.len)];
                            try h.move_and_settle(pick.center);
                        } else {
                            try h.move_and_settle(.{ .x = -10, .y = -10 });
                        }
                    },
                    .hover_off => try h.move_and_settle(.{ .x = -16, .y = -16 }),
                    .click_target => {
                        var targets = try collect_hover_targets(gpa, h.ctx, h.t.frame_metrics, 64);
                        defer targets.deinit(gpa);
                        if (targets.items.len > 0) {
                            const pick = targets.items[rng.uintLessThan(usize, targets.items.len)];
                            // Avoid clicking quit/close window controls during fuzzing.
                            if (!std.mem.eql(u8, pick.name(), "quit_confirm")) {
                                try h.click_point(pick.center);
                            }
                        }
                    },
                    .scroll => {
                        const px = rng.float(f32) * cur_vp.width;
                        const py = rng.float(f32) * cur_vp.height;
                        const dy: f32 = if (rng.boolean()) 3 else -3;
                        try h.wheel(.{ .x = px, .y = py }, dy);
                    },
                    .resize => {
                        cur_vp = config.viewports[rng.uintLessThan(usize, config.viewports.len)];
                        h.set_viewport(cur_vp, cur_scale);
                        try h.settle();
                    },
                    .rescale => {
                        cur_scale = config.scales[rng.uintLessThan(usize, config.scales.len)];
                        h.set_viewport(cur_vp, cur_scale);
                        try h.settle();
                    },
                    .key_nav => {
                        const keys = [_]ymui.event.KeyCode{ .tab, .down, .up, .escape };
                        const k = keys[rng.uintLessThan(usize, keys.len)];
                        try h.press_key(k, .{});
                    },
                }

                var sub_buf: [TAG_TEXT_MAX]u8 = undefined;
                const sub_text = std.fmt.bufPrint(&sub_buf, "fuzz#{d}:{t}", .{
                    step_idx,
                    action,
                }) catch |err| switch (err) {
                    error.NoSpaceLeft => sub_buf[0..],
                };
                const rep = try audit_frame(gpa, h.ctx, h.t.frame_metrics, config.audit);
                summary.record_report(
                    scenario,
                    sub_text,
                    cur_vp,
                    cur_scale,
                    &rep,
                    config.audit.strict,
                );
            }
        }
    }

    return summary;
}

const FuzzAction = enum(u8) {
    hover_target,
    hover_off,
    click_target,
    scroll,
    resize,
    rescale,
    key_nav,
};

fn run_scenario_substates(
    gpa: Allocator,
    h: *Harness,
    summary: *FuzzSummary,
    scenario: Scenario,
    vp: Viewport,
    scale: f32,
    config: FuzzConfig,
) !void {
    switch (scenario) {
        .sidebar_subagents_btw => {
            // Toggle sidebar collapsed then re-expanded.
            h.app.panels.hidden.set(.left, true);
            try h.settle();
            try audit_state_once(
                gpa,
                h,
                summary,
                scenario,
                "sidebar_collapsed",
                vp,
                scale,
                config.audit,
                false,
            );
            h.app.panels.hidden.set(.left, false);
            try h.settle();
        },
        .right_dock_panels => {
            const dock_items = [_]ymir_app.dock.Item{ .views, .files, .file, .plan };
            for (dock_items) |item| {
                h.app.dock.show(item);
                try h.settle();
                try audit_state_once(
                    gpa,
                    h,
                    summary,
                    scenario,
                    item.label(),
                    vp,
                    scale,
                    config.audit,
                    false,
                );
            }
            // Open "+" dock launcher menu if present.
            if (try h.click_tag_if_present("dock_add")) {
                try audit_state_once(
                    gpa,
                    h,
                    summary,
                    scenario,
                    "dock_launcher",
                    vp,
                    scale,
                    config.audit,
                    false,
                );
            }
        },
        .topbar_crumbs => {
            // Switch from project crumb dropdown to session crumb dropdown.
            try h.press_key(.escape, .{});
            if (try h.click_tag_if_present("crumb_session")) {
                try audit_state_once(
                    gpa,
                    h,
                    summary,
                    scenario,
                    "session_crumb",
                    vp,
                    scale,
                    config.audit,
                    false,
                );
            }
        },
        .settings_tabs => {
            const Page = @TypeOf(h.app.settings_window.schema_page.?);
            for (std.enums.values(Page)) |page| {
                h.app.settings_window.shown = true;
                h.app.settings_window.schema_page = page;
                try h.settle();
                try audit_state_once(
                    gpa,
                    h,
                    summary,
                    scenario,
                    page.title(),
                    vp,
                    scale,
                    config.audit,
                    page == .security,
                );
            }
            // Also audit the About page (schema_page == null).
            h.app.settings_window.schema_page = null;
            try h.settle();
            try audit_state_once(
                gpa,
                h,
                summary,
                scenario,
                "About",
                vp,
                scale,
                config.audit,
                false,
            );
        },
        .command_palette => {
            try h.t.write_text("set");
            try h.settle();
            try audit_state_once(
                gpa,
                h,
                summary,
                scenario,
                "filtered",
                vp,
                scale,
                config.audit,
                false,
            );
        },
        .empty_session, .rich_conversation => {},
    }
}

// ============================================================================
// Unit tests: synthetic fault injection + deterministic App QA fuzz suite
// ============================================================================

const T = std.testing;

test "qa_fuzz: audit_frame catches duplicate element IDs" {
    const gpa = T.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 200 }, 1));
    defer t.deinit();
    t.allow_duplicate_ids = true;
    t.log_duplicate_id = false;

    const DupScene = struct {
        pub fn run(_: @This(), c: *Context) !void {
            for (0..2) |_| {
                // Intentionally omit a loop key at the same @src() to trigger duplicate_ids.
                _ = try ymui.Button.draw(c, @src(), "Dup", .{ .tag = "dup_btn" });
            }
        }
    };

    _ = try ymui.renderer.run_frame(ctx, &t, DupScene{});
    const report = try audit_frame(gpa, ctx, t.frame_metrics, .{});
    try T.expect(!report.ok());
    try T.expect(report.duplicate_ids > 0);
    try T.expectEqual(ViolationKind.duplicate_id, report.slice()[0].kind);
}

test "qa_fuzz: audit_frame catches viewport overflow and respects clip containers" {
    const gpa = T.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 200, .height = 120 }, 1));
    defer t.deinit();

    const OverflowScene = struct {
        clipped: bool,

        fn render(
            self: *@This(),
            _: *ymui.elements.Window,
            _: *ymui.elements.Cx(@This()),
        ) ymui.elements.Element {
            const div = ymui.elements.div;
            const inner = div().flex_row()
                .child(div().w(.{ .fixed = 180 }).h(.{ .fixed = 24 }))
                .child(
                div()
                    .semantic(.button)
                    .tag("oob_btn")
                    .w(.{ .fixed = 80 })
                    .h(.{ .fixed = 24 }),
            );
            return if (self.clipped)
                div().w_full().h_full().overflow_x_hidden().child(inner)
            else
                div().w_full().h_full().child(inner);
        }

        pub fn run(self: *@This(), c: *Context) !void {
            try ymui.elements.mount(c, @This(), self, render);
        }
    };

    // Unclipped overflow must fail with viewport_overflow.
    var unclipped: OverflowScene = .{ .clipped = false };
    _ = try ymui.renderer.run_frame(ctx, &t, &unclipped);
    const bad = try audit_frame(gpa, ctx, t.frame_metrics, .{});
    try T.expect(!bad.ok());
    var saw_overflow = false;
    for (bad.slice()) |v| {
        if (v.kind == .viewport_overflow) saw_overflow = true;
    }
    try T.expect(saw_overflow);

    // Clipped scroll container must not false-flag scrolled/clipped content.
    var clipped: OverflowScene = .{ .clipped = true };
    _ = try ymui.renderer.run_frame(ctx, &t, &clipped);
    const good = try audit_frame(gpa, ctx, t.frame_metrics, .{});
    try T.expect(good.ok());
}

test "qa_fuzz: audit_frame catches zero-area clickable target" {
    const gpa = T.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 300, .height = 120 }, 1));
    defer t.deinit();

    const ZeroScene = struct {
        fn render(
            _: *@This(),
            _: *ymui.elements.Window,
            _: *ymui.elements.Cx(@This()),
        ) ymui.elements.Element {
            const div = ymui.elements.div;
            return div().w_full().h_full().child(
                div().semantic(.button).tag("zero_btn").w(.{ .fixed = 0 }).h(.{ .fixed = 24 }),
            );
        }

        pub fn run(self: *@This(), c: *Context) !void {
            try ymui.elements.mount(c, @This(), self, render);
        }
    };

    var scene: ZeroScene = .{};
    _ = try ymui.renderer.run_frame(ctx, &t, &scene);
    const report = try audit_frame(gpa, ctx, t.frame_metrics, .{});
    try T.expect(!report.ok());
    try T.expectEqual(ViolationKind.zero_area_target, report.slice()[0].kind);
}

test "qa_fuzz: audit_hover_sweep catches unrelated layout shift on hover" {
    const gpa = T.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 120 }, 1));
    defer t.deinit();

    const ShiftScene = struct {
        btn_id: Id = .none,
        hovered_btn: bool = false,

        fn render(
            self: *@This(),
            _: *ymui.elements.Window,
            _: *ymui.elements.Cx(@This()),
        ) ymui.elements.Element {
            const div = ymui.elements.div;
            const extra_w: f32 = if (self.hovered_btn) 40 else 0;
            return div().w_full().h_full().flex_row().gap(.sm)
                .child(
                    div()
                        .semantic(.button)
                        .tag("shift_btn")
                        .w(.{ .fixed = 80 + extra_w })
                        .h(.{ .fixed = 28 }),
                )
                .child(
                div()
                    .semantic(.button)
                    .tag("neighbor_btn")
                    .w(.{ .fixed = 80 })
                    .h(.{ .fixed = 28 }),
            );
        }

        pub fn run(self: *@This(), c: *Context) !void {
            self.hovered_btn = if (self.btn_id != .none)
                if (c.target_of(self.btn_id)) |tgt| c.hovered(tgt) else false
            else
                false;
            try ymui.elements.mount(c, @This(), self, render);
            if (c.find_tag("shift_btn")) |id| self.btn_id = id;
        }
    };

    const Driver = struct {
        ctx: *Context,
        t: *Testing,
        scene: *ShiftScene,

        pub fn move_and_settle(d: *@This(), pos: Point) !void {
            try d.t.push(.{ .motion = .{ .position = pos } });
            _ = try d.t.settle(d.ctx, d.scene);
        }
    };

    var scene: ShiftScene = .{};
    _ = try t.settle(ctx, &scene);
    var driver: Driver = .{ .ctx = ctx, .t = &t, .scene = &scene };
    const report = try audit_hover_sweep(gpa, ctx, t.frame_metrics, &driver, .{});
    try T.expect(!report.ok());
    try T.expect(report.hover_targets_swept >= 1);
    var saw_shift = false;
    for (report.slice()) |v| {
        if (v.kind == .hover_layout_shift) saw_shift = true;
    }
    try T.expect(saw_shift);
}

test "qa_fuzz: deterministic model-free suite runs all scenarios and seeded fuzz steps" {
    const gpa = T.allocator;
    const summary = try run_suite(gpa, .{
        .seed = DEFAULT_SEED,
        .fuzz_steps = 8,
        .viewports = &.{
            .{ .width = 800, .height = 600 },
            .{ .width = 1280, .height = 800 },
        },
        .scales = &.{ 1.0, 2.0 },
        .audit = .{ .max_hover_targets = 24 },
    });
    try T.expect(summary.ok());
    try T.expect(summary.states_tested > 0);
    try T.expect(summary.frames_audited > 0);
    try T.expect(summary.hover_targets_swept > 0);
}

test "qa_fuzz: sibling overlap detection rejects >1px^2 collisions and allows <=1px^2 touch" {
    const a: Rect = .{ .x = 10, .y = 10, .width = 60, .height = 24 };
    const overlapping: Rect = .{ .x = 50, .y = 10, .width = 60, .height = 24 };
    const adjacent: Rect = .{ .x = 70, .y = 10, .width = 60, .height = 24 };
    try T.expect(rect_area(rect_intersect(a, overlapping)) > 1.0);
    try T.expectEqual(@as(f32, 0), rect_area(rect_intersect(a, adjacent)));
}
