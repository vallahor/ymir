//! Settings > Subagents: subagent limits, quit/cleanup/thinking/prewalk behavior, scoped profiles,
//! editable role route table with filterable picker, and roles-to-accounts route map.
const SubagentProfiles = @This();
const std = @import("std");
const titan = @import("titan");
const controls = @import("settings_controls.zig");
const icon_picker = @import("icon_picker.zig");
const RenameField = titan.components.RenameField;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const model = @import("../../state/subagents.zig");
const state_file = @import("../../state/state.zig");
const palette_file = @import("../../layouts/overlays/palette.zig");
const status_file = @import("../../layouts/status/status.zig");
const thinking_levels = @import("../../layouts/status/thinking_levels.zig");
const provider_usage = @import("ymir_client").provider_usage;

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const ColorToken = titan.command.ColorToken;
const Id = titan.Id;
const Point = titan.Canvas.Point;
const Rect = titan.metrics.Rect;
const Error = titan.context.Error || Allocator.Error;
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

const WK_ROLE_W: f32 = 92;
const WK_GAP: f32 = 6;
const WK_CARD_W: f32 = 250;
const WK_CARD_H: f32 = 30;
const WK_CARD_GAP: f32 = 8;
const WK_ACCT_W: f32 = 170;
const WK_TABLE_MIN: f32 = 560;

pub const MenuKind = enum(u8) {
    none,
    model,
    global,
    project,
    session,
};

pub const PageOptions = struct {
    subagents_max: i32 = 4,
    subagents_max_session: i32 = 4,
    subagents_extra: i32 = 4,
    subagent_quota_confirm: i32 = 80,
    subagents_cleanup_s: i32 = 10,
    quit_subagents: state_file.QuitSubagents = .ask,
    prewalk: bool = false,
    project_root: []const u8 = "",
    session_id: []const u8 = "",
    general_thinking: []const u8 = "",
    project_thinking: ?*const thinking_levels.ProjectThinkingView = null,

    pub const DEFAULT: PageOptions = .{};
};

config: model.Subagents,
selected: Index = @fromBackingInt(0),
changed: bool = false,
filter_owner: u64 = 0,
filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
filter_len: u32 = 0,
renaming: bool = false,
/// The press that ended the rename is on the Rename button: its click does not open it again.
rename_press: bool = false,
deleting: bool = false,
name_bytes: [NAME_BYTES_MAX]u8 = undefined,
name_len: u32 = 0,
two_lines: bool = false,
profile_icons: [model.PROFILES_MAX]icon_picker.Choice = @splat(.inherit),
icon_picker_state: icon_picker.State = .{},

pub fn init(gpa: Allocator) SubagentProfiles {
    return .{ .config = .init(gpa) };
}

pub fn deinit(profiles: *SubagentProfiles) void {
    profiles.config.deinit();
    profiles.* = undefined;
}

/// Escape: end the rename or the armed Delete. False when neither is open.
pub fn escape(profiles: *SubagentProfiles) bool {
    const was_open = profiles.renaming or profiles.deleting;
    profiles.renaming = false;
    profiles.deleting = false;
    return was_open;
}

/// Choose the settings table and map color for a role.
pub fn role_color(role: model.Role) ColorToken {
    return switch (role) {
        .main => .accent,
        .subagent => .success,
        .scout => .warning,
        .researcher => .focus,
        .reviewer => .danger,
        .planner => .success,
        .oracle => .danger,
    };
}

