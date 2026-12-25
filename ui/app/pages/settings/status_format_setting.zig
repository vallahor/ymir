//! Status Bar Visual Customizer (#3360): WYSIWYG live preview above a miniature Composer,
//! presets, 3-zone (Left / Center / Right) reorder/remove pills, separator style toggle,
//! clickable Widget Palette, and collapsible bidirectional Advanced Format Template editor.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const format = @import("../../layouts/status/status_format.zig");
const zones = @import("../../layouts/status/status_zones.zig");
const state = @import("../../state/state.zig");
const controls = @import("settings_controls.zig");
const Setting = @This();

const Context = titan.Context;
const Error = titan.context.Error;
const ZoneLayout = zones.ZoneLayout;

const INITIAL: [format.BYTES_MAX]u8 = seed: {
    var text: [format.BYTES_MAX]u8 = @splat(0);
    @memcpy(text[0..format.DEFAULT.len], format.DEFAULT);
    break :seed text;
};

pub const Separator = enum(u8) {
    space,
    dot,

    pub fn text(sep: Separator) []const u8 {
        return switch (sep) {
            .space => " ",
            .dot => " · ",
        };
    }
};

pub const ZoneKind = enum(u8) {
    left,
    center,
    right,

    pub fn label(kind: ZoneKind) []const u8 {
        return switch (kind) {
            .left => "LEFT",
            .center => "CENTER",
            .right => "RIGHT",
        };
    }

    pub fn tag(kind: ZoneKind) []const u8 {
        return switch (kind) {
            .left => "sfmt_zone_left",
            .center => "sfmt_zone_center",
            .right => "sfmt_zone_right",
        };
    }
};

pub const WidgetId = enum(u8) {
    ctx,
    ctx_pct,
    tokens,
    cost,
    cache,
    more,
    usage,
    usage_5h,
    model,
    thinking,
    branch,
    skills,
    mode,
    host,
    plan,
    workflow,

    pub const Meta = struct {
        id: WidgetId,
        token: []const u8,
        short: []const u8,
        preview: []const u8,
        desc: []const u8,
        default_zone: ZoneKind,
        in_palette: bool = true,
    };

    pub fn meta(id: WidgetId) Meta {
        return switch (id) {
            .ctx => .{
                .id = .ctx,
                .token = "{ctx}",
                .short = "Context",
                .preview = "◐ 24%",
                .desc = "Context ring, % and tokens used",
                .default_zone = .left,
            },
            .ctx_pct => .{
                .id = .ctx_pct,
                .token = "{ctx%}",
                .short = "Ctx %",
                .preview = "24%",
                .desc = "Context percentage as compact text",
                .default_zone = .left,
            },
            .tokens => .{
                .id = .tokens,
                .token = "{tokens}",
                .short = "Tokens",
                .preview = "↑12k ↓3k",
                .desc = "Input and output token counters",
                .default_zone = .left,
            },
            .cost => .{
                .id = .cost,
                .token = "{cost}",
                .short = "Cost",
                .preview = "$0.42",
                .desc = "Session spend ($)",
                .default_zone = .left,
            },
            .cache => .{
                .id = .cache,
                .token = "{cache}",
                .short = "Cache",
                .preview = "92% hit",
                .desc = "Prompt cache hit rate & saved tokens",
                .default_zone = .left,
            },
            .more => .{
                .id = .more,
                .token = "{more}",
                .short = "More (⋯)",
                .preview = "⋯",
                .desc = "Center hill menu for Skills, Plugins, Usage & Profiler",
                .default_zone = .center,
            },
            .usage => .{
                .id = .usage,
                .token = "{usage}",
                .short = "Quotas",
                .preview = "5h 42% · wk 18%",
                .desc = "5h & weekly subscription quota meters",
                .default_zone = .right,
            },
            .usage_5h => .{
                .id = .usage_5h,
                .token = "{usage:5h}",
                .short = "5h Quota",
                .preview = "5h 42%",
                .desc = "Single 5-hour quota gauge",
                .default_zone = .right,
            },
            .model => .{
                .id = .model,
                .token = "{model}",
                .short = "Model",
                .preview = "Claude",
                .desc = "Active model name",
                .default_zone = .right,
            },
            .thinking => .{
                .id = .thinking,
                .token = "{thinking}",
                .short = "Effort",
                .preview = "high",
                .desc = "Current reasoning effort",
                .default_zone = .right,
            },
            .branch => .{
                .id = .branch,
                .token = "{branch}",
                .short = "Branch",
                .preview = "main",
                .desc = "Active git branch name",
                .default_zone = .right,
            },
            .skills => .{
                .id = .skills,
                .token = "{skills}",
                .short = "Skills",
                .preview = "⚡ 3",
                .desc = "Active skills counter button",
                .default_zone = .center,
            },
            .mode => .{
                .id = .mode,
                .token = "{mode}",
                .short = "Mode",
                .preview = "auto",
                .desc = "Permission mode",
                .default_zone = .right,
                .in_palette = false,
            },
            .host => .{
                .id = .host,
                .token = "{host}",
                .short = "Host",
                .preview = "local",
                .desc = "Host link",
                .default_zone = .right,
                .in_palette = false,
            },
            .plan => .{
                .id = .plan,
                .token = "{plan}",
                .short = "Plan",
                .preview = "plan 2/4",
                .desc = "Active plan",
                .default_zone = .center,
                .in_palette = false,
            },
            .workflow => .{
                .id = .workflow,
                .token = "{workflow}",
                .short = "Workflow",
                .preview = "lane",
                .desc = "Active workflow",
                .default_zone = .center,
                .in_palette = false,
            },
        };
    }

    pub fn from_token(tok: []const u8) ?WidgetId {
        for (std.enums.values(WidgetId)) |w| {
            if (std.mem.eql(u8, w.meta().token, tok)) return w;
        }
        return null;
    }
};

