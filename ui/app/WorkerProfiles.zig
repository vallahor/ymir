//! Settings > Workers: worker limits, quit/cleanup/thinking/prewalk behavior, scoped profiles,
//! editable role route table with filterable picker, and roles-to-accounts route map.
const WorkerProfiles = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const model = @import("workers.zig");
const state_file = @import("state.zig");
const palette_file = @import("palette.zig");
const status_file = @import("status.zig");
const provider_usage = @import("ymir_client").provider_usage;

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Id = ymui.Id;
const Point = ymui.Canvas.Point;
const Rect = ymui.metrics.Rect;
const Error = ymui.context.Error || Allocator.Error;
const Index = enum(u8) { _ };

pub const PILL_CODEPOINTS_MAX = 32;
pub const PILL_BYTES_MAX = PILL_CODEPOINTS_MAX * 4 + 4;
pub const NAME_BYTES_MAX = 128;
pub const FILTER_BYTES_MAX = 64;
pub const PROVIDERS_MAX = 16;
pub const MENU_ITEMS_MAX = 512;
pub const CURVE_STEPS = 24;
pub const CURVE_POINTS = CURVE_STEPS + 1;

pub const NEAR_5H: f64 = 80.0;
pub const NEAR_WK: f64 = 85.0;
pub const NEAR_PACE: f64 = 1.2;
pub const NEAR_PACE_MIN: f64 = 50.0;

pub const LIMIT_STEPS = [_]i32{ 0, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32 };
pub const QUOTA_STEPS = [_]i32{ 0, 50, 60, 70, 80, 90, 95, 100 };
pub const CLEANUP_STEPS = [_]i32{ -1, 0, 5, 10, 30, 60, 300 };
const THINKING_VALUES = [_][]const u8{
    "adaptive", "off", "minimal", "low", "medium", "high", "xhigh",
};

const WK_ROW: f32 = 30;
const WK_ROLE_W: f32 = 92;
const WK_GAP: f32 = 6;
const WK_CARD_W: f32 = 250;
const WK_CARD_H: f32 = 30;
const WK_CARD_GAP: f32 = 8;
const WK_ACCT_W: f32 = 170;
const WK_TABLE_MIN: f32 = 560;
const LIST_ROWS_MAX: u32 = 10;
const MENU_WIDTH_MIN: f32 = 260;

pub const MenuKind = enum(u8) {
    none,
    model,
    global,
    project,
    session,
};

pub const PageOptions = struct {
    workers_max: i32 = 4,
    workers_max_session: i32 = 4,
    workers_extra: i32 = 4,
    worker_quota_confirm: i32 = 80,
    workers_cleanup_s: i32 = 10,
    quit_workers: state_file.QuitWorkers = .ask,
    prewalk: bool = false,
    project_root: []const u8 = "",
    session_id: []const u8 = "",

    pub const DEFAULT: PageOptions = .{};
};

config: model.Workers,
selected: Index = @fromBackingInt(0),
changed: bool = false,
menu: MenuKind = .none,
menu_role: model.Role = .main,
menu_fallback: bool = false,
filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
filter_len: u32 = 0,
menu_cursor: u32 = 0,
focus_filter: bool = false,
renaming: bool = false,
deleting: bool = false,
focus_name: bool = false,
name_bytes: [NAME_BYTES_MAX]u8 = undefined,
name_len: u32 = 0,
field: Id = .none,
two_lines: bool = false,

pub fn init(gpa: Allocator) WorkerProfiles {
    return .{ .config = .init(gpa) };
}

pub fn deinit(profiles: *WorkerProfiles) void {
    profiles.config.deinit();
    profiles.* = undefined;
}

/// Choose the settings table and map color for a role.
pub fn role_color(role: model.Role) ColorToken {
    return switch (role) {
        .main => .accent,
        .worker => .success,
        .scout => .warning,
        .researcher => .focus,
        .reviewer => .diff_remove,
        .planner => .diff_add,
        .oracle => .danger,
    };
}

/// Name a worker role.
pub fn role_name(role: model.Role) []const u8 {
    return switch (role) {
        .main => "Main",
        .worker => "Worker",
        .scout => "Scout",
        .researcher => "Researcher",
        .reviewer => "Reviewer",
        .planner => "Planner",
        .oracle => "Oracle",
    };
}

/// "anthropic/claude-sonnet-5-5" -> "claude-sonnet-5-5"; "" -> "Agent's default".
pub fn model_short(name: []const u8) []const u8 {
    if (name.len == 0) return "Agent's default";
    const slash = std.mem.findScalar(u8, name, '/') orelse return name;
    return name[slash + 1 ..];
}

/// Shorten a worker profile pill label at a UTF-8 codepoint boundary (max 32 codepoints).
pub fn pill_name(buf: *[PILL_BYTES_MAX]u8, name: []const u8) []const u8 {
    var count: usize = 0;
    var index: usize = 0;
    var cut_at: usize = 0;
    while (index < name.len) {
        const step = std.unicode.utf8ByteSequenceLength(name[index]) catch 1;
        const next = @min(index + step, name.len);
        if (count == PILL_CODEPOINTS_MAX - 1) cut_at = index;
        count += 1;
        index = next;
        if (count > PILL_CODEPOINTS_MAX) {
            const prefix = name[0..cut_at];
            const ellipsis = "\u{2026}";
            if (prefix.len + ellipsis.len > buf.len) return name;
            @memcpy(buf[0..prefix.len], prefix);
            @memcpy(buf[prefix.len .. prefix.len + ellipsis.len], ellipsis);
            return buf[0 .. prefix.len + ellipsis.len];
        }
    }
    return name;
}

/// Format a weekly quota confirmation percentage or "off".
pub fn quota_label(buf: *[16]u8, value: i32) []const u8 {
    if (value <= 0) return "off";
    return std.mem.print(buf, "{d} %", .{value}) catch "off";
}

/// Format a worker cleanup delay ("never", "right away", or "after N s").
pub fn cleanup_label(buf: *[24]u8, value: i32) []const u8 {
    if (value < 0) return "never";
    if (value == 0) return "right away";
    return std.mem.print(buf, "after {d} s", .{value}) catch "never";
}

/// Compute the inset bounds of a route table cell.
pub fn cell_bounds(x: f32, y: f32, w: f32, rh: f32, s: f32) Rect {
    return .{ .x = x, .y = y + 2 * s, .width = w, .height = @max(1, rh - 4 * s) };
}