/// Name a subagent role.
pub fn role_name(role: model.Role) []const u8 {
    return switch (role) {
        .main => "Main",
        .subagent => "Subagent",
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

/// Shorten a subagent profile pill label at a UTF-8 codepoint boundary (max 32 codepoints).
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

/// Format a subagent cleanup delay ("never", "right away", or "after N s").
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
    profiles: *SubagentProfiles,
    ctx: *Context,
    options: *PageOptions,
    palette: *const palette_file.Palette,
    status: *const status_file.Status,
) Error!void {
    const config = &profiles.config;
    if (config.profiles.items.len == 0) try model.defaults(config);
    std.debug.assert(config.profiles.items.len <= model.PROFILES_MAX);
    const max_idx: u8 = @intCast(config.profiles.items.len - 1);
    if (@backingInt(profiles.selected) > max_idx) profiles.selected = @fromBackingInt(max_idx);

    try profiles.draw_limits_section(ctx, options);
    try profiles.draw_profiles_section(ctx, options, palette, status);
}

fn draw_profiles_section(
    profiles: *SubagentProfiles,
    ctx: *Context,
    options: *const PageOptions,
    palette: *const palette_file.Palette,
    status: *const status_file.Status,
) Error!void {
    const narrow = ctx.metrics.size.width < 640 * ctx.metrics.line / 20;
    try SectionHeader.new("Subagent profiles").show(ctx, @src());
    _ = try titan.label(ctx, @src(), "Which models the agents a session starts use, by role. " ++
        "ymir fills them into delegate calls that name no model. " ++
        "A new or empty session also starts with the Main model.", .{
        .role = .small,
        .color = .muted,
    });

    try profiles.pills(ctx, narrow);
    try profiles.profile_actions(ctx);
    try profiles.draw_profile_icon_row(ctx);
    if (profiles.renaming) try profiles.rename_row(ctx);

    try profiles.scope_rows(ctx, options);
    try profiles.route_table(ctx, palette, status);

    const table_note = "Yellow: the agent doesn't list this model (not logged in?), " ++
        "so its own choice runs. Main has no fallback: a session never changes model on its own.";
    _ = try titan.label(ctx, @src(), table_note, .{
        .role = .small,
        .color = .faint_text,
    });

    try profiles.auto_fallback_row(ctx);
    try profiles.draw_route_map(ctx, status);
}
fn draw_profile_icon_row(profiles: *SubagentProfiles, ctx: *Context) Error!void {
    if (ctx.metrics.unit != .pixel) return;
    const selected = @backingInt(profiles.selected);
    if (selected >= profiles.profile_icons.len) return;
    const row = try SettingsRow.new("Profile agent icon")
        .description("Optional icon override shown for this profile in chat and workflows")
        .dirty(!profiles.profile_icons[selected].eql(.inherit))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        profiles.profile_icons[selected] = .inherit;
        profiles.icon_picker_state.open = false;
        ctx.refresh(@src());
    }
    const icon_ptr = &profiles.profile_icons[selected];
    _ = try icon_picker.draw(ctx, @src(), icon_ptr, &profiles.icon_picker_state, .{
        .tag = "subagent_profile_icon",
        .allow_inherit = true,
        .inherit_label = "Inherit role icon",
        .title = "Profile agent icon",
        .compact = true,
    });
}

fn pills(profiles: *SubagentProfiles, ctx: *Context, narrow: bool) Error!void {
    const items = profiles.config.profiles.items;
    var tree = elements.open(ctx);
    const pill_box = div().at(@src()).w(.grow).gap(.xs).pt(.sm).pb(.xs);
    const box = try tree.begin_free(ctx, if (narrow or items.len > 4)
        pill_box.flex_col()
    else
        pill_box);
    defer box.end(ctx);
    for (items, 0..) |profile, at| {
        const index: Index = @fromBackingInt(@as(u8, @intCast(at)));
        var tag_buf: [32]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "subagent_profile_{d}", .{at}) catch unreachable;
        var label_buf: [PILL_BYTES_MAX]u8 = undefined;
        const label = pill_name(&label_buf, profile.name);
        if (try titan.Button.draw(ctx, @src(), label, .{
            .key = .{ .number = at },
            .tag = tag,
            .variant = .subtle,
            .size = if (narrow) .medium else .default,
            .inset = .pill,
            .on = profiles.selected == index,
        })) {
            profiles.selected = index;
            profiles.renaming = false;
            profiles.deleting = false;
            profiles.icon_picker_state.open = false;
            ctx.refresh(@src());
        }
    }
}