pub const PALETTE_WIDGETS = [_]WidgetId{
    .ctx,      .tokens, .cost,   .more, .usage, .model,
    .thinking, .branch, .skills, .mode, .plan,  .workflow,
};

pub const PresetId = enum(u8) { default, compact, minimal, full, hidden };

pub const Preset = struct {
    id: PresetId,
    label: []const u8,
    desc: []const u8,
    template: []const u8,
    sep: Separator,
};

const HIDDEN_TEMPLATE = "{fill}";

pub const PRESETS = [_]Preset{
    .{
        .id = .default,
        .label = "Default",
        .desc = "Context, tokens & cost · More hill · Quotas",
        .template = format.DEFAULT,
        .sep = .space,
    },
    .{
        .id = .compact,
        .label = "Compact",
        .desc = "Context & cost · More hill · Quotas",
        .template = "{ctx} · {cost} {fill} {more} {fill} {usage}",
        .sep = .dot,
    },
    .{
        .id = .minimal,
        .label = "Minimal",
        .desc = "Context meter · More hill · Cost",
        .template = "{ctx} {fill} {more} {fill} {cost}",
        .sep = .space,
    },
    .{
        .id = .full,
        .label = "Full",
        .desc = "Metrics + model · More hill · Branch & quotas",
        .template = "{ctx} {tokens} {cost} {model} {fill} {more} {fill} {branch} · {usage}",
        .sep = .space,
    },
    .{
        .id = .hidden,
        .label = "Hidden",
        .desc = "Hide the status bar above the Composer",
        .template = HIDDEN_TEMPLATE,
        .sep = .space,
    },
};

const ZONE_CAP = 16;

const ZoneSlots = struct {
    items: [ZONE_CAP]WidgetId = undefined,
    len: usize = 0,

    fn slice(s: *const ZoneSlots) []const WidgetId {
        return s.items[0..s.len];
    }

    fn append(s: *ZoneSlots, w: WidgetId) void {
        if (s.len < ZONE_CAP) {
            s.items[s.len] = w;
            s.len += 1;
        }
    }

    fn remove(s: *ZoneSlots, idx: usize) void {
        if (idx >= s.len) return;
        std.mem.copyForwards(WidgetId, s.items[idx .. s.len - 1], s.items[idx + 1 .. s.len]);
        s.len -= 1;
    }

    fn contains(s: *const ZoneSlots, w: WidgetId) bool {
        for (s.slice()) |each| {
            if (each == w) return true;
        }
        return false;
    }
};