/// Collect unique providers referenced by a profile's routes in first-use order.
pub fn collect_providers(profile: *const model.Profile, out: *[PROVIDERS_MAX][]const u8) usize {
    var count: usize = 0;
    for (std.enums.values(model.Role)) |role| {
        const route = profile.routes.get(role);
        count = add_provider(out, count, route.model);
        if (route.fallback.len > 0) count = add_provider(out, count, route.fallback);
    }
    return count;
}

fn add_provider(out: *[PROVIDERS_MAX][]const u8, count: usize, m: []const u8) usize {
    if (count >= PROVIDERS_MAX) return count;
    const pv = model.model_provider(m);
    for (out[0..count]) |existing| {
        if (std.mem.eql(u8, existing, pv)) return count;
    }
    out[count] = pv;
    return count + 1;
}

/// Find the left connection point of a provider card in the route map.
pub fn account_anchor(
    providers: []const []const u8,
    provider: []const u8,
    x: f32,
    y0: f32,
    step: f32,
    ch: f32,
) Point {
    for (providers, 0..) |pv, idx| {
        if (std.mem.eql(u8, pv, provider)) {
            return .{ .x = x, .y = y0 + @as(f32, @floatFromInt(idx)) * step + ch / 2 };
        }
    }
    return .{ .x = x, .y = y0 + ch / 2 };
}

/// Compute horizontal cubic S-curve points from `a` to `b` (control points halfway in X).
pub fn curve_points(a: Point, b: Point, out: *[CURVE_POINTS]Point) void {
    const mx = (a.x + b.x) / 2;
    const c1: Point = .{ .x = mx, .y = a.y };
    const c2: Point = .{ .x = mx, .y = b.y };
    out[0] = a;
    for (1..CURVE_POINTS) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(CURVE_STEPS));
        const s: f32 = 1 - t;
        const s2 = s * s;
        const t2 = t * t;
        out[i] = .{
            .x = s2 * s * a.x + 3 * s2 * t * c1.x + 3 * s * t2 * c2.x + t2 * t * b.x,
            .y = s2 * s * a.y + 3 * s2 * t * c1.y + 3 * s * t2 * c2.y + t2 * t * b.y,
        };
    }
}

pub fn provider_display_name(pv: []const u8) []const u8 {
    if (pv.len == 0) return "Agent's default";
    const Known = enum { anthropic, @"openai-codex", @"openai-chatgpt", openai, google };
    return switch (std.meta.stringToEnum(Known, pv) orelse return pv) {
        .anthropic => "Claude",
        .@"openai-codex", .@"openai-chatgpt", .openai => "ChatGPT",
        .google => "Gemini",
    };
}

pub fn draw(
    profiles: *WorkerProfiles,
    ctx: *Context,
    select_state: *controls.Select,
    options: *PageOptions,
    palette: *const palette_file.Palette,
    status: *const status_file.Status,
) Error!void {
    const config = &profiles.config;
    if (config.profiles.items.len == 0) try model.defaults(config);
    std.debug.assert(config.profiles.items.len <= model.PROFILES_MAX);
    const max_idx: u8 = @intCast(config.profiles.items.len - 1);
    if (@backingInt(profiles.selected) > max_idx) profiles.selected = @fromBackingInt(max_idx);
    profiles.field = .none;

    try profiles.draw_profiles_section(ctx, options, palette, status);
    try profiles.draw_limits_section(ctx, select_state, options);
}

fn draw_profiles_section(
    profiles: *WorkerProfiles,
    ctx: *Context,
    options: *const PageOptions,
    palette: *const palette_file.Palette,
    status: *const status_file.Status,
) Error!void {
    const narrow = ctx.metrics.size.width < 640 * ctx.metrics.line / 20;
    try controls.section_header(ctx, @src(), "Worker profiles", .{});
    _ = try ymui.label(ctx, @src(), "Which models the agents a session starts use, by role. " ++
        "ymir fills them into delegate calls that name no model. " ++
        "A new or empty session also starts with the Main model.", .{
        .role = .small,
        .color = .muted,
    });

    try profiles.pills(ctx, narrow);
    try profiles.profile_actions(ctx);
    if (profiles.renaming) try profiles.rename_row(ctx);

    try profiles.scope_rows(ctx, options);
    try profiles.route_table(ctx, palette, status);

    const table_note = "Yellow: the agent doesn't list this model (not logged in?), " ++
        "so its own choice runs. Main has no fallback: a session never changes model on its own.";
    _ = try ymui.label(ctx, @src(), table_note, .{
        .role = .small,
        .color = .faint_text,
    });

    try profiles.auto_fallback_row(ctx);
    try profiles.draw_route_map(ctx, status);
}

fn pills(profiles: *WorkerProfiles, ctx: *Context, narrow: bool) Error!void {
    const items = profiles.config.profiles.items;
    _ = try ymui.box_begin(ctx, @src(), .{
        .direction = if (narrow or items.len > 4) .column else .row,
        .width = .grow,
        .gap = .xs,
        .padding_top = .sm,
        .padding_bottom = .xs,
    });
    defer ymui.box_end(ctx);
    for (items, 0..) |profile, at| {
        const index: Index = @fromBackingInt(@as(u8, @intCast(at)));
        var tag_buf: [32]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "worker_profile_{d}", .{at}) catch unreachable;
        var label_buf: [PILL_BYTES_MAX]u8 = undefined;
        const label = pill_name(&label_buf, profile.name);
        if (try controls.text_button(ctx, @src(), label, .{
            .key = .{ .number = at },
            .tag = tag,
            .kind = .profile,
            .size = if (narrow) .medium else .default,
            .on = profiles.selected == index,
        })) {
            profiles.selected = index;
            profiles.renaming = false;
            profiles.deleting = false;
            profiles.menu = .none;
            ctx.refresh(@src());
        }
    }
}