fn profile_actions(profiles: *SubagentProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    var tree = elements.open(ctx);
    const row = try tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.xs).pb(.sm).items_center());
    defer row.end(ctx);
    if (try titan.Button.wide(ctx, @src(), "Duplicate", .{
        .tag = "subagent_profile_duplicate",
        .variant = .secondary,
        .disabled = config.profiles.items.len == model.PROFILES_MAX,
    })) {
        const next = try model.profile_copy(config, selected);
        if (next < profiles.profile_icons.len) {
            profiles.profile_icons[next] = profiles.profile_icons[selected];
        }
        profiles.selected = @fromBackingInt(@as(u8, @intCast(next)));
        profiles.deleting = false;
        profiles.renaming = false;
        profiles.icon_picker_state.open = false;
        profiles.changed = true;
        ctx.refresh(@src());
    }
    if (try titan.Button.wide(ctx, @src(), "Rename", .{
        .tag = "subagent_profile_rename",
        .variant = .secondary,
    })) {
        profiles.renaming = !profiles.renaming and !profiles.rename_press;
        profiles.deleting = false;
        if (profiles.renaming) {
            const current = config.profiles.items[selected].name;
            const copy_len = @min(current.len, NAME_BYTES_MAX);
            @memcpy(profiles.name_bytes[0..copy_len], current[0..copy_len]);
            profiles.name_len = @intCast(copy_len);
        }
        ctx.refresh(@src());
    }
    profiles.rename_press = profiles.rename_press and rename_held(ctx);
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
        if (try titan.Button.wide(ctx, @src(), del_label, .{
            .tag = "subagent_profile_delete",
            .variant = .secondary,
        })) {
            if (profiles.deleting) {
                if (model.profile_delete(config, selected)) {
                    for (selected..model.PROFILES_MAX - 1) |i| {
                        profiles.profile_icons[i] = profiles.profile_icons[i + 1];
                    }
                    profiles.profile_icons[model.PROFILES_MAX - 1] = .inherit;
                    const next: u8 = if (selected > 0) selected - 1 else 0;
                    profiles.selected = @fromBackingInt(next);
                    profiles.changed = true;
                }
                profiles.deleting = false;
                profiles.renaming = false;
                profiles.icon_picker_state.open = false;
            } else {
                profiles.deleting = true;
            }
            ctx.refresh(@src());
        }
    }
}

fn rename_held(ctx: *const Context) bool {
    const button = ctx.find_tag("subagent_profile_rename") orelse return false;
    return ctx.capture == button;
}
fn rename_row(profiles: *SubagentProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    const width = ctx.metrics.control_width(.long);
    _ = try SettingsRow.new("Name").control_width(width).begin(ctx, @src());
    defer SettingsRow.end(ctx);
    var buffer: titan.TextField.TextBuffer = .{
        .bytes = &profiles.name_bytes,
        .len = profiles.name_len,
    };
    const slot = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .w(.{ .fixed = width }));
    const response = try RenameField.show(ctx, @src(), &buffer, .{
        .tag = "subagent_profile_name",
        .label = "Name",
    });
    slot.end(ctx);
    profiles.name_len = buffer.len;
    switch (response) {
        .editing => return,
        .commit => if (try model.profile_rename(config, selected, buffer.text())) {
            profiles.changed = true;
        },
        .cancel => {},
    }
    profiles.renaming = false;
    profiles.rename_press = rename_held(ctx);
    ctx.refresh(@src());
}

fn scope_rows(
    profiles: *SubagentProfiles,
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
        "The profile every project uses unless one is picked for it",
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
        "Overrides All projects for this project only",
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
            "Overrides the project's profile for this session only",
            "wk_scope_session",
            options,
            null,
        );
    }
}