pub const ParsedZones = struct {
    zones: std.EnumArray(ZoneKind, ZoneSlots) = .initFill(.{}),
    sep: Separator = .space,
    custom_syntax: bool = false,

    pub fn is_empty(p: *const ParsedZones) bool {
        return p.zones.get(.left).len == 0 and
            p.zones.get(.center).len == 0 and
            p.zones.get(.right).len == 0;
    }

    pub fn contains(p: *const ParsedZones, w: WidgetId) bool {
        return p.zones.get(.left).contains(w) or
            p.zones.get(.center).contains(w) or
            p.zones.get(.right).contains(w);
    }

    pub fn parse(raw: []const u8) ParsedZones {
        var out: ParsedZones = .{};
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) return out;
        if (std.mem.find(u8, trimmed, "·") != null) out.sep = .dot;

        // Split by `{fill}` or `|` into up to 3 sections.
        var parts: [4][]const u8 = undefined;
        var part_count: usize = 0;
        var i: usize = 0;
        var seg_start: usize = 0;
        while (i < trimmed.len) {
            if (trimmed[i] == '\\' and i + 1 < trimmed.len) {
                out.custom_syntax = true;
                i += 2;
                continue;
            }
            if (trimmed[i] == '|') {
                if (part_count < parts.len) {
                    parts[part_count] = trimmed[seg_start..i];
                    part_count += 1;
                } else {
                    out.custom_syntax = true;
                }
                i += 1;
                seg_start = i;
                continue;
            }
            if (std.mem.startsWith(u8, trimmed[i..], "{fill")) {
                if (std.mem.findScalarPos(u8, trimmed, i, '}')) |close| {
                    if (close > i + 5) out.custom_syntax = true; // {fill:2}
                    if (part_count < parts.len) {
                        parts[part_count] = trimmed[seg_start..i];
                        part_count += 1;
                    } else {
                        out.custom_syntax = true;
                    }
                    i = close + 1;
                    seg_start = i;
                    continue;
                }
            }
            i += 1;
        }
        if (part_count < parts.len) {
            parts[part_count] = trimmed[seg_start..];
            part_count += 1;
        } else {
            out.custom_syntax = true;
        }

        if (part_count == 1) {
            parse_zone_tokens(parts[0], out.zones.getPtr(.left), &out.custom_syntax);
        } else if (part_count == 2) {
            parse_zone_tokens(parts[0], out.zones.getPtr(.left), &out.custom_syntax);
            parse_zone_tokens(parts[1], out.zones.getPtr(.right), &out.custom_syntax);
        } else {
            parse_zone_tokens(parts[0], out.zones.getPtr(.left), &out.custom_syntax);
            parse_zone_tokens(parts[1], out.zones.getPtr(.center), &out.custom_syntax);
            parse_zone_tokens(parts[2], out.zones.getPtr(.right), &out.custom_syntax);
            if (part_count > 3) out.custom_syntax = true;
        }
        return out;
    }

    fn parse_zone_tokens(slice_raw: []const u8, dst: *ZoneSlots, custom: *bool) void {
        var pos: usize = 0;
        while (pos < slice_raw.len) {
            while (pos < slice_raw.len) : (pos += 1) {
                if (slice_raw[pos] != ' ' and slice_raw[pos] != '\t') break;
            }
            if (pos >= slice_raw.len) break;
            if (std.mem.startsWith(u8, slice_raw[pos..], "·")) {
                pos += "·".len;
                continue;
            }
            if (slice_raw[pos] == '{') {
                if (std.mem.findScalarPos(u8, slice_raw, pos, '}')) |close| {
                    const tok = slice_raw[pos .. close + 1];
                    if (WidgetId.from_token(tok)) |wid| {
                        dst.append(wid);
                    } else {
                        custom.* = true;
                    }
                    pos = close + 1;
                    continue;
                }
            }
            // Literal text outside known tokens marks custom syntax.
            custom.* = true;
            pos += 1;
        }
    }

    fn append_fit(out: *std.ArrayList(u8), s: []const u8) void {
        const avail = out.capacity - out.items.len;
        out.appendSliceAssumeCapacity(s[0..@min(s.len, avail)]);
    }

    pub fn write(p: *const ParsedZones, buf: *[format.BYTES_MAX]u8) []const u8 {
        var out: std.ArrayList(u8) = .initBuffer(buf);
        const left = p.zones.get(.left).slice();
        const center = p.zones.get(.center).slice();
        const right = p.zones.get(.right).slice();
        if (left.len == 0 and center.len == 0 and right.len == 0) {
            append_fit(&out, HIDDEN_TEMPLATE);
            return out.items;
        }
        const sep = p.sep.text();
        write_zone(&out, left, sep);
        if (center.len > 0) {
            if (out.items.len > 0) append_fit(&out, " ");
            append_fit(&out, "{fill} ");
            write_zone(&out, center, sep);
            if (right.len > 0) {
                append_fit(&out, " {fill} ");
                write_zone(&out, right, sep);
            } else {
                append_fit(&out, " {fill}");
            }
        } else if (right.len > 0) {
            if (out.items.len > 0) append_fit(&out, " ");
            append_fit(&out, "{fill} ");
            write_zone(&out, right, sep);
        }
        return out.items;
    }

    fn write_zone(out: *std.ArrayList(u8), items: []const WidgetId, sep: []const u8) void {
        for (items, 0..) |wid, idx| {
            if (idx > 0) append_fit(out, sep);
            append_fit(out, wid.meta().token);
        }
    }
};

bytes: [format.BYTES_MAX]u8 = INITIAL,
len: u32 = format.DEFAULT.len,
sep: Separator = .space,
adv_open: bool = false,

/// The place in `FIELDS` of a clicked field; the next frame inserts it at the caret.
insert: ?u8 = null,
/// The format field of the last frame, which takes the focus back after such a click.
field: titan.Id = .none,

/// Load a saved value. The editor starts with the built-in text if there is no override.
pub fn restore(setting: *Setting, text: []const u8) void {
    if (text.len == 0 or !state.status_format_ok(text)) {
        const was_adv = setting.adv_open;
        setting.* = .{ .adv_open = was_adv };
        return;
    }
    std.debug.assert(text.len <= setting.bytes.len);
    @memcpy(setting.bytes[0..text.len], text);
    setting.len = @intCast(text.len);
    setting.sep = if (std.mem.find(u8, text, "·") != null) .dot else .space;
}

/// The empty value selects the built-in layout, even if its template is in the editor.
pub fn value(setting: *const Setting) []const u8 {
    std.debug.assert(setting.len <= setting.bytes.len);
    const text = setting.bytes[0..setting.len];
    return if (std.mem.eql(u8, text, format.DEFAULT)) "" else text;
}

pub fn raw_text(setting: *const Setting) []const u8 {
    std.debug.assert(setting.len <= setting.bytes.len);
    return setting.bytes[0..setting.len];
}

/// Takes the zones that the user chose, as the template that draws them.
pub fn set_zones(setting: *Setting, layout: *const ZoneLayout) void {
    var buffer: [zones.TEMPLATE_BYTES_MAX]u8 = undefined;
    setting.restore(layout.write(&buffer));
}

pub fn apply_parsed(setting: *Setting, parsed: *const ParsedZones) void {
    var buf: [format.BYTES_MAX]u8 = undefined;
    const written = parsed.write(&buf);
    setting.restore(written);
    setting.sep = parsed.sep;
}

pub fn apply_preset(setting: *Setting, preset_id: PresetId) void {
    for (PRESETS) |p| {
        if (p.id == preset_id) {
            setting.restore(p.template);
            setting.sep = p.sep;
            return;
        }
    }
}