fn profile_actions(profiles: *WorkerProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    if (profiles.deleting) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| if (key.code == .escape) {
                    profiles.deleting = false;
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                },
                else => {},
            }
        }
    }
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .xs,
        .padding_bottom = .sm,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    if (try controls.text_button(ctx, @src(), "Duplicate", .{
        .tag = "worker_profile_duplicate",
        .style = .filled,
        .disabled = config.profiles.items.len == model.PROFILES_MAX,
    })) {
        const next = try model.profile_copy(config, selected);
        profiles.selected = @fromBackingInt(@as(u8, @intCast(next)));
        profiles.deleting = false;
        profiles.renaming = false;
        profiles.changed = true;
        ctx.refresh(@src());
    }
    if (try controls.text_button(ctx, @src(), "Rename", .{
        .tag = "worker_profile_rename",
        .style = .filled,
    })) {
        profiles.renaming = !profiles.renaming;
        profiles.deleting = false;
        if (profiles.renaming) {
            const current = config.profiles.items[selected].name;
            const copy_len = @min(current.len, NAME_BYTES_MAX);
            @memcpy(profiles.name_bytes[0..copy_len], current[0..copy_len]);
            profiles.name_len = @intCast(copy_len);
            profiles.focus_name = true;
        }
        ctx.refresh(@src());
    }
    if (config.profiles.items.len > 1) {
        var pill_buf: [PILL_BYTES_MAX]u8 = undefined;
        var ask_buf: [PILL_BYTES_MAX + 32]u8 = undefined;
        const del_label: []const u8 = if (profiles.deleting)
            std.mem.print(
                &ask_buf,
                "Delete \u{201c}{s}\u{201d}? Click again",
                .{pill_name(&pill_buf, config.profiles.items[selected].name)},
            ) catch "Delete"
        else
            "Delete";
        if (try controls.text_button(ctx, @src(), del_label, .{
            .tag = "worker_profile_delete",
            .style = .filled,
        })) {
            if (profiles.deleting) {
                if (model.profile_delete(config, selected)) {
                    const next: u8 = if (selected > 0) selected - 1 else 0;
                    profiles.selected = @fromBackingInt(next);
                    profiles.changed = true;
                }
                profiles.deleting = false;
                profiles.renaming = false;
            } else {
                profiles.deleting = true;
            }
            ctx.refresh(@src());
        }
    }
}

fn rename_row(profiles: *WorkerProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| if (key.code == .escape) {
                profiles.renaming = false;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                return;
            },
            else => {},
        }
    }
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Name",
        .control_width = controls.px(ctx, 240, 24),
    });
    defer controls.settings_row_end(ctx);
    var buffer: ymui.text_input.TextBuffer = .{
        .bytes = &profiles.name_bytes,
        .len = profiles.name_len,
    };
    const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "worker_profile_name",
        .accessible_label = "Name",
        .enter = .submit,
        .width = .{ .fixed = controls.px(ctx, 240, 24) },
        .height = .{ .fixed = controls.px(ctx, 28, 1) },
    });
    profiles.name_len = buffer.len;
    profiles.field = input.id;
    if (profiles.focus_name) {
        ctx.focus = input.id;
        profiles.focus_name = false;
    }
    if (input.submitted) {
        if (try model.profile_rename(config, selected, buffer.text())) {
            profiles.changed = true;
        }
        profiles.renaming = false;
        ctx.refresh(@src());
    }
}

fn scope_rows(
    profiles: *WorkerProfiles,
    ctx: *Context,
    options: *const PageOptions,
) Error!void {
    const config = &profiles.config;
    const gi = model.index_of(config, config.global) orelse 0;
    try profiles.wk_field(
        ctx,
        "All projects",
        config.profiles.items[gi].name,
        .global,
        "",
        "wk_scope_global",
        options,
        null,
    );
    var proj_title_buf: [160]u8 = undefined;
    const base = if (options.project_root.len > 0)
        std.fs.path.basename(options.project_root)
    else
        "project";
    const proj_title = std.mem.print(
        &proj_title_buf,
        "This project ({s})",
        .{base},
    ) catch "This project";
    const pv = config.project.get(options.project_root) orelse "";
    try profiles.wk_field(
        ctx,
        proj_title,
        if (pv.len > 0) pv else "Same as all projects",
        .project,
        "",
        "wk_scope_project",
        options,
        null,
    );
    if (options.session_id.len > 0) {
        const sv = config.session.get(options.session_id) orelse "";
        try profiles.wk_field(
            ctx,
            "This session",
            if (sv.len > 0) sv else "Same as this project",
            .session,
            "",
            "wk_scope_session",
            options,
            null,
        );
    }
}

fn wk_field(
    profiles: *WorkerProfiles,
    ctx: *Context,
    label: []const u8,
    value: []const u8,
    menu_kind: MenuKind,
    desc: []const u8,
    tag: []const u8,
    options: *const PageOptions,
    palette: ?*const palette_file.Palette,
) Error!void {
    const width = controls.px(ctx, 200, 20);
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(menu_kind) },
        .title = label,
        .description = desc,
        .control_width = width,
    });
    defer controls.settings_row_end(ctx);
    try profiles.wk_button(
        ctx,
        value,
        menu_kind,
        .text,
        tag,
        .main,
        false,
        .{ .fixed = width },
        options,
        palette,
    );
}

fn wk_button(
    profiles: *WorkerProfiles,
    ctx: *Context,
    label: []const u8,
    menu_kind: MenuKind,
    color: ColorToken,
    tag: []const u8,
    role: model.Role,
    fb: bool,
    width: ymui.element.Sizing,
    options: *const PageOptions,
    palette: ?*const palette_file.Palette,
) Error!void {
    const key_num: u64 = (@as(u64, @backingInt(menu_kind)) << 8) |
        (@as(u64, @backingInt(role)) << 1) | @intFromBool(fb);
    const id = try ctx.make_id(@src(), .{ .number = key_num });
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    const is_open = profiles.menu == menu_kind and
        (menu_kind != .model or (profiles.menu_role == role and profiles.menu_fallback == fb));
    if (hit.fired()) {
        if (is_open) {
            profiles.menu = .none;
        } else {
            profiles.menu = menu_kind;
            profiles.menu_role = role;
            profiles.menu_fallback = fb;
            profiles.filter_len = 0;
            profiles.menu_cursor = 0;
            profiles.focus_filter = true;
            profiles.deleting = false;
        }
        ctx.refresh(@src());
    }
    const open_now = profiles.menu == menu_kind and
        (menu_kind != .model or (profiles.menu_role == role and profiles.menu_fallback == fb));
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .accessible_label = label,
        .states = hit.states(open_now, false),
        .width = width,
        .height = .{ .fixed = controls.px(ctx, WK_ROW - 4, 1) },
        .align_y = .center,
        .padding_x = .sm,
        .gap = .sm,
        .fill = if (open_now or hit.hovered) .selection else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (open_now) .border_focus else .border,
        .radius = .round,
        .clip_x = true,
        .overlay_border = true,
    });
    _ = try ymui.label(ctx, @src(), label, .{ .color = color, .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    const chevron: ymui.command.Icon = .chevron_down;
    _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
        .icon = chevron,
        .icon_size = .small,
        .color = .muted,
        .wrap = .none,
    });
    if (open_now) {
        try profiles.draw_menu(ctx, id, options, palette);
    }
    ymui.box_end(ctx);
}