fn wk_field(
    profiles: *SubagentProfiles,
    ctx: *Context,
    label: []const u8,
    value: []const u8,
    menu_kind: MenuKind,
    desc: []const u8,
    tag: []const u8,
    options: *const PageOptions,
    palette: ?*const palette_file.Palette,
) Error!void {
    const width = ctx.metrics.control_width(.long);
    _ = try SettingsRow.new(label)
        .key(.{ .number = @backingInt(menu_kind) })
        .description(desc)
        .control_width(width)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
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
    profiles: *SubagentProfiles,
    ctx: *Context,
    label: []const u8,
    menu_kind: MenuKind,
    color: ColorToken,
    tag: []const u8,
    role: model.Role,
    fb: bool,
    width: titan.element.Sizing,
    options: *const PageOptions,
    palette: ?*const palette_file.Palette,
) Error!void {
    const config = &profiles.config;
    if (menu_kind == .none or config.profiles.items.len == 0) return;

    var labels: [MENU_ITEMS_MAX][]const u8 = undefined;
    var values: [MENU_ITEMS_MAX][]const u8 = undefined;
    var total: u32 = 0;

    const selected_profile = @backingInt(profiles.selected);
    const profile = &config.profiles.items[selected_profile];
    const current_route = profile.routes.get(role);
    var cur_val: []const u8 = "";

    switch (menu_kind) {
        .none => return,
        .model => {
            cur_val = if (fb) current_route.fallback else current_route.model;
            labels[0] = if (fb) "None" else "Agent's default";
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

    var current: u32 = std.math.maxInt(u32);
    for (0..total) |idx| {
        if (std.mem.eql(u8, values[idx], cur_val)) {
            current = @intCast(idx);
            break;
        }
    }

    const key_num: u64 = (@as(u64, @backingInt(menu_kind)) << 8) |
        (@as(u64, @backingInt(role)) << 1) | @intFromBool(fb);
    const owns_filter = profiles.filter_owner == key_num;
    var filter_buf: titan.TextField.TextBuffer = .{
        .bytes = &profiles.filter_bytes,
        .len = if (owns_filter) profiles.filter_len else 0,
    };
    var picker = titan.components.Select.new(&current, labels[0..total])
        .filter(&filter_buf)
        .key(.{ .number = key_num })
        .tag(tag)
        .value_label(label)
        .value_color(color)
        .search_placeholder("Filter")
        .empty_label("No matches")
        .tab_navigates(true);
    switch (width) {
        .fixed => |w| picker = picker.width(w),
        .grow => picker = picker.full_width(true),
        else => {},
    }
    const result = try picker.show(ctx, @src());
    if (result.open) {
        profiles.filter_owner = key_num;
        profiles.filter_len = filter_buf.len;
        profiles.deleting = false;
    } else if (owns_filter) {
        profiles.filter_owner = 0;
        profiles.filter_len = 0;
    }
    if (result.changed and current < total) {
        const chosen = values[current];
        switch (menu_kind) {
            .none => {},
            .model => {
                const owned = if (chosen.len > 0)
                    try config.arena.allocator().dupe(u8, chosen)
                else
                    "";
                var r = profile.routes.get(role);
                if (fb) {
                    r.fallback = owned;
                } else {
                    r.model = owned;
                }
                profile.routes.set(role, r);
            },
            .global => try model.set_scope(config, .global, "", chosen),
            .project => try model.set_scope(config, .project, options.project_root, chosen),
            .session => try model.set_scope(config, .session, options.session_id, chosen),
        }
        profiles.changed = true;
        ctx.refresh(@src());
    }
}

fn route_table(
    profiles: *SubagentProfiles,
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

    var tree = elements.open(ctx);
    const table = try tree.begin_free(ctx, div().at(@src()).flex_col().tag("wk_table").w(.grow)
        .gap(.xs).py(.xs));
    defer table.end(ctx);

    const role_w = controls.px(ctx, WK_ROLE_W, 12);
    {
        var header_tree = elements.open(ctx);
        defer header_tree.close();
        var header = div().at(@src()).w(.grow).gap(.xs).items_center()
            .child(div().w(.{ .fixed = role_w }).child(head_text("Role")))
            .child(div().w(.grow).pl(.sm).child(head_text("Model")));
        if (!two) header = header.child(div().w(.grow).pl(.sm).child(head_text("If near a limit")));
        try header_tree.lower(ctx, header);
    }

    for (std.enums.values(model.Role)) |role| {
        const route = profile.routes.get(role);
        const res = resolved.get(role);
        const dot_size = controls.px(ctx, 7, 1);

        var role_tree = elements.open(ctx);
        const column = try role_tree.begin_free(ctx, div().key(@backingInt(role)).flex_col()
            .w(.grow).gap(.xs));
        defer column.end(ctx);
        // Primary line
        var line_tree = elements.open(ctx);
        const line = try line_tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.xs)
            .items_center().child(div().w(.{ .fixed = role_w }).gap(.xs).items_center()
            .child(div().w(.{ .fixed = dot_size }).h(.{ .fixed = dot_size })
                .bg(role_color(role)).rounded(.pill))
            .child(elements.text(role_name(role)).whitespace_nowrap())));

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
        line.end(ctx);

        if (two) {
            var near_tree = elements.open(ctx);
            const near_row = try near_tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.xs)
                .items_center().child(div().w(.{ .fixed = role_w }).pl(.md)
                .child(head_text("If near a limit").whitespace_nowrap())));
            try profiles.draw_fallback_cell(ctx, role, route.fallback, res.fell, palette, &opts);
            near_row.end(ctx);
        }
    }
}

/// A column heading of the route table.
fn head_text(text: []const u8) elements.Element {
    return elements.text(text).text_role(.small).text_color(.faint_text);
}