/// The fields a format can name, with what each shows (src/i18n/i18n.odin:2275, sfmt_help).
const FIELDS = [_][2][]const u8{
    .{ "{ctx}", "context meter" },
    .{ "{ctx%}", "context used, as text" },
    .{ "{cost}", "session cost (tokens on hover)" },
    .{ "{tokens}", "↑ input ↓ output tokens" },
    .{ "{cache}", "cache read / write tokens" },
    .{ "{usage}", "subscription usage meters" },
    .{ "{usage:5h}", "one usage window by its label" },
    .{ "{model}", "current model" },
    .{ "{thinking}", "thinking level" },
    .{ "{branch}", "git branch and changes" },
    .{ "{skills}", "the Skills button" },
    .{ "{status}", "extension status items" },
    .{ "{status:key}", "one extension status item" },
    .{ "{notice}", "extension notices" },
    .{ "{error}", "build notes (else a banner; errors are toasts)" },
    .{ "{fill}", "flexible space" },
    .{ "{fill:2}", "flexible space, twice the share" },
    .{ "{more}", "the … button: Skills, plugins" },
    .{ "{mode}", "permission mode" },
    .{ "{host}", "host link" },
    .{ "{plan}", "active plan" },
    .{ "{workflow}", "active workflow" },
};

pub fn draw(setting: *Setting, ctx: *Context) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const raw = setting.raw_text();
    const current = if (std.mem.trim(u8, raw, " \t").len == 0) format.DEFAULT else raw;
    var parsed = ParsedZones.parse(current);
    parsed.sep = setting.sep;
    const is_default = std.mem.eql(u8, current, format.DEFAULT);

    // Header description + reset button
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm).pb(.xs));
        defer hdr.end(ctx);
        const intro = "Arrange what appears above the Composer. " ++
            "Pick a preset, move widgets, or edit.";
        _ = try titan.label(ctx, @src(), intro, .{
            .role = .small,
            .ink_override = tokens.muted,
        });
        if (!is_default) {
            if (try titan.Button.draw(ctx, @src(), "↺ Reset", .{
                .tag = "sfmt_reset_default",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                setting.apply_preset(.default);
                ctx.refresh(@src());
                return;
            }
        }
    }

    // 1. Live Preview Card + Preset Pills + Miniature Composer Silhouette
    try setting.draw_preview_card(ctx, &parsed, current);

    // 2. Layout Zones Card (3 columns + Separator toggle + Widget Palette)
    try setting.draw_zones_card(ctx, &parsed);

    // 3. Collapsible Bidirectional Advanced · Format Template Card
    try setting.draw_advanced_card(ctx, current);
}

fn draw_preview_card(
    setting: *Setting,
    ctx: *Context,
    parsed: *const ParsedZones,
    current: []const u8,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var card_tree = elements.open(ctx);
    const card = try card_tree.begin_free(ctx, div().at(@src())
        .tag("sfmt_preview_card").flex_col().w(.grow).p(.md).gap(.sm)
        .rounded(.card).border_1().fill_override(tokens.surface_2)
        .border_rgba(tokens.border_soft));
    defer card.end(ctx);

    // Top row: Live Preview + Preset pills
    {
        var top_tree = elements.open(ctx);
        const top = try top_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm));
        defer top.end(ctx);

        _ = try titan.label(ctx, @src(), "Live Preview", .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);

        var p_tree = elements.open(ctx);
        const p_bar = try p_tree.begin_free(ctx, div().at(@src())
            .tag("sfmt_preset_bar").flex_row().items_center().gap(.xs));
        defer p_bar.end(ctx);

        const trimmed = std.mem.trim(u8, current, " \t");
        for (PRESETS, 0..) |preset, idx| {
            const active = std.mem.eql(u8, trimmed, preset.template) or
                (preset.id == .hidden and trimmed.len > 0 and parsed.is_empty());
            var tag_buf: [32]u8 = undefined;
            const tag = std.mem.print(
                &tag_buf,
                "sfmt_preset_{s}",
                .{@tagName(preset.id)},
            ) catch unreachable;
            if (try titan.Button.draw(ctx, @src(), preset.label, .{
                .key = .{ .number = idx },
                .tag = tag,
                .variant = .subtle,
                .size = .compact,
                .role = .small,
                .on = active,
            })) {
                setting.apply_preset(preset.id);
                ctx.refresh(@src());
            }
        }
    }

    // Preview Stage: Status bar strip directly above miniature Composer silhouette
    {
        var stage_tree = elements.open(ctx);
        const stage = try stage_tree.begin_free(ctx, div().at(@src())
            .tag("sfmt_preview_stage").flex_col().w(.grow).pt(.md).px(.md)
            .rounded(.card).border_1().fill_override(tokens.bg)
            .border_rgba(tokens.border_soft));
        defer stage.end(ctx);

        // Status strip preview
        {
            const strip_h = ctx.metrics.px(24, 1);
            var strip_tree = elements.open(ctx);
            const strip = try strip_tree.begin_free(ctx, div().at(@src())
                .tag("sfmt_preview_strip").flex_row().w(.grow).h(.{ .fixed = strip_h })
                .items_center().px(.xs).gap(.sm));
            defer strip.end(ctx);

            if (parsed.is_empty() and !parsed.custom_syntax) {
                try titan.spacer(ctx, @src(), .none);
                const empty_msg = "Status bar hidden — click a widget below or pick a preset";
                _ = try titan.label(ctx, @src(), empty_msg, .{
                    .role = .small,
                    .ink_override = tokens.faint,
                    .wrap = .none,
                });
                try titan.spacer(ctx, @src(), .none);
            } else {
                try draw_preview_zone(
                    ctx,
                    .left,
                    parsed.zones.get(.left).slice(),
                    parsed.sep,
                    tokens,
                );
                try titan.spacer(ctx, @src(), .none);
                try draw_preview_zone(
                    ctx,
                    .center,
                    parsed.zones.get(.center).slice(),
                    parsed.sep,
                    tokens,
                );
                try titan.spacer(ctx, @src(), .none);
                try draw_preview_zone(
                    ctx,
                    .right,
                    parsed.zones.get(.right).slice(),
                    parsed.sep,
                    tokens,
                );
            }
        }

        // Miniature Composer silhouette directly beneath the status strip
        {
            const comp_h = ctx.metrics.px(30, 1);
            var comp_tree = elements.open(ctx);
            const comp = try comp_tree.begin_free(ctx, div().at(@src())
                .tag("sfmt_preview_composer").flex_row().w(.grow).h(.{ .fixed = comp_h })
                .items_center().px(.md).rounded(.card).border_1()
                .fill_override(tokens.surface).border_rgba(tokens.border));
            defer comp.end(ctx);

            _ = try titan.label(ctx, @src(), "Ask Ymir anything…", .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), "Composer", .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
    }
}