fn route_table(
    profiles: *WorkerProfiles,
    ctx: *Context,
    palette: *const palette_file.Palette,
    status: *const status_file.Status,
) Error!void {
    const scale = ctx.metrics.line / 20;
    const page_w = @min(
        ctx.metrics.size.width - controls.px(ctx, 260, 20),
        controls.PAGE_WIDTH_MAX,
    );
    profiles.two_lines = page_w < WK_TABLE_MIN * scale;
    const two = profiles.two_lines;

    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    const profile = &config.profiles.items[selected];

    var near_buf: [PROVIDERS_MAX][]const u8 = undefined;
    const near = near_providers(status, config.manual, &near_buf);
    const resolved = model.resolve(profile, near);
    const opts: PageOptions = .{};

    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "wk_table",
        .width = .grow,
        .gap = .xs,
        .padding_y = .xs,
    });
    defer ymui.column_end(ctx);

    const role_w = controls.px(ctx, WK_ROLE_W, 12);
    // Header row
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .xs,
        .align_y = .center,
    });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = role_w } });
    _ = try ymui.label(ctx, @src(), "Role", .{ .role = .small, .color = .faint_text });
    ymui.box_end(ctx);
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .padding_left = .sm });
    _ = try ymui.label(ctx, @src(), "Model", .{ .role = .small, .color = .faint_text });
    ymui.box_end(ctx);
    if (!two) {
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .padding_left = .sm });
        _ = try ymui.label(ctx, @src(), "If near a limit", .{
            .role = .small,
            .color = .faint_text,
        });
        ymui.box_end(ctx);
    }
    ymui.row_end(ctx);

    for (std.enums.values(model.Role)) |role| {
        const route = profile.routes.get(role);
        const res = resolved.get(role);
        const dot_size = controls.px(ctx, 7, 1);

        _ = try ymui.column_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(role) },
            .width = .grow,
            .gap = .xs,
        });
        // Primary line
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
        });
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .{ .fixed = role_w },
            .gap = .xs,
            .align_y = .center,
        });
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .{ .fixed = dot_size },
            .height = .{ .fixed = dot_size },
            .fill = role_color(role),
            .radius = .pill,
        });
        ymui.box_end(ctx);
        _ = try ymui.label(ctx, @src(), role_name(role), .{ .wrap = .none });
        ymui.row_end(ctx);

        const mc: ColorToken = if (res.fell)
            .muted
        else if (!model_known(palette, route.model))
            .warning
        else
            .text;
        var model_tag_buf: [32]u8 = undefined;
        const model_tag = std.mem.print(
            &model_tag_buf,
            "wk_model_{s}",
            .{@tagName(role)},
        ) catch unreachable;
        try profiles.wk_button(
            ctx,
            model_short(route.model),
            .model,
            mc,
            model_tag,
            role,
            false,
            .grow,
            &opts,
            palette,
        );

        if (!two) {
            try profiles.draw_fallback_cell(ctx, role, route.fallback, res.fell, palette, &opts);
        }
        ymui.row_end(ctx);

        if (two) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .gap = .xs,
                .align_y = .center,
            });
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .{ .fixed = role_w },
                .padding_left = .md,
            });
            _ = try ymui.label(ctx, @src(), "If near a limit", .{
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            ymui.box_end(ctx);
            try profiles.draw_fallback_cell(ctx, role, route.fallback, res.fell, palette, &opts);
            ymui.row_end(ctx);
        }
        ymui.column_end(ctx);
    }
}

fn draw_fallback_cell(
    profiles: *WorkerProfiles,
    ctx: *Context,
    role: model.Role,
    fallback: []const u8,
    fell: bool,
    palette: *const palette_file.Palette,
    opts: *const PageOptions,
) Error!void {
    if (role == .main) {
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .grow,
            .padding_left = .sm,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), "The session's model: never switched", .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        return;
    }
    const fc: ColorToken = if (fell)
        .warning
    else if (fallback.len == 0)
        .faint_text
    else if (!model_known(palette, fallback))
        .warning
    else
        .text;
    const text = if (fallback.len == 0) "None" else model_short(fallback);
    var fb_tag_buf: [32]u8 = undefined;
    const fb_tag = std.mem.print(&fb_tag_buf, "wk_fb_{s}", .{@tagName(role)}) catch unreachable;
    try profiles.wk_button(ctx, text, .model, fc, fb_tag, role, true, .grow, opts, palette);
}

fn menu_src() std.lang.SourceLocation {
    return @src();
}