fn draw_fallback_cell(
    profiles: *SubagentProfiles,
    ctx: *Context,
    role: model.Role,
    fallback: []const u8,
    fell: bool,
    palette: *const palette_file.Palette,
    opts: *const PageOptions,
) Error!void {
    if (role == .main) {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().at(@src()).w(.grow).pl(.sm).items_center()
            .child(head_text("The session's model: never switched").whitespace_nowrap()));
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

fn auto_fallback_row(profiles: *SubagentProfiles, ctx: *Context) Error!void {
    const config = &profiles.config;
    var note_buf: [256]u8 = undefined;
    const note = std.mem.print(
        &note_buf,
        "When an account passes {d}% of its 5-hour limit, {d}% of its weekly one, " ++
            "or spends the week {d:.1}\u{00d7} faster than it refills, new subagents of that " ++
            "account use their fallback until it resets. Running ones are not touched.",
        .{ @as(u32, @intFromFloat(NEAR_5H)), @as(u32, @intFromFloat(NEAR_WK)), NEAR_PACE },
    ) catch "";
    const row = try SettingsRow.new("Fall back near a limit")
        .description(note)
        .dirty(config.manual)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        config.manual = false;
        profiles.changed = true;
        ctx.refresh(@src());
    }
    var auto = !config.manual;
    if (try titan.Toggle.draw(ctx, @src(), "", &auto, .{ .tag = "wk_auto" })) {
        config.manual = !auto;
        profiles.changed = true;
        ctx.refresh(@src());
    }
}