fn draw_preview_zone(
    ctx: *Context,
    zone_kind: ZoneKind,
    items: []const WidgetId,
    sep: Separator,
    tokens: titan.themes.SemanticTokens,
) Error!void {
    if (items.len == 0) return;
    var z_tree = elements.open(ctx);
    const z = try z_tree.begin_free(ctx, div().at(@src()).key(@backingInt(zone_kind))
        .flex_row().items_center().gap(.xs));
    defer z.end(ctx);

    for (items, 0..) |wid, idx| {
        if (idx > 0 and sep == .dot) {
            _ = try titan.label(ctx, @src(), "·", .{
                .key = .{ .number = idx * 2 + 1 },
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
        const m = wid.meta();
        if (wid == .more) {
            var hill_tree = elements.open(ctx);
            const hill = try hill_tree.begin_free(ctx, div().at(@src()).key(idx)
                .px(.md).rounded(.pill).border_1()
                .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
            defer hill.end(ctx);
            _ = try titan.label(ctx, @src(), m.preview, .{
                .role = .small,
                .ink_override = tokens.strip_fg,
                .wrap = .none,
            });
        } else {
            _ = try titan.label(ctx, @src(), m.preview, .{
                .key = .{ .number = idx * 2 },
                .role = .small,
                .ink_override = tokens.strip_fg,
                .wrap = .none,
            });
        }
    }
}

fn draw_zones_card(
    setting: *Setting,
    ctx: *Context,
    parsed: *ParsedZones,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var card_tree = elements.open(ctx);
    const card = try card_tree.begin_free(ctx, div().at(@src())
        .tag("sfmt_zones").flex_col().w(.grow).p(.md).gap(.sm)
        .rounded(.card).border_1().fill_override(tokens.surface_2)
        .border_rgba(tokens.border_soft));
    defer card.end(ctx);

    // Header + Separator style toggle
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm));
        defer hdr.end(ctx);

        {
            var t_tree = elements.open(ctx);
            const t = try t_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow));
            defer t.end(ctx);
            _ = try titan.label(ctx, @src(), "Layout Zones", .{
                .role = .small,
                .ink_override = tokens.strong,
            });
            const zone_desc = "Arrange widgets across Left, Center, and Right — " ++
                "use ‹ › and ×.";
            _ = try titan.label(ctx, @src(), zone_desc, .{
                .role = .small,
                .ink_override = tokens.muted,
            });
        }

        const sep_labels = [_][]const u8{ "Space", "· Dot" };
        var sep_idx: u32 = @backingInt(setting.sep);
        if (try titan.Segmented.new(&sep_idx, &sep_labels)
            .tag("sfmt_sep_toggle")
            .accessible_label("Zone separator")
            .show(ctx, @src()))
        {
            setting.sep = @fromBackingInt(@as(u8, @intCast(sep_idx)));
            parsed.sep = setting.sep;
            if (!parsed.custom_syntax) setting.apply_parsed(parsed);
            ctx.refresh(@src());
        }
    }

    const locked = parsed.custom_syntax;

    // Custom format syntax notice
    if (locked) {
        var note_tree = elements.open(ctx);
        const banner = try note_tree.begin_free(ctx, div().at(@src())
            .tag("sfmt_custom_banner").flex_row().w(.grow).items_center().gap(.sm)
            .p(.sm).rounded(.field).border_1()
            .fill_override(tokens.bg).border_rgba(tokens.border_soft));
        defer banner.end(ctx);

        const custom_msg = "Custom format: zones drop parts of it";
        {
            var msg_tree = elements.open(ctx);
            const msg_box = try msg_tree.begin_free(ctx, div().at(@src())
                .tag("status_zones_note").flex_row().items_center());
            defer msg_box.end(ctx);
            _ = try titan.label(ctx, @src(), custom_msg, .{
                .role = .small,
                .ink_override = tokens.muted,
            });
        }
        try titan.spacer(ctx, @src(), .none);

        if (try titan.Button.draw(ctx, @src(), "Convert", .{
            .tag = "status_zones_convert",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            const legacy = ZoneLayout.parse(setting.raw_text());
            setting.set_zones(&legacy);
            ctx.refresh(@src());
            return;
        }
        if (try titan.Button.draw(ctx, @src(), "Reset", .{
            .tag = "status_zones_reset",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            setting.apply_preset(.default);
            ctx.refresh(@src());
            return;
        }
    }

    // 3-zone grid (Left | Center | Right)
    {
        const narrow = ctx.metrics.unit == .pixel and
            controls.column_width(ctx) < ctx.metrics.px(520, 40);
        var grid_tree = elements.open(ctx);
        const grid_box = div().at(@src()).tag("sfmt_zones_grid").w(.grow).gap(.sm);
        const grid = try grid_tree.begin_free(
            ctx,
            if (narrow) grid_box.flex_col() else grid_box.flex_row(),
        );
        defer grid.end(ctx);

        for (std.enums.values(ZoneKind)) |zone_kind| {
            if (try draw_zone_column(ctx, parsed, zone_kind, locked) and !locked) {
                setting.apply_parsed(parsed);
                ctx.refresh(@src());
                return;
            }
        }
    }

    // Hairline divider + Clickable Widget Palette
    {
        var pal_wrap_tree = elements.open(ctx);
        const pal_wrap = try pal_wrap_tree.begin_free(ctx, div().at(@src())
            .tag("sfmt_palette").flex_col().w(.grow).pt(.sm).gap(.xs)
            .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
        defer pal_wrap.end(ctx);

        {
            var ph_tree = elements.open(ctx);
            const ph = try ph_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center());
            defer ph.end(ctx);
            _ = try titan.label(ctx, @src(), "Widgets", .{
                .role = .small,
                .ink_override = tokens.muted,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), "Click to toggle in its default zone", .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }

        const per_row: usize = 4;
        var idx: usize = 0;
        while (idx < PALETTE_WIDGETS.len) : (idx += per_row) {
            const end = @min(idx + per_row, PALETTE_WIDGETS.len);
            var r_tree = elements.open(ctx);
            const r = try r_tree.begin_free(ctx, div().at(@src()).key(idx)
                .flex_row().w(.grow).gap(.xs));
            defer r.end(ctx);

            for (PALETTE_WIDGETS[idx..end], idx..) |wid, pos| {
                const m = wid.meta();
                const used = parsed.contains(wid);
                var lbl_buf: [48]u8 = undefined;
                const lbl = std.mem.print(&lbl_buf, "{s} {s}", .{
                    if (used) "✓" else "+",
                    m.short,
                }) catch m.short;
                var tag_buf: [32]u8 = undefined;
                const tag = std.mem.print(
                    &tag_buf,
                    "sfmt_pal_{s}",
                    .{@tagName(wid)},
                ) catch unreachable;

                if (try titan.Button.draw(ctx, @src(), lbl, .{
                    .key = .{ .number = pos },
                    .tag = tag,
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                    .on = used,
                    .disabled = locked,
                })) {
                    if (!locked) {
                        toggle_widget(parsed, wid);
                        setting.apply_parsed(parsed);
                        ctx.refresh(@src());
                        return;
                    }
                }
            }
        }
    }
}

fn draw_zone_column(
    ctx: *Context,
    parsed: *ParsedZones,
    zone_kind: ZoneKind,
    locked: bool,
) Error!bool {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const items = parsed.zones.get(zone_kind).slice();

    var col_tree = elements.open(ctx);
    const col = try col_tree.begin_free(ctx, div().at(@src()).key(@backingInt(zone_kind))
        .tag(zone_kind.tag()).flex_col().w(.grow).p(.sm).gap(.xs)
        .rounded(.field).border_1()
        .fill_override(tokens.bg).border_rgba(tokens.border));
    defer col.end(ctx);

    // Zone header
    {
        var zh_tree = elements.open(ctx);
        const zh = try zh_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center());
        defer zh.end(ctx);
        _ = try titan.label(ctx, @src(), zone_kind.label(), .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);
        if (items.len > 0) {
            var cnt_buf: [12]u8 = undefined;
            const cnt = std.mem.print(&cnt_buf, "{d}", .{items.len}) catch "";
            _ = try titan.label(ctx, @src(), cnt, .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
    }

    if (items.len == 0) {
        _ = try titan.label(ctx, @src(), "Empty", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        return false;
    }

    for (items, 0..) |wid, idx| {
        const m = wid.meta();
        var chip_tree = elements.open(ctx);
        const chip = try chip_tree.begin_free(ctx, div().at(@src()).key(idx)
            .flex_row().w(.grow).items_center().px(.xs).py(.xs).gap(.xs)
            .rounded(.inner).border_1()
            .fill_override(tokens.surface_2).border_rgba(tokens.border));
        defer chip.end(ctx);

        _ = try titan.label(ctx, @src(), m.short, .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);

        var t_left: [40]u8 = undefined;
        if (try titan.Button.draw(ctx, @src(), "‹", .{
            .key = .{ .number = idx * 3 },
            .tag = std.mem.print(
                &t_left,
                "sfmt_left_{s}_{d}",
                .{ @tagName(zone_kind), idx },
            ) catch "",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
            .disabled = locked or (zone_kind == .left and idx == 0),
        })) {
            if (!locked and nudge_widget(parsed, zone_kind, idx, -1)) return true;
        }
        var t_right: [40]u8 = undefined;
        if (try titan.Button.draw(ctx, @src(), "›", .{
            .key = .{ .number = idx * 3 + 1 },
            .tag = std.mem.print(
                &t_right,
                "sfmt_right_{s}_{d}",
                .{ @tagName(zone_kind), idx },
            ) catch "",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
            .disabled = locked or (zone_kind == .right and idx + 1 == items.len),
        })) {
            if (!locked and nudge_widget(parsed, zone_kind, idx, 1)) return true;
        }
        var t_rm: [40]u8 = undefined;
        if (try titan.Button.draw(ctx, @src(), "×", .{
            .key = .{ .number = idx * 3 + 2 },
            .tag = std.mem.print(&t_rm, "sfmt_rm_{s}_{d}", .{ @tagName(zone_kind), idx }) catch "",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
            .disabled = locked,
        })) {
            if (!locked) {
                parsed.zones.getPtr(zone_kind).remove(idx);
                return true;
            }
        }
    }
    return false;
}

fn toggle_widget(parsed: *ParsedZones, wid: WidgetId) void {
    for (std.enums.values(ZoneKind)) |zk| {
        const slot = parsed.zones.getPtr(zk);
        for (slot.slice(), 0..) |each, idx| {
            if (each == wid) {
                slot.remove(idx);
                return;
            }
        }
    }
    parsed.zones.getPtr(wid.meta().default_zone).append(wid);
}

fn nudge_widget(parsed: *ParsedZones, zone_kind: ZoneKind, idx: usize, dir: i8) bool {
    const slot = parsed.zones.getPtr(zone_kind);
    if (idx >= slot.len) return false;
    if (dir < 0) {
        if (idx > 0) {
            std.mem.swap(WidgetId, &slot.items[idx - 1], &slot.items[idx]);
            return true;
        } else if (zone_kind != .left) {
            const prev: ZoneKind = if (zone_kind == .right) .center else .left;
            const dst = parsed.zones.getPtr(prev);
            if (dst.len >= ZONE_CAP) return false;
            const wid = slot.items[idx];
            slot.remove(idx);
            dst.append(wid);
            return true;
        }
    } else {
        if (idx + 1 < slot.len) {
            std.mem.swap(WidgetId, &slot.items[idx], &slot.items[idx + 1]);
            return true;
        } else if (zone_kind != .right) {
            const next: ZoneKind = if (zone_kind == .left) .center else .right;
            const dst = parsed.zones.getPtr(next);
            if (dst.len >= ZONE_CAP) return false;
            const wid = slot.items[idx];
            slot.remove(idx);
            std.mem.copyBackwards(WidgetId, dst.items[1 .. dst.len + 1], dst.items[0..dst.len]);
            dst.items[0] = wid;
            dst.len += 1;
            return true;
        }
    }
    return false;
}

fn utf8_prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) : (end -= 1) {}
    return text[0..end];
}
fn draw_advanced_card(setting: *Setting, ctx: *Context, current: []const u8) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var card_tree = elements.open(ctx);
    const card = try card_tree.begin_free(ctx, div().at(@src())
        .tag("sfmt_advanced").flex_col().w(.grow).p(.md).gap(.sm)
        .rounded(.card).border_1().fill_override(tokens.surface_2)
        .border_rgba(tokens.border_soft));
    defer card.end(ctx);

    // Collapsible header
    {
        const toggle_id = try ctx.make_id(@src(), .none);
        const toggle_hit = try titan.element.interact(ctx, @src(), toggle_id, .{});
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src()).with_id(toggle_id)
            .hit(toggle_hit).tag("sfmt_adv_toggle").semantic(.button)
            .accessible_label("Advanced Format Template")
            .flex_row().w(.grow).items_center().gap(.sm));
        defer hdr.end(ctx);

        const arrow = if (setting.adv_open) "▾" else "▸";
        _ = try titan.label(ctx, @src(), arrow, .{
            .role = .small,
            .ink_override = tokens.muted,
            .wrap = .none,
        });
        _ = try titan.label(ctx, @src(), "Advanced · Format Template", .{
            .role = .small,
            .ink_override = if (toggle_hit.hovered) tokens.strong else tokens.muted,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);

        const preview_text = if (std.mem.eql(u8, current, HIDDEN_TEMPLATE))
            "(hidden)"
        else
            utf8_prefix(current, 48);
        var code_tree = elements.open(ctx);
        const code_pill = try code_tree.begin_free(ctx, div().at(@src())
            .px(.xs).rounded(.inner).border_1()
            .fill_override(tokens.bg).border_rgba(tokens.border_soft));
        defer code_pill.end(ctx);
        _ = try titan.label(ctx, @src(), preview_text, .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        if (toggle_hit.fired()) {
            setting.adv_open = !setting.adv_open;
            ctx.refresh(@src());
        }
    }

    if (!setting.adv_open) return;

    try setting.draw_field(ctx);

    try controls.note(ctx, @src(), "Fields", .{ .color = .text, .gap_bottom = 2 });
    {
        var tree = elements.open(ctx);
        defer tree.close();
        for (0..FIELDS.len / 2) |pair| {
            const row = div().key(pair).w(.grow).gap(.md);
            var line = try tree.begin(ctx, row);
            defer line.end(ctx);
            for (FIELDS[pair * 2 ..][0..2], pair * 2..) |field, at| {
                const cell = try line.begin(ctx, div().key(at).w(.grow).gap(.sm).items_center());
                defer cell.end(ctx);
                var tag_buf: [24]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), field[0], .{
                    .key = .{ .number = at },
                    .tag = std.mem.print(&tag_buf, "sfmt_field_{d}", .{at}) catch unreachable,
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    setting.insert = @intCast(at);
                    ctx.focus = setting.field;
                    ctx.refresh(@src());
                }
                _ = try titan.label(ctx, @src(), field[1], .{
                    .key = .{ .number = at },
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
            }
        }
    }
    try controls.note(
        ctx,
        @src(),
        "What the line above the composer shows. {field} shows a piece (click one above to " ++
            "insert it at the caret); {fill} takes the free width, so what follows goes right " ++
            "(several fills share it, {fill:2} takes twice as much; | is short for {fill}). " ++
            "A field with nothing to show disappears with one · next to it. \\| and \\{ write " ++
            "the characters themselves. Other text is shown as typed.",
        .{ .tag = "sfmt_note", .gap_bottom = 4 },
    );
    try controls.note(
        ctx,
        @src(),
        "Empty = inherit: a project's format wins over a model's, which wins over the default.",
        .{ .gap_bottom = 2 },
    );
}

fn draw_field(setting: *Setting, ctx: *Context) Error!void {
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow).gap(.md)
        .items_center().child(elements.text("Template").whitespace_nowrap()));
    defer row.end(ctx);
    var next = setting.bytes;
    var buffer: titan.TextField.TextBuffer = .{ .bytes = &next, .len = setting.len };
    const field = titan.TextField.new(.none).value(&buffer)
        .tag("settings_status_format")
        .label("Default status format");
    var edited = try field.show(ctx, @src());
    setting.field = edited.id;
    if (setting.insert) |at| {
        setting.insert = null;
        if (edited.focused) {
            try edited.apply(ctx, &buffer, field.look, .{ .replace_selection = FIELDS[at][0] });
        }
    }
    if (edited.changed) {
        if (state.status_format_ok(buffer.text())) {
            setting.bytes = next;
            setting.len = buffer.len;
            setting.sep = if (std.mem.find(u8, setting.raw_text(), "·") != null) .dot else .space;
        }
        ctx.refresh(@src());
    }
}

test "status_format_setting: presets, zone parsing, toggle, and nudge roundtrip" {
    const testing = std.testing;
    var setting: Setting = .{};
    try testing.expectEqualStrings("", setting.value());

    setting.apply_preset(.compact);
    try testing.expectEqualStrings(
        "{ctx} · {cost} {fill} {more} {fill} {usage}",
        setting.value(),
    );
    try testing.expectEqual(Separator.dot, setting.sep);

    var parsed = ParsedZones.parse(setting.raw_text());
    try testing.expect(!parsed.custom_syntax);
    try testing.expectEqual(@as(usize, 2), parsed.zones.get(.left).len);
    try testing.expectEqual(@as(usize, 1), parsed.zones.get(.center).len);
    try testing.expectEqual(@as(usize, 1), parsed.zones.get(.right).len);

    // Nudge center widget right into right zone
    try testing.expect(nudge_widget(&parsed, .center, 0, 1));
    try testing.expectEqual(@as(usize, 0), parsed.zones.get(.center).len);
    try testing.expectEqual(@as(usize, 2), parsed.zones.get(.right).len);
    // Toggle branch widget on and off
    toggle_widget(&parsed, .branch);
    try testing.expect(parsed.contains(.branch));
    toggle_widget(&parsed, .branch);
    try testing.expect(!parsed.contains(.branch));

    // Hidden preset writes empty-display template
    setting.apply_preset(.hidden);
    const hidden_parsed = ParsedZones.parse(setting.raw_text());
    try testing.expect(hidden_parsed.is_empty());
}

test "status_format_setting: nudge_widget preserves widget when destination zone is full" {
    const testing = std.testing;
    var parsed: ParsedZones = .{};
    const all = std.enums.values(WidgetId);
    for (0..ZONE_CAP) |i| {
        parsed.zones.getPtr(.left).append(all[i % all.len]);
        parsed.zones.getPtr(.right).append(all[i % all.len]);
    }
    parsed.zones.getPtr(.center).append(.model);

    try testing.expect(!nudge_widget(&parsed, .center, 0, -1));
    try testing.expectEqual(@as(usize, 1), parsed.zones.get(.center).len);
    try testing.expectEqual(WidgetId.model, parsed.zones.get(.center).slice()[0]);
    try testing.expectEqual(@as(usize, ZONE_CAP), parsed.zones.get(.left).len);

    try testing.expect(!nudge_widget(&parsed, .center, 0, 1));
    try testing.expectEqual(@as(usize, 1), parsed.zones.get(.center).len);
    try testing.expectEqual(WidgetId.model, parsed.zones.get(.center).slice()[0]);
    try testing.expectEqual(@as(usize, ZONE_CAP), parsed.zones.get(.right).len);
}

test "status_format_setting: utf8_prefix never splits multi-byte middle dot" {
    const testing = std.testing;
    // Place '·' (2 bytes: 0xC2 0xB7) straddling byte 48 (bytes 47 and 48).
    const sample = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa·{model}";
    try testing.expectEqual(@as(u8, 0xC2), sample[47]);
    try testing.expectEqual(@as(u8, 0xB7), sample[48]);
    const cut = utf8_prefix(sample, 48);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    try testing.expectEqual(@as(usize, 47), cut.len);
}