/// Filterable overlay list for scope profiles and role models/fallbacks.
fn draw_menu(
    profiles: *WorkerProfiles,
    ctx: *Context,
    field_id: Id,
    options: *const PageOptions,
    palette: ?*const palette_file.Palette,
) Error!void {
    const config = &profiles.config;
    if (profiles.menu == .none or config.profiles.items.len == 0) return;

    var labels: [MENU_ITEMS_MAX][]const u8 = undefined;
    var values: [MENU_ITEMS_MAX][]const u8 = undefined;
    var total: u32 = 0;

    const selected = @backingInt(profiles.selected);
    const profile = &config.profiles.items[selected];
    const current_route = profile.routes.get(profiles.menu_role);
    var cur_val: []const u8 = "";

    switch (profiles.menu) {
        .none => return,
        .model => {
            cur_val = if (profiles.menu_fallback) current_route.fallback else current_route.model;
            labels[0] = if (profiles.menu_fallback) "None" else "Agent's default";
            values[0] = "";
            total = 1;
            var found_cur = cur_val.len == 0;
            if (palette) |pal| {
                for (pal.entries.items) |entry| {
                    if (entry.kind != .model or total >= MENU_ITEMS_MAX - 1) continue;
                    const full = pal.text(entry.name);
                    if (std.mem.eql(u8, full, cur_val)) found_cur = true;
                    labels[total] = full;
                    values[total] = full;
                    total += 1;
                }
            }
            if (!found_cur and total < MENU_ITEMS_MAX) {
                labels[total] = cur_val;
                values[total] = cur_val;
                total += 1;
            }
        },
        .global => {
            const gi = model.index_of(config, config.global) orelse 0;
            cur_val = config.profiles.items[gi].name;
            for (config.profiles.items) |pr| {
                if (total >= MENU_ITEMS_MAX) break;
                labels[total] = pr.name;
                values[total] = pr.name;
                total += 1;
            }
        },
        .project => {
            cur_val = config.project.get(options.project_root) orelse "";
            labels[0] = "Same as all projects";
            values[0] = "";
            total = 1;
            for (config.profiles.items) |pr| {
                if (total >= MENU_ITEMS_MAX) break;
                labels[total] = pr.name;
                values[total] = pr.name;
                total += 1;
            }
        },
        .session => {
            cur_val = config.session.get(options.session_id) orelse "";
            labels[0] = "Same as this project";
            values[0] = "";
            total = 1;
            for (config.profiles.items) |pr| {
                if (total >= MENU_ITEMS_MAX) break;
                labels[total] = pr.name;
                values[total] = pr.name;
                total += 1;
            }
        },
    }

    const filter = std.mem.trim(u8, profiles.filter_bytes[0..profiles.filter_len], " \t");
    var matches: [MENU_ITEMS_MAX]u16 = undefined;
    var match_count: u32 = 0;
    for (0..total) |idx| {
        if (filter.len > 0 and !contains_ci(labels[idx], filter)) continue;
        matches[match_count] = @intCast(idx);
        match_count += 1;
    }
    if (match_count > 0) {
        profiles.menu_cursor = @min(profiles.menu_cursor, match_count - 1);
    } else {
        profiles.menu_cursor = 0;
    }

    const card_id = ymui.id.make(field_id, menu_src(), .none);
    var picked: ?u16 = null;
    for (ctx.frame_events()) |*event| {
        if (event.handled or profiles.menu == .none) continue;
        switch (event.data) {
            .key => |key| {
                if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                switch (key.code) {
                    .escape => {
                        profiles.menu = .none;
                        ctx.focus = field_id;
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .up => if (match_count > 0) {
                        profiles.menu_cursor -|= 1;
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .down => if (match_count > 0) {
                        profiles.menu_cursor = @min(match_count - 1, profiles.menu_cursor + 1);
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    .enter => if (match_count > 0) {
                        picked = matches[profiles.menu_cursor];
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    },
                    else => {},
                }
            },
            .mouse => |mouse| {
                if (mouse.button != .left or mouse.action != .press) continue;
                const inside_card = if (ctx.box_of(card_id)) |box|
                    box.contains(mouse.position)
                else
                    false;
                const inside_field = if (ctx.box_of(field_id)) |box|
                    box.contains(mouse.position)
                else
                    false;
                if (!inside_card and !inside_field) {
                    profiles.menu = .none;
                    ctx.refresh(@src());
                }
            },
            else => {},
        }
    }
    if (profiles.menu == .none) return;

    const width = controls.px(ctx, MENU_WIDTH_MIN, 26);
    const opened = try ymui.layer_begin(ctx, menu_src(), .{
        .placement = .below,
        .card = .{
            .tag = "wk_menu",
            .direction = .column,
            .padding = .xs,
            .gap = .xs,
            .width = .{ .fixed = width },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
        },
    });
    std.debug.assert(opened == card_id);
    defer ymui.layer_end(ctx);

    var buffer: ymui.text_input.TextBuffer = .{
        .bytes = &profiles.filter_bytes,
        .len = profiles.filter_len,
    };
    const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "wk_menu_filter",
        .accessible_label = "Filter",
        .placeholder = "Filter",
        .enter = .submit,
        .height = .{ .fixed = controls.px(ctx, 26, 1) },
    });
    profiles.field = input.id;
    if (profiles.focus_filter) {
        ctx.focus = input.id;
        profiles.focus_filter = false;
    }
    if (input.changed) {
        profiles.filter_len = buffer.len;
        profiles.menu_cursor = 0;
        ctx.refresh(@src());
    }
    if (input.submitted and match_count > 0) {
        picked = matches[profiles.menu_cursor];
    }

    const row_h = controls.px(ctx, 26, 1);
    const shown_rows: u16 = @intCast(@max(1, @min(match_count, LIST_ROWS_MAX)));
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), match_count, .{
        .rows = shown_rows,
        .row_height = row_h,
        .reveal = profiles.menu_cursor,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |idx| {
        const at: u32 = @intCast(idx);
        const item = matches[at];
        const text = labels[item];
        const is_current = std.mem.eql(u8, values[item], cur_val);
        const row_id = try ctx.make_id(@src(), .{ .number = item });
        const row_hit = try ymui.element.interact(ctx, @src(), row_id, .{ .tab = null });
        if (row_hit.clicked) picked = item;
        const lit = profiles.menu_cursor == at;
        try ymui.element.box_open(ctx, row_id, .{
            .tag = if (lit) "wk_menu_lit" else "wk_menu_item",
            .semantic = .list_item,
            .accessible_label = text,
            .width = .grow,
            .height = .{ .fixed = row_h },
            .align_y = .center,
            .padding_x = .sm,
            .radius = .inner,
            .clip_x = true,
            .fill = if (lit) .selection else if (row_hit.hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), text, .{
            .color = if (is_current or lit) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }

    if (picked) |item| {
        const chosen = values[item];
        switch (profiles.menu) {
            .none => {},
            .model => {
                const owned = if (chosen.len > 0)
                    try config.arena.allocator().dupe(u8, chosen)
                else
                    "";
                var r = profile.routes.get(profiles.menu_role);
                if (profiles.menu_fallback) {
                    r.fallback = owned;
                } else {
                    r.model = owned;
                }
                profile.routes.set(profiles.menu_role, r);
            },
            .global => try model.set_scope(config, .global, "", chosen),
            .project => try model.set_scope(config, .project, options.project_root, chosen),
            .session => try model.set_scope(config, .session, options.session_id, chosen),
        }
        profiles.changed = true;
        profiles.menu = .none;
        ctx.focus = field_id;
        ctx.refresh(@src());
    }
}

fn auto_fallback_row(profiles: *WorkerProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    var note_buf: [256]u8 = undefined;
    const note = std.mem.print(
        &note_buf,
        "When an account passes {d}% of its 5-hour limit, {d}% of its weekly one, " ++
            "or spends the week {d:.1}\u{00d7} faster than it refills, new workers of that " ++
            "account use their fallback until it resets. Running ones are not touched.",
        .{ @as(u32, @intFromFloat(NEAR_5H)), @as(u32, @intFromFloat(NEAR_WK)), NEAR_PACE },
    ) catch "";
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Fall back near a limit",
        .description = note,
        .dirty = config.manual,
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        config.manual = false;
        profiles.changed = true;
        ctx.refresh(@src());
    }
    var auto = !config.manual;
    if (try ymui.toggle(ctx, @src(), "", &auto, .{ .tag = "wk_auto" })) {
        config.manual = !auto;
        profiles.changed = true;
        ctx.refresh(@src());
    }
}

fn draw_route_map(
    profiles: *WorkerProfiles,
    ctx: *Context,
    status: *const status_file.Status,
) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    const profile = &config.profiles.items[selected];

    const scale = ctx.metrics.line / 20;
    const role_count = std.enums.values(model.Role).len;
    const map_h = (@as(f32, @floatFromInt(role_count)) * (WK_CARD_H + WK_CARD_GAP) + 28) * scale;

    const canvas = ymui.Canvas.canvas_begin(ctx, @src(), .{
        .tag = "wk_map",
        .label = "Worker route map",
        .width = .grow,
        .height = .{ .fixed = map_h },
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry => return,
        else => |e| return e,
    };
    defer ymui.Canvas.canvas_end(ctx);

    const box = canvas.rect() orelse return;
    if (box.width < 120 or box.height < 60) return;

    var prov_buf: [PROVIDERS_MAX][]const u8 = undefined;
    const prov_count = collect_providers(profile, &prov_buf);
    const provs = prov_buf[0..prov_count];

    var near_buf: [PROVIDERS_MAX][]const u8 = undefined;
    const near = near_providers(status, config.manual, &near_buf);
    const resolved = model.resolve(profile, near);

    const top = 20 * scale;
    const aw = @min(WK_ACCT_W * scale, box.width * 0.38);
    const cw = @max(80 * scale, @min(WK_CARD_W * scale, box.width - aw - 48 * scale));
    const ax = box.width - aw;
    const ch = WK_CARD_H * scale;
    const step = (WK_CARD_H + WK_CARD_GAP) * scale;
    const rows_f: f32 = @floatFromInt(role_count);
    const provs_f: f32 = @floatFromInt(prov_count);
    const acct_y0 = top + @max(0, (rows_f * step - provs_f * step) / 2);

    paint_map(canvas, profile, resolved, provs, near, status, .{
        .scale = scale,
        .top = top,
        .aw = aw,
        .cw = cw,
        .ax = ax,
        .ch = ch,
        .step = step,
        .acct_y0 = acct_y0,
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry => return,
        else => |e| return e,
    };
}

const MapLayout = struct {
    scale: f32,
    top: f32,
    aw: f32,
    cw: f32,
    ax: f32,
    ch: f32,
    step: f32,
    acct_y0: f32,
};

fn paint_map(
    canvas: ymui.Canvas,
    profile: *const model.Profile,
    resolved: model.Resolution,
    provs: []const []const u8,
    near: []const []const u8,
    status: *const status_file.Status,
    m: MapLayout,
) ymui.Canvas.Error!void {
    try canvas.text(.{ .x = 0, .y = 0 }, "Roles", .{
        .role = .small,
        .color = .faint_text,
    });
    try canvas.text(.{ .x = m.ax, .y = 0 }, "Accounts", .{
        .role = .small,
        .color = .faint_text,
    });

    const dash: ymui.Canvas.Dash = .{ .on = 4 * m.scale, .off = 4 * m.scale };
    var pts: [CURVE_POINTS]Point = undefined;
    for (std.enums.values(model.Role)) |role| {
        const route = profile.routes.get(role);
        const on = resolved.get(role);
        const y = m.top + @as(f32, @floatFromInt(@backingInt(role))) * m.step + m.ch / 2;
        const from: Point = .{ .x = m.cw, .y = y };
        const col = role_color(role);
        const to = account_anchor(
            provs,
            model.model_provider(on.model),
            m.ax,
            m.acct_y0,
            m.step,
            m.ch,
        );
        curve_points(from, to, &pts);
        try canvas.polyline(&pts, .{ .color = col, .width = 1.5 * m.scale });
        if (route.fallback.len > 0 and !on.fell) {
            const fb = account_anchor(
                provs,
                model.model_provider(route.fallback),
                m.ax,
                m.acct_y0,
                m.step,
                m.ch,
            );
            curve_points(from, fb, &pts);
            try canvas.polyline(&pts, .{ .color = col, .width = m.scale, .dash = dash });
        } else if (on.fell) {
            const was = account_anchor(
                provs,
                model.model_provider(route.model),
                m.ax,
                m.acct_y0,
                m.step,
                m.ch,
            );
            curve_points(from, was, &pts);
            try canvas.polyline(&pts, .{ .color = .faint_text, .width = m.scale, .dash = dash });
        }
    }

    // Role cards
    for (std.enums.values(model.Role)) |role| {
        const on = resolved.get(role);
        const ry = m.top + @as(f32, @floatFromInt(@backingInt(role))) * m.step;
        const col = role_color(role);
        try canvas.draw_rect(.{ .x = 0, .y = ry, .width = m.cw, .height = m.ch }, .{
            .fill = .surface,
            .stroke = .border,
            .stroke_width = @max(1, @floor(m.scale)),
            .radius = 7 * m.scale,
        });
        try canvas.text(.{ .x = 10 * m.scale, .y = ry + m.ch / 2 }, role_name(role), .{
            .role = .small,
            .color = col,
            .baseline = .middle,
        });
        const txt_color: ColorToken = if (on.fell)
            .warning
        else if (on.model.len > 0)
            .text
        else
            .muted;
        try canvas.text(.{ .x = m.cw - 10 * m.scale, .y = ry + m.ch / 2 }, model_short(on.model), .{
            .role = .small,
            .color = txt_color,
            .anchor = .end,
            .baseline = .middle,
        });
        try canvas.circle(.{ .x = m.cw, .y = ry + m.ch / 2 }, 2.5 * m.scale, .{ .fill = col });
    }

    // Account cards
    for (provs, 0..) |pv, idx| {
        const ay = m.acct_y0 + @as(f32, @floatFromInt(idx)) * m.step;
        const hot = slice_contains(near, pv);
        try canvas.draw_rect(.{ .x = m.ax, .y = ay, .width = m.aw, .height = m.ch }, .{
            .fill = .surface,
            .stroke = if (hot) .warning else .border,
            .stroke_width = @max(1, @floor(m.scale)),
            .radius = 7 * m.scale,
        });
        try canvas.text(
            .{ .x = m.ax + 10 * m.scale, .y = ay + m.ch / 2 },
            provider_display_name(pv),
            .{ .role = .small, .color = .text, .baseline = .middle },
        );
        var pct_buf: [24]u8 = undefined;
        if (provider_peak_label(status, pv, &pct_buf)) |pct| {
            try canvas.text(.{ .x = m.ax + m.aw - 10 * m.scale, .y = ay + m.ch / 2 }, pct, .{
                .role = .small,
                .color = if (hot) .warning else .muted,
                .anchor = .end,
                .baseline = .middle,
            });
        }
        try canvas.circle(.{ .x = m.ax, .y = ay + m.ch / 2 }, 2.5 * m.scale, .{ .fill = .muted });
    }
}

fn draw_limits_section(
    profiles: *WorkerProfiles,
    ctx: *Context,
    select_state: *controls.Select,
    options: *PageOptions,
) Error!void {
    try controls.section_header(ctx, @src(), "Worker limits", .{});
    const def = PageOptions.DEFAULT;

    try limit_row(
        ctx,
        select_state,
        "wk_max",
        "Workers at once",
        "Across every session and project; the others wait queued. " ++
            "An agent may ask you for more until its task ends.",
        &options.workers_max,
        def.workers_max,
        1,
    );
    try limit_row(
        ctx,
        select_state,
        "wk_max_session",
        "Workers at once per session",
        "In one session's tree (its workers and theirs). A run starts only when both " ++
            "limits have room. An agent may lower it for its task, or ask you for more.",
        &options.workers_max_session,
        def.workers_max_session,
        1,
    );
    try limit_row(
        ctx,
        select_state,
        "wk_max_extra",
        "Extra slots for priority work",
        "Workers started with priority 1 or more may run this many over both limits; " ++
            "they also start first.",
        &options.workers_extra,
        def.workers_extra,
        0,
    );
    try quota_row(ctx, select_state, &options.worker_quota_confirm, def.worker_quota_confirm);
    try cleanup_row(ctx, select_state, &options.workers_cleanup_s, def.workers_cleanup_s);
    try quit_row(ctx, select_state, &options.quit_workers, def.quit_workers);
    try profiles.thinking_workers_row(ctx, select_state);
    try prewalk_row(ctx, &options.prewalk, def.prewalk);
}

fn limit_row(
    ctx: *Context,
    select_state: *controls.Select,
    tag: []const u8,
    title: []const u8,
    note: []const u8,
    value: *i32,
    def: i32,
    least: i32,
) Error!void {
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .key = .{ .text = tag },
        .title = title,
        .description = note,
        .dirty = value.* != def,
        .control_width = controls.px(ctx, 120, 14),
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    var vals: [LIMIT_STEPS.len + 1]i32 = undefined;
    var count: usize = 0;
    for (LIMIT_STEPS) |step| {
        if (step < least) continue;
        if (value.* < step and (count == 0 or vals[count - 1] < value.*)) {
            vals[count] = value.*;
            count += 1;
        }
        vals[count] = step;
        count += 1;
    }
    if (value.* > LIMIT_STEPS[LIMIT_STEPS.len - 1]) {
        vals[count] = value.*;
        count += 1;
    }
    var text_buf: [(LIMIT_STEPS.len + 1) * 24]u8 = undefined;
    var labels: [LIMIT_STEPS.len + 1][]const u8 = undefined;
    var current: ?u32 = null;
    for (vals[0..count], 0..) |x, idx| {
        const slot = text_buf[idx * 24 ..][0..24];
        labels[idx] = if (x == def)
            std.mem.print(slot, "{d} (default)", .{x}) catch ""
        else
            std.mem.print(slot, "{d}", .{x}) catch "";
        if (x == value.*) current = @intCast(idx);
    }
    var shown_buf: [16]u8 = undefined;
    const shown = std.mem.print(&shown_buf, "{d}", .{value.*}) catch "";
    if (try controls.select(ctx, @src(), select_state, labels[0..count], current, .{
        .key = .{ .text = tag },
        .tag = tag,
        .width = 120,
        .text = shown,
    })) |picked| {
        value.* = vals[picked];
        ctx.refresh(@src());
    }
}

fn quota_row(
    ctx: *Context,
    select_state: *controls.Select,
    value: *i32,
    def: i32,
) Error!void {
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Weekly quota confirm",
        .description = "A new worker start asks you first when its model's plan has used " ++
            "this much of its weekly quota. Off: never asks.",
        .dirty = value.* != def,
        .control_width = controls.px(ctx, 120, 14),
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    var vals: [QUOTA_STEPS.len + 1]i32 = undefined;
    var count: usize = 0;
    for (QUOTA_STEPS) |step| {
        if (value.* < step and (count == 0 or vals[count - 1] < value.*)) {
            vals[count] = value.*;
            count += 1;
        }
        vals[count] = step;
        count += 1;
    }
    if (value.* > QUOTA_STEPS[QUOTA_STEPS.len - 1]) {
        vals[count] = value.*;
        count += 1;
    }
    var text_buf: [(QUOTA_STEPS.len + 1) * 32]u8 = undefined;
    var labels: [QUOTA_STEPS.len + 1][]const u8 = undefined;
    var current: ?u32 = null;
    for (vals[0..count], 0..) |x, idx| {
        var name_buf: [16]u8 = undefined;
        const base = quota_label(&name_buf, x);
        const slot = text_buf[idx * 32 ..][0..32];
        labels[idx] = if (x == def)
            std.mem.print(slot, "{s} (default)", .{base}) catch base
        else
            std.mem.print(slot, "{s}", .{base}) catch base;
        if (x == value.*) current = @intCast(idx);
    }
    var shown_buf: [16]u8 = undefined;
    if (try controls.select(ctx, @src(), select_state, labels[0..count], current, .{
        .tag = "wk_quota",
        .width = 120,
        .text = quota_label(&shown_buf, value.*),
    })) |picked| {
        value.* = vals[picked];
        ctx.refresh(@src());
    }
}

fn cleanup_row(
    ctx: *Context,
    select_state: *controls.Select,
    value: *i32,
    def: i32,
) Error!void {
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Clean up finished workers",
        .description = "Finished and failed workers leave the sidebar and their tabs close " ++
            "this long after each one ends (others may still work) The one on screen stays " ++
            "until you leave it.",
        .dirty = value.* != def,
        .control_width = controls.px(ctx, 180, 18),
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    var text_buf: [CLEANUP_STEPS.len * 24]u8 = undefined;
    var labels: [CLEANUP_STEPS.len][]const u8 = undefined;
    var current: ?u32 = null;
    for (CLEANUP_STEPS, 0..) |step, idx| {
        var name_buf: [24]u8 = undefined;
        const base = cleanup_label(&name_buf, step);
        const slot = text_buf[idx * 24 ..][0..24];
        labels[idx] = std.mem.print(slot, "{s}", .{base}) catch base;
        if (step == value.*) current = @intCast(idx);
    }
    var shown_buf: [24]u8 = undefined;
    if (try controls.select(ctx, @src(), select_state, &labels, current, .{
        .tag = "wk_cleanup",
        .width = 180,
        .text = cleanup_label(&shown_buf, value.*),
    })) |picked| {
        value.* = CLEANUP_STEPS[picked];
        ctx.refresh(@src());
    }
}

fn quit_row(
    ctx: *Context,
    select_state: *controls.Select,
    value: *state_file.QuitWorkers,
    def: state_file.QuitWorkers,
) Error!void {
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "On quit",
        .description = "What quitting Ymir does with the workers of its sessions that still " ++
            "run: ask, stop and save them (Resume later), or keep them running in the background",
        .dirty = value.* != def,
        .control_width = controls.px(ctx, 180, 18),
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    const items = [_][]const u8{ "Ask", "Stop workers", "Keep running" };
    const current: u32 = switch (value.*) {
        .ask => 0,
        .stop => 1,
        .keep => 2,
    };
    if (try controls.select(ctx, @src(), select_state, &items, current, .{
        .tag = "wk_quit",
        .width = 180,
        .text = items[current],
    })) |picked| {
        value.* = switch (picked) {
            0 => .ask,
            1 => .stop,
            else => .keep,
        };
        ctx.refresh(@src());
    }
}

fn thinking_workers_row(
    profiles: *WorkerProfiles,
    ctx: *Context,
    select_state: *controls.Select,
) Error!void {
    const config = &profiles.config;
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Workers' thinking",
        .description = "The workers' value, over the project's and General's. " ++
            "A worker start's effort wins over it.",
        .dirty = config.thinking.len > 0,
        .control_width = controls.px(ctx, 240, 22),
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        config.thinking = "";
        profiles.changed = true;
        ctx.refresh(@src());
    }
    var labels: [THINKING_VALUES.len + 2][]const u8 = undefined;
    var vals: [THINKING_VALUES.len + 2][]const u8 = undefined;
    labels[0] = "Inherit (adaptive from Default)";
    vals[0] = "";
    var count: usize = 1;
    var current: ?u32 = if (config.thinking.len == 0) 0 else null;
    for (THINKING_VALUES) |val| {
        if (std.mem.eql(u8, config.thinking, val)) current = @intCast(count);
        labels[count] = val;
        vals[count] = val;
        count += 1;
    }
    if (current == null and config.thinking.len > 0) {
        current = @intCast(count);
        labels[count] = config.thinking;
        vals[count] = config.thinking;
        count += 1;
    }
    const shown = if (current) |at| labels[at] else labels[0];
    if (try controls.select(ctx, @src(), select_state, labels[0..count], current, .{
        .tag = "thinking_workers",
        .width = 240,
        .text = shown,
    })) |picked| {
        const chosen = vals[picked];
        config.thinking = if (chosen.len > 0)
            try config.arena.allocator().dupe(u8, chosen)
        else
            "";
        profiles.changed = true;
        ctx.refresh(@src());
    }
}

fn prewalk_row(ctx: *Context, value: *bool, def: bool) Error!void {
    const row = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Plan on Main, edit on Worker",
        .description = "A new session reads and plans on Main's model; at its first edit it " ++
            "goes on with the Worker role's model of Settings \u{2192} Workers (cheaper, faster). " ++
            "Applies to sessions started from now on",
        .dirty = value.* != def,
    });
    defer controls.settings_row_end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    if (try ymui.toggle(ctx, @src(), "", value, .{ .tag = "wk_prewalk" })) {
        ctx.refresh(@src());
    }
}

fn model_known(palette: *const palette_file.Palette, name: []const u8) bool {
    if (name.len == 0) return true;
    var any_model = false;
    for (palette.entries.items) |entry| {
        if (entry.kind != .model) continue;
        any_model = true;
        if (std.mem.eql(u8, palette.text(entry.name), name)) return true;
    }
    // Before a session supplies its model catalog, treat configured models as valid.
    return !any_model;
}

fn near_providers(
    status: *const status_file.Status,
    manual: bool,
    out: *[PROVIDERS_MAX][]const u8,
) []const []const u8 {
    if (manual) return out[0..0];
    const snap = status.usage.snapshot orelse return out[0..0];
    const pv = snap.provider.slice();
    if (pv.len == 0) return out[0..0];
    for (snap.rows()) |row| {
        switch (row.data) {
            .quota => |q| {
                const pct = q.fraction * 100.0;
                const hit = switch (row.name) {
                    .@"5h" => pct >= NEAR_5H,
                    .wk => pct >= NEAR_WK or weekly_pace_hot(q, status.usage.now_ms),
                    else => false,
                };
                if (hit) {
                    out[0] = pv;
                    return out[0..1];
                }
            },
            .balance => {},
        }
    }
    return out[0..0];
}

fn weekly_pace_hot(q: provider_usage.Quota, now_ms: i64) bool {
    const pct = q.fraction * 100.0;
    if (pct < NEAR_PACE_MIN) return false;
    const reset = q.reset orelse return false;
    const period = q.period orelse return false;
    if (period <= 0 or reset <= now_ms) return false;
    const elapsed = @as(f64, @floatFromInt(period - (reset - now_ms)));
    if (elapsed <= 0) return false;
    const elapsed_pct = (elapsed / @as(f64, @floatFromInt(period))) * 100.0;
    return elapsed_pct > 0 and (pct / elapsed_pct) >= NEAR_PACE;
}

fn provider_peak_label(
    status: *const status_file.Status,
    pv: []const u8,
    buf: *[24]u8,
) ?[]const u8 {
    const snap = status.usage.snapshot orelse return null;
    if (!std.mem.eql(u8, snap.provider.slice(), pv)) return null;
    var best_pct: f64 = -1;
    var best_label: []const u8 = "";
    for (snap.rows()) |row| {
        switch (row.data) {
            .quota => |q| {
                const pct = q.fraction * 100.0;
                if (pct > best_pct) {
                    best_pct = pct;
                    best_label = row.label.slice();
                }
            },
            .balance => {},
        }
    }
    if (best_pct < 0) return null;
    const rounded: u32 = @intFromFloat(@round(@max(0, @min(999, best_pct))));
    return std.mem.print(buf, "{s} {d}%", .{ best_label, rounded }) catch null;
}

fn slice_contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, item)) return true;
    }
    return false;
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    const limit = haystack.len - needle.len;
    while (start <= limit) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}
