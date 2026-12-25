//! Workbench v2 End-of-Turn File Change Summary Card (`.change-card`, HTML 428-468, 8284-8339).
//! Displays changed file count, total `+add -del`, clickable file chips/rows with M/A/D status
//! badge, proportional add/del minibar, and "Open in Diff ↗" action.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;
const DiffStat = @import("diff_stat.zig");

const Context = context.Context;
const Error = context.Error;
const ColorToken = command.ColorToken;
const Key = id_file.Key;
const div = elements.div;

pub const Status = enum(u8) {
    modified,
    added,
    deleted,

    pub fn code(status: Status) []const u8 {
        return switch (status) {
            .modified => "M",
            .added => "A",
            .deleted => "D",
        };
    }

    pub fn color(status: Status) ColorToken {
        return switch (status) {
            .modified => .tool,
            .added => .success,
            .deleted => .danger,
        };
    }
};

pub const FileEntry = struct {
    path: []const u8,
    status: Status = .modified,
    add: u32 = 0,
    del: u32 = 0,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "file_summary_card",
    files: []const FileEntry,
    total_add: u32 = 0,
    total_del: u32 = 0,
    expanded: bool = false,
    width: f32 = 0,
};

pub const Action = union(enum) {
    none,
    toggle,
    open_diff,
    open_file: u32,
};

fn split_path(path: []const u8) struct { dir: []const u8, file: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        return .{ .dir = path[0..slash], .file = path[slash + 1 ..] };
    }
    return .{ .dir = "", .file = path };
}

/// Fixed height of the FileSummaryCard header bar (`HTML 428-445`).
pub fn header_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.sm) * 2));
}

/// Fixed height of one expanded file row (`HTML 446-468`).
pub fn row_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

/// Exact rendered height for zero-drift timeline virtualization.
pub fn measure_height(ctx: *const Context, file_count: u32, expanded: bool) f32 {
    if (file_count == 0) return 0;
    const hdr = header_height(ctx);
    if (!expanded) return hdr;
    return hdr + @as(f32, @floatFromInt(file_count)) * row_height(ctx);
}