fn draw_route_map(
    profiles: *SubagentProfiles,
    ctx: *Context,
    status: *const status_file.Status,
) Error!void {
    const config = &profiles.config;
    const selected = @backingInt(profiles.selected);
    const profile = &config.profiles.items[selected];

    const scale = ctx.metrics.line / 20;
    const role_count = std.enums.values(model.Role).len;
    const map_h = (@as(f32, @floatFromInt(role_count)) * (WK_CARD_H + WK_CARD_GAP) + 28) * scale;

    const canvas = titan.Canvas.canvas_begin(ctx, @src(), .{
        .tag = "wk_map",
        .label = "Subagent route map",
        .width = .grow,
        .height = .{ .fixed = map_h },
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry => return,
        else => |e| return e,
    };
    defer titan.Canvas.canvas_end(ctx);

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
    canvas: titan.Canvas,
    profile: *const model.Profile,
    resolved: model.Resolution,
    provs: []const []const u8,
    near: []const []const u8,
    status: *const status_file.Status,
    m: MapLayout,
) titan.Canvas.Error!void {
    try canvas.text(.{ .x = 0, .y = 0 }, "Roles", .{
        .role = .small,
        .color = .faint_text,
    });
    try canvas.text(.{ .x = m.ax, .y = 0 }, "Accounts", .{
        .role = .small,
        .color = .faint_text,
    });

    const dash: titan.Canvas.Dash = .{ .on = 4 * m.scale, .off = 4 * m.scale };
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
            .color = if (col == .accent) .accent_text else col,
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
    profiles: *SubagentProfiles,
    ctx: *Context,
    options: *PageOptions,
) Error!void {
    try SectionHeader.new("Subagent limits").show(ctx, @src());
    const def = PageOptions.DEFAULT;

    try limit_row(
        ctx,
        "wk_max",
        "Subagents at once",
        "Across every session and project; the others wait queued. " ++
            "An agent may ask you for more until its task ends.",
        &options.subagents_max,
        def.subagents_max,
        1,
    );
    try limit_row(
        ctx,
        "wk_max_session",
        "Subagents at once per session",
        "In one session's tree (its subagents and theirs). A run starts only when both " ++
            "limits have room. An agent may lower it for its task, or ask you for more.",
        &options.subagents_max_session,
        def.subagents_max_session,
        1,
    );
    try limit_row(
        ctx,
        "wk_max_extra",
        "Extra slots for priority work",
        "Subagents started with priority 1 or more may run this many over both limits; " ++
            "they also start first.",
        &options.subagents_extra,
        def.subagents_extra,
        0,
    );
    try quota_row(ctx, &options.subagent_quota_confirm, def.subagent_quota_confirm);
    try cleanup_row(ctx, &options.subagents_cleanup_s, def.subagents_cleanup_s);
    try quit_row(ctx, &options.quit_subagents, def.quit_subagents);
    try profiles.thinking_subagents_row(ctx, options);
    try prewalk_row(ctx, &options.prewalk, def.prewalk);
}

fn limit_row(
    ctx: *Context,
    tag: []const u8,
    title: []const u8,
    note: []const u8,
    value: *i32,
    def: i32,
    least: i32,
) Error!void {
    const row = try SettingsRow.new(title)
        .key(.{ .text = tag })
        .description(note)
        .dirty(value.* != def)
        .control_width(ctx.metrics.control_width(.short))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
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
    var selected: u32 = current orelse std.math.maxInt(u32);
    if ((try titan.components.Select.new(&selected, labels[0..count])
        .key(.{ .text = tag })
        .tag(tag)
        .width(ctx.metrics.control_width(.short))
        .value_label(shown)
        .tab_navigates(true)
        .show(ctx, @src())).changed and selected < count)
    {
        value.* = vals[selected];
        ctx.refresh(@src());
    }
}

fn quota_row(
    ctx: *Context,
    value: *i32,
    def: i32,
) Error!void {
    const row = try SettingsRow.new("Weekly quota confirm")
        .description("A new subagent start asks you first when its model's plan has used " ++
            "this much of its weekly quota. Off: never asks.")
        .dirty(value.* != def)
        .control_width(ctx.metrics.control_width(.short))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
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
    var selected: u32 = current orelse std.math.maxInt(u32);
    if ((try titan.components.Select.new(&selected, labels[0..count])
        .tag("wk_quota")
        .width(ctx.metrics.control_width(.short))
        .value_label(quota_label(&shown_buf, value.*))
        .tab_navigates(true)
        .show(ctx, @src())).changed and selected < count)
    {
        value.* = vals[selected];
        ctx.refresh(@src());
    }
}

fn cleanup_row(
    ctx: *Context,
    value: *i32,
    def: i32,
) Error!void {
    const row = try SettingsRow.new("Clean up finished subagents")
        .description("Finished and failed subagents leave the sidebar and their tabs close " ++
            "this long after each one ends (others may still work) The one on screen stays " ++
            "until you leave it.")
        .dirty(value.* != def)
        .control_width(ctx.metrics.control_width(.medium))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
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
    var selected: u32 = current orelse std.math.maxInt(u32);
    if ((try titan.components.Select.new(&selected, &labels)
        .tag("wk_cleanup")
        .width(ctx.metrics.control_width(.medium))
        .value_label(cleanup_label(&shown_buf, value.*))
        .tab_navigates(true)
        .show(ctx, @src())).changed and selected < labels.len)
    {
        value.* = CLEANUP_STEPS[selected];
        ctx.refresh(@src());
    }
}

fn quit_row(
    ctx: *Context,
    value: *state_file.QuitSubagents,
    def: state_file.QuitSubagents,
) Error!void {
    const row = try SettingsRow.new("On quit")
        .description("What quitting Ymir does with the subagents of its sessions that still " ++
            "run: ask, stop and save them (Resume later), or keep them running in the background")
        .dirty(value.* != def)
        .control_width(ctx.metrics.control_width(.medium))
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    const items = [_][]const u8{ "Ask", "Stop subagents", "Keep running" };
    var current: u32 = switch (value.*) {
        .ask => 0,
        .stop => 1,
        .keep => 2,
    };
    if ((try titan.components.Select.new(&current, &items)
        .tag("wk_quit")
        .width(ctx.metrics.control_width(.medium))
        .tab_navigates(true)
        .show(ctx, @src())).changed)
    {
        value.* = switch (current) {
            0 => .ask,
            1 => .stop,
            else => .keep,
        };
        ctx.refresh(@src());
    }
}

fn thinking_subagents_row(
    profiles: *SubagentProfiles,
    ctx: *Context,
    options: *const PageOptions,
) Error!void {
    const config = &profiles.config;
    const empty_project: thinking_levels.ProjectThinkingView = .{};
    const project_view = options.project_thinking orelse &empty_project;
    switch (try thinking_levels.draw_subagents_row(
        ctx,
        project_view,
        options.general_thinking,
        config.thinking,
    )) {
        .none => {},
        .reset => {
            config.thinking = "";
            profiles.changed = true;
            ctx.refresh(@src());
        },
        .set => |chosen| {
            config.thinking = try config.arena.allocator().dupe(u8, chosen);
            profiles.changed = true;
            ctx.refresh(@src());
        },
    }
}

fn prewalk_row(ctx: *Context, value: *bool, def: bool) Error!void {
    const row = try SettingsRow.new("Plan on Main, edit on Subagent")
        .description("A new session reads and plans on Main's model; at its first edit it " ++
            "goes on with the Subagent role's model of Settings \u{2192} Subagents " ++
            "(cheaper, faster). Applies to sessions started from now on")
        .dirty(value.* != def)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    if (row.reset) {
        value.* = def;
        ctx.refresh(@src());
    }
    if (try titan.Toggle.draw(ctx, @src(), "", value, .{ .tag = "wk_prewalk" })) {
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