/// Renders one Workbench v2 FileSummaryCard (`HTML 428-468, 8284-8339`) and returns any click.
pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    options: Options,
) Error!Action {
    if (options.files.len == 0) return .none;
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pixels = ctx.metrics.unit == .pixel;

    var total_add: u64 = options.total_add;
    var total_del: u64 = options.total_del;
    if (total_add == 0 and total_del == 0) {
        for (options.files) |f| {
            total_add += f.add;
            total_del += f.del;
        }
    }

    const card_id = try ctx.make_id(src, options.key);
    const open = elements.open(ctx);
    var outer = div().with_id(card_id).tag(options.tag).flex_col()
        .w(if (options.width > 0) .{ .fixed = options.width } else .grow)
        .overflow_x_hidden();
    if (pixels) {
        outer = outer.rounded(.card).bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border)
            .overlay_border();
    }
    const card_tree = try open.begin_and_close(ctx, outer);
    defer card_tree.end(ctx);

    var action: Action = .none;
    const many = options.files.len > 3;

    // Header (`.change-card-hdr`)
    {
        const hdr_open = elements.open(ctx);
        var hdr = div().at(@src()).flex_row().w(.grow)
            .h(.{ .fixed = header_height(ctx) }).items_center().gap(.sm);
        if (pixels) hdr = hdr.px(.md);
        const hdr_tree = try hdr_open.begin_and_close(ctx, hdr);
        defer hdr_tree.end(ctx);

        // Clip left cluster so right-aligned "Open in Diff ↗" stays visible.
        {
            const left_open = elements.open(ctx);
            const left_tree = try left_open.begin_and_close(
                ctx,
                div().at(@src()).flex_row().w(.grow).items_center().gap(.sm).overflow_x_hidden(),
            );
            defer left_tree.end(ctx);

            const fold_id = try ctx.make_id(@src(), options.key);
            const fold_hit = try element.interact(ctx, @src(), fold_id, .{ .tab = null });
            var title_buf: [48]u8 = undefined;
            const title = if (options.files.len == 1)
                "1 changed file"
            else
                std.mem.print(&title_buf, "{d} changed files", .{
                    options.files.len,
                }) catch unreachable;

            {
                var ltree = elements.open(ctx);
                defer ltree.close();
                try ltree.lower(ctx, div().with_id(fold_id).hit(fold_hit).tag("file_summary_toggle")
                    .semantic(.button).accessible_label(title).flex_row().items_center().gap(.sm)
                    .child(elements.text(if (options.expanded) "▾" else "▸").text_color(.muted)
                        .whitespace_nowrap())
                    .child(elements.text(title).text_role(.bold).text_color(.strong)
                        .whitespace_nowrap())
                    .child(DiffStat.new(total_add, total_del, if (pixels) 5 else 1)));
                if (fold_hit.fired()) action = .toggle;
            }

            // Compact clickable file chips when collapsed in pixel mode
            if (pixels and !options.expanded) {
                const preview_count = if (many) @as(usize, 2) else options.files.len;
                for (options.files[0..preview_count], 0..) |entry, idx| {
                    const chip_id = try ctx.make_id(@src(), .{ .number = idx });
                    const chip_hit = try element.interact(ctx, @src(), chip_id, .{ .tab = null });
                    const parts = split_path(entry.path);
                    var ctree = elements.open(ctx);
                    defer ctree.close();
                    const chip = div().with_id(chip_id).hit(chip_hit).tag("file_summary_chip")
                        .semantic(.button).accessible_label(entry.path)
                        .flex_row().items_center().gap(.xs).px(.sm)
                        .rounded(.inner).bg(.surface).fill_override(tokens.surface)
                        .border(.thin).border_color(if (chip_hit.hovered) .accent else .border)
                        .border_override(if (chip_hit.hovered) tokens.accent else tokens.border)
                        .overlay_border()
                        .child(elements.text(parts.file).text_role(.mono)
                            .text_color(if (chip_hit.hovered) .accent_text else .text)
                            .whitespace_nowrap())
                        .child(DiffStat.new(entry.add, entry.del, 3));
                    try ctree.lower(ctx, chip);
                    if (chip_hit.fired()) action = .{ .open_file = @intCast(idx) };
                }
            }

            if (many) {
                const more_id = try ctx.make_id(@src(), options.key);
                const more_hit = try element.interact(ctx, @src(), more_id, .{ .tab = null });
                var more_buf: [32]u8 = undefined;
                const more_lbl = if (options.expanded)
                    "Hide files ▴"
                else
                    std.mem.print(&more_buf, "+{d} more ▾", .{
                        options.files.len - 2,
                    }) catch "+more";
                var mtree = elements.open(ctx);
                defer mtree.close();
                var more_chip = div().with_id(more_id).hit(more_hit).tag("file_summary_more")
                    .semantic(.button).accessible_label(more_lbl).px(.sm);
                if (pixels) {
                    more_chip = more_chip.rounded(.inner).bg(.hover)
                        .fill_override(tokens.accent_soft)
                        .border(.thin).border_color(.accent)
                        .border_override(tokens.badge_accent_border)
                        .overlay_border();
                }
                more_chip = more_chip.child(elements.text(more_lbl).text_role(.mono)
                    .text_color(.strong).whitespace_nowrap());
                try mtree.lower(ctx, more_chip);
                if (more_hit.fired()) action = .toggle;
            }
        }

        // "Open in Diff ↗" button
        const diff_id = try ctx.make_id(@src(), options.key);
        const diff_hit = try element.interact(ctx, @src(), diff_id, .{ .tab = null });
        {
            var dtree = elements.open(ctx);
            defer dtree.close();
            var btn = div().with_id(diff_id).hit(diff_hit).tag("open_diff")
                .semantic(.button).accessible_label("Open in Diff ↗")
                .flex_row().items_center().px(.sm);
            if (pixels) {
                btn = btn.rounded(.round)
                    .bg(.surface)
                    .fill_override(if (diff_hit.hovered)
                        tokens.btn_sec_hover_bg
                    else
                        tokens.btn_sec_bg)
                    .border(.thin).border_color(.border)
                    .border_override(if (diff_hit.hovered)
                        tokens.btn_sec_hover_border
                    else
                        tokens.btn_sec_border)
                    .overlay_border();
            }
            btn = btn.child(elements.text("Open in Diff ↗").text_role(.small)
                .text_color(if (diff_hit.hovered) .strong else .muted).whitespace_nowrap());
            try dtree.lower(ctx, btn);
            if (diff_hit.fired()) action = .open_diff;
        }
    }

    // Expanded file rows (`.change-list`)
    if (options.expanded) {
        const list_open = elements.open(ctx);
        var list = div().at(@src()).flex_col().w(.grow);
        if (pixels) {
            list = list.bg(.background).fill_override(tokens.canvas)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = false, .right = false, .bottom = false })
                .overlay_border();
        }
        const list_tree = try list_open.begin_and_close(ctx, list);
        defer list_tree.end(ctx);

        for (options.files, 0..) |entry, idx| {
            const row_id = try ctx.make_id(@src(), .{ .number = idx });
            const row_hit = try element.interact(ctx, @src(), row_id, .{ .tab = null });
            const parts = split_path(entry.path);
            const is_last = idx + 1 == options.files.len;
            const tot: u32 = @max(1, entry.add + entry.del);
            const add_w: f32 = if (pixels)
                @as(f32, @floatFromInt(entry.add)) / @as(f32, @floatFromInt(tot)) * 38.0
            else
                0;

            const row_open = elements.open(ctx);
            var row = div().with_id(row_id).hit(row_hit).tag("file_summary_row")
                .semantic(.button).accessible_label(entry.path)
                .flex_row().w(.grow).h(.{ .fixed = row_height(ctx) }).items_center().gap(.sm);
            if (pixels) {
                row = row.px(.md);
                if (row_hit.hovered) row = row.bg(.hover).fill_override(tokens.hover);
                if (!is_last) {
                    row = row.border(.thin).border_color(.border)
                        .border_override(tokens.border_soft)
                        .border_sides(.{
                            .top = false,
                            .left = false,
                            .right = false,
                            .bottom = true,
                        })
                        .overlay_border();
                }
            }
            const row_tree = try row_open.begin_and_close(ctx, row);
            defer row_tree.end(ctx);

            // Status badge M / A / D
            const st_bg = switch (entry.status) {
                .modified => tokens.badge_warn_bg,
                .added => tokens.badge_success_bg,
                .deleted => tokens.badge_danger_bg,
            };
            var rtree = elements.open(ctx);
            defer rtree.close();
            var st_box = div().at(@src()).items_center().px(.xs);
            if (pixels) st_box = st_box.rounded(.inner).bg(.hover).fill_override(st_bg);
            st_box = st_box.child(elements.text(entry.status.code()).text_role(.mono)
                .text_color(entry.status.color()).whitespace_nowrap());

            var path_row = div().at(@src()).flex_row().w(.grow).items_center().gap(.sm)
                .overflow_x_hidden()
                .child(st_box)
                .child(elements.text(parts.file).text_role(.mono).text_color(.strong)
                .whitespace_nowrap());
            if (parts.dir.len > 0) {
                path_row = path_row.child(elements.text(parts.dir).text_role(.mono)
                    .text_color(.faint_text).whitespace_nowrap());
            }
            try rtree.lower(ctx, path_row);
            try rtree.lower(ctx, DiffStat.new(entry.add, entry.del, if (pixels) 5 else 1));

            // Proportional add/del minibar (`.change-minibar`)
            if (pixels) {
                var bar = div().at(@src()).flex_row().w(.{ .fixed = 38 }).h(.{ .fixed = 4 })
                    .rounded(.pill).bg(.danger).fill_override(tokens.badge_danger_border)
                    .overflow_x_hidden();
                if (add_w > 0) {
                    bar = bar.child(div().at(@src()).w(.{ .fixed = add_w }).h(.grow)
                        .bg(.success).fill_override(tokens.success));
                }
                try rtree.lower(ctx, bar);
            }

            try rtree.lower(ctx, elements.text("Open in Diff ↗").text_role(.small)
                .text_color(if (row_hit.hovered) .accent_text else .faint_text)
                .whitespace_nowrap());

            if (row_hit.fired()) action = .{ .open_file = @intCast(idx) };
        }
    }

    return action;
}

/// Reusable proportional add/del minibar element (`.change-minibar`) for L5 turn summary rows.
pub fn minibar(ctx: *const Context, add: u32, del: u32) elements.Element {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const scale: f32 = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20.0 else 1;
    const tot: u32 = @max(1, add + del);
    const width: f32 = 38.0 * scale;
    const add_w: f32 = @as(f32, @floatFromInt(add)) / @as(f32, @floatFromInt(tot)) * width;
    var bar = div().flex_row().w(.{ .fixed = width }).h(.{ .fixed = 4.0 * scale })
        .rounded(.pill).bg(.danger).fill_override(tokens.badge_danger_border)
        .overflow_x_hidden();
    if (add_w > 0) {
        bar = bar.child(div().w(.{ .fixed = add_w }).h(.grow)
            .bg(.success).fill_override(tokens.success));
    }
    return bar;
}
