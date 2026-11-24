//! Read-only rich text. The caller owns parsing, link policy, and source storage.
const std = @import("std");
const context = @import("context.zig");
const command = @import("command.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const wrap = @import("text_wrap.zig");
const buttons = @import("buttons.zig");
pub const Selection = @import("text_selection.zig");
const Id = @import("id.zig").Id;
const image = @import("image.zig");
const animation = @import("animation.zig");
const Key = @import("id.zig").Key;
const Context = context.Context;

pub const ParseError = error{ TextViewLimit, InvalidTextView };
pub const Error = context.Error || ParseError;
pub const BLOCKS_MAX = 256;
pub const BLOCK_PARSERS_MAX = 8;
pub const ITEMS_MAX = 128;
pub const SPANS_MAX = 128;
pub const HIGHLIGHTS_MAX = 64;
pub const TEXT_BYTES_MAX = 64 * 1024;
pub const LINES_MAX = 512;

pub const InlineStyle = union(enum) {
    plain,
    emphasis,
    strong,
    code,
    highlight,
    link: []const u8,
};

pub const Span = struct { start: u32, end: u32, style: InlineStyle = .plain };
/// A background on the rendered UTF-8 byte range [start, end). Later ranges take priority.
pub const RangeHighlight = struct {
    start: u32,
    end: u32,
    fill: command.ColorToken = .text_selection,
};
/// Fade an appended UTF-8 suffix. Keep this descriptor after completion to keep run cuts.
/// `since_ms` uses the frame clock. Zero duration, cells and reduced motion show it at once.
pub const StreamFade = struct {
    start: u32,
    since_ms: u64,
    duration_ms: u16 = 180,
};

pub const Inline = struct {
    /// One logical line. Ordered, non-overlapping spans override the default style;
    /// gaps are plain text. For a hard line break, use a separate block.
    text: []const u8,
    spans: []const Span = &.{},
    highlights: []const RangeHighlight = &.{},
    stream_fade: ?StreamFade = null,
};
pub const Heading = enum { h1, h2, h3 };
pub const Bullet = union(enum) { dot, number: u32, task: bool };
pub const Item = struct { text: Inline, bullet: Bullet = .dot };
pub const Code = struct {
    text: []const u8,
    language: []const u8 = "",
    /// Offsets include newlines. The code header is not part of this text.
    highlights: []const RangeHighlight = &.{},
    stream_fade: ?StreamFade = null,
};
pub const BlockIndex = enum(u16) { _ };
pub const CodeAction = enum(u16) { _ };
pub const CodeActivation = struct { block: BlockIndex, action: CodeAction };
pub const CodeActionOptions = struct {
    block: BlockIndex,
    disabled: bool,
    tab_index: u16,
};
/// Draw inside the block header. Apply `disabled` and `tab_index` to interactive controls.
/// Return the action for the current frame. The view does not retain the code or call the action.
pub const CodeActions = *const fn (*Context, Code, CodeActionOptions) context.Error!?CodeAction;

pub const CustomId = enum(u32) { _ };
pub const CustomBlock = struct {
    id: CustomId,
    lines: u16,
    fallback: []const u8 = "",
};
pub const CustomSlot = struct {
    index: BlockIndex,
    width: f32,
    height: f32,
    disabled: bool,
    tab_index: u16,
};
/// Draw normal children in the clipped slot. Do not retain the slot or its text.
/// The caller applies `disabled` and `tab_index` to interactive children.
pub const CustomRenderer = struct {
    draw: *const fn (*const CustomRenderer, *Context, CustomBlock, CustomSlot) context.Error!void,
};

pub const Block = union(enum) {
    paragraph: Inline,
    heading: struct { level: Heading, text: Inline },
    quote: Inline,
    list: []const Item,
    code: Code,
    image: image.ImageOptions,
    custom: CustomBlock,
};

/// Inspect a caller-decoded block without a UI context. Null lets the next parser try.
/// Borrowed text in the result must remain valid until the view has drawn it.
pub const BlockParser = *const fn (Block) ?CustomBlock;

/// Apply registered parsers in order before rendering. The first match replaces the block.
/// With no match, or if the block is already custom, pass it through unchanged.
/// The caller owns Markdown decoding and can keep the returned block across frames.
pub fn parse_block(block: Block, parsers: []const BlockParser) ParseError!Block {
    if (parsers.len > BLOCK_PARSERS_MAX) return error.TextViewLimit;
    if (block == .custom) return block;
    for (parsers) |parser| {
        if (parser(block)) |custom| {
            try validate_custom(custom);
            return .{ .custom = custom };
        }
    }
    return block;
}

pub const TextViewOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// Layout width in the current frame's unit, before block insets.
    width: f32,
    clamp_lines: ?u16 = null,
    /// Optional caller-supplied effect for streamed inline text.
    shine: ?command.Sweep = null,
    /// Replace the language and Copy header with caller content, scoped to each code block.
    code_actions: ?CodeActions = null,
    /// Borrowed for this call. Without a renderer the block shows its fallback text.
    custom_renderer: ?*const CustomRenderer = null,
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Result = struct {
    /// A borrowed target. The view never opens a URL itself.
    link: ?[]const u8 = null,
    /// The first custom action to fire this frame, indexed in the input blocks.
    code_action: ?CodeActivation = null,
    clamped: bool = false,
};

/// Render already-parsed blocks. Code blocks have a Copy action by default.
pub fn text_view(
    ctx: *Context,
    src: std.lang.SourceLocation,
    blocks: []const Block,
    options: TextViewOptions,
) Error!Result {
    return draw(ctx, src, blocks, options, null, &.{}, "");
}

/// Add read-only selection and Copy. Byte offsets count the source text, with one LF
/// between text blocks and list items. Soft wraps add no bytes. Images, custom blocks,
/// list markers and code headers add none. Reset selection if the source changes identity.
pub fn text_view_selectable(
    ctx: *Context,
    src: std.lang.SourceLocation,
    blocks: []const Block,
    selection: *Selection,
    options: TextViewOptions,
) Error!Result {
    if (blocks.len > BLOCKS_MAX) return error.TextViewLimit;
    var bytes: [TEXT_BYTES_MAX]u8 = undefined;
    var offsets: [BLOCKS_MAX]u32 = undefined;
    const source = try selection_source(blocks, &bytes, offsets[0..blocks.len]);
    return draw(ctx, src, blocks, options, selection, offsets[0..blocks.len], source);
}

fn selection_source(
    blocks: []const Block,
    buffer: []u8,
    offsets: []u32,
) Error![]const u8 {
    var bytes: std.ArrayList(u8) = .initBuffer(buffer);
    for (blocks, offsets) |block, *offset| {
        offset.* = @intCast(bytes.items.len);
        switch (block) {
            .paragraph, .quote => |inline_text| try source_add(&bytes, inline_text.text),
            .heading => |heading| try source_add(&bytes, heading.text.text),
            .code => |code| try source_add(&bytes, code.text),
            .list => |items| {
                if (items.len > ITEMS_MAX) return error.TextViewLimit;
                for (items) |item| try source_add(&bytes, item.text.text);
            },
            .image, .custom => {},
        }
    }
    return if (bytes.items.len == 0) "" else bytes.items[0 .. bytes.items.len - 1];
}

fn source_add(bytes: *std.ArrayList(u8), value: []const u8) Error!void {
    if (value.len >= bytes.capacity - bytes.items.len) return error.TextViewLimit;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidTextView;
    bytes.appendSliceAssumeCapacity(value);
    bytes.appendAssumeCapacity('\n');
}

fn draw(
    ctx: *Context,
    src: std.lang.SourceLocation,
    blocks: []const Block,
    options: TextViewOptions,
    selection: ?*Selection,
    offsets: []const u32,
    source: []const u8,
) Error!Result {
    if (blocks.len > BLOCKS_MAX) return error.TextViewLimit;
    if (!std.math.isFinite(options.width) or options.width < 0) return error.InvalidTextView;
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .column,
        .width = .{ .fixed = options.width },
        .gap = .sm,
        .clip_x = true,
        .semantic = .group,
    });
    defer element.box_end(ctx);
    var view: View = .{
        .options = options,
        .remaining = options.clamp_lines orelse LINES_MAX,
        .selection = selection,
    };
    if (selection) |state| {
        view.clicked_link = try state.read(ctx, id, source, options.disabled, options.tab_index);
    }
    for (blocks, 0..) |block, index| {
        if (view.remaining == 0) {
            view.result.clamped = true;
            break;
        }
        if (selection != null) view.source_offset = offsets[index];
        try draw_block(ctx, &view, index, block);
    }
    if (view.result.clamped) _ = try element.label(ctx, @src(), "…", .{ .color = .muted });
    return view.result;
}

const View = struct {
    options: TextViewOptions,
    remaining: u16,
    result: Result = .{},
    selection: ?*Selection = null,
    source_offset: u32 = 0,
    clicked_link: Id = .none,
};

const Face = struct { role: metrics.TextRole = .ui, color: command.ColorToken = .text };

fn draw_block(ctx: *Context, view: *View, index: usize, block: Block) Error!void {
    const inset: metrics.Space = if (block == .code or block == .quote) .sm else .none;
    const width = @max(0, view.options.width - 2 * ctx.metrics.gap(inset));
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .direction = .column,
        .padding_x = inset,
        .padding_y = if (block == .code) .xs else .none,
        .radius = if (block == .code) .inner else .none,
        .fill = if (block == .code) .raised else .none,
        .border = if (block == .quote) .thin else .none,
        .border_sides = .{ .left = block == .quote },
        .overlay_border = true,
        .semantic = if (block == .heading) .heading else .group,
        .accessible_label = if (block == .heading) block.heading.text.text else "",
    });
    defer element.box_end(ctx);
    const block_index: BlockIndex = @fromBackingInt(@as(u16, @intCast(index)));
    switch (block) {
        .paragraph => |inline_text| try draw_inline(ctx, view, inline_text, width, .{}),
        .heading => |heading| try draw_inline(ctx, view, heading.text, width, .{
            .role = switch (heading.level) {
                .h1 => .h1,
                .h2 => .h2,
                .h3 => .h3,
            },
            .color = .strong,
        }),
        .quote => |inline_text| {
            try draw_inline(ctx, view, inline_text, width, .{ .color = .muted });
        },
        .list => |items| {
            if (items.len > ITEMS_MAX) return error.TextViewLimit;
            for (items, 0..) |item, item_index| {
                if (view.remaining == 0) {
                    view.result.clamped = true;
                    break;
                }
                try draw_item(ctx, view, item, item_index, width);
                if (view.selection != null) {
                    view.source_offset += @intCast(item.text.text.len + 1);
                }
            }
        },
        .code => |code| try draw_code(ctx, view, block_index, code, width),
        .custom => |custom| try draw_custom(ctx, view, block_index, custom, width),
        .image => |options| {
            var bounded = options;
            bounded.width = @min(@max(1, width), options.width orelse ctx.metrics.line * 8);
            bounded.disabled = bounded.disabled or view.options.disabled;
            _ = try image.image(ctx, @src(), bounded);
            view.remaining -= 1;
        },
    }
}

fn draw_custom(
    ctx: *Context,
    view: *View,
    index: BlockIndex,
    custom: CustomBlock,
    width: f32,
) Error!void {
    try validate_custom(custom);
    if (custom.lines > view.remaining) {
        view.result.clamped = true;
        view.remaining = 0;
        return;
    }
    const height = @as(f32, @floatFromInt(custom.lines)) * ctx.metrics.line;
    _ = try element.box_begin(ctx, @src(), .{
        .direction = .column,
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .clip_x = true,
        .clip_y = true,
    });
    defer element.box_end(ctx);
    const remaining = view.remaining - custom.lines;
    if (view.options.custom_renderer) |renderer| {
        try renderer.draw(renderer, ctx, custom, .{
            .index = index,
            .width = width,
            .height = height,
            .disabled = view.options.disabled,
            .tab_index = view.options.tab_index,
        });
    } else if (custom.fallback.len != 0) {
        view.remaining = custom.lines;
        try draw_inline(ctx, view, .{ .text = custom.fallback }, width, .{});
    }
    view.remaining = remaining;
}

fn validate_custom(custom: CustomBlock) ParseError!void {
    if (custom.lines == 0) return error.InvalidTextView;
    if (custom.lines > LINES_MAX) return error.TextViewLimit;
    if (custom.fallback.len > TEXT_BYTES_MAX) return error.TextViewLimit;
}

fn draw_item(ctx: *Context, view: *View, item: Item, index: usize, width: f32) Error!void {
    var buffer: [16]u8 = undefined;
    const bullet = switch (item.bullet) {
        .dot => "•",
        .number => |number| std.mem.print(&buffer, "{d}.", .{number}) catch unreachable,
        .task => |done| if (done) "☑" else "☐",
    };
    _ = try element.box_begin(ctx, @src(), .{ .key = .{ .number = index }, .gap = .sm });
    defer element.box_end(ctx);
    _ = try element.label(ctx, @src(), bullet, .{ .color = .muted, .wrap = .none });
    const inset = ctx.text_size(.ui, bullet).width + ctx.metrics.gap(.sm);
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
    defer element.box_end(ctx);
    try draw_inline(ctx, view, item.text, @max(0, width - inset), .{});
}

const Run = struct { span: Span, face: Face };
const RUNS_MAX = SPANS_MAX * 2 + 1;

fn append_run(
    runs: *std.ArrayList(Run),
    start: u32,
    end: u32,
    style: InlineStyle,
    face: Face,
) void {
    if (start == end) return;
    const styled: Face = switch (style) {
        .plain, .emphasis => face,
        .strong => .{ .role = if (face.role == .ui) .bold else face.role, .color = .strong },
        .code => .{ .role = .mono, .color = .accent },
        .highlight => .{ .role = face.role, .color = .warning },
        .link => .{ .role = face.role, .color = .accent },
    };
    runs.appendAssumeCapacity(.{
        .span = .{ .start = start, .end = end, .style = style },
        .face = styled,
    });
}

const PAINT_RANGES_MAX = HIGHLIGHTS_MAX * 2 - 1;
const Paint = struct {
    ranges: []const RangeHighlight,
    index: u32 = 0,
    offset: u32 = 0,
    fade: ?StreamFade = null,
    opacity: ?u8 = null,
};

fn fade_for(bytes: []const u8, fade: ?StreamFade) Error!?StreamFade {
    const value = fade orelse return null;
    if (value.start > bytes.len or !boundary(bytes, value.start)) return error.InvalidTextView;
    return if (value.start == bytes.len) null else value;
}

fn stream_opacity(ctx: *Context, paint: *Paint, fade: StreamFade) u8 {
    if (paint.opacity) |opacity| return opacity;
    if (ctx.reduce_motion or ctx.metrics.unit == .cell or fade.duration_ms == 0) return 255;
    const end_ms = fade.since_ms +| fade.duration_ms;
    if (ctx.now_ms >= end_ms) return 255;
    const tick = animation.anim_step(ctx, @src()).?;
    ctx.wake_at(end_ms, @src());
    const elapsed: f32 = @floatFromInt(tick -| fade.since_ms);
    const duration: f32 = @floatFromInt(fade.duration_ms);
    const part = animation.ease(.out_cubic, elapsed / duration);
    const opacity: u8 = @intFromFloat(@round(part * 255));
    paint.opacity = opacity;
    return opacity;
}

/// Resolve precedence before drawing. The run and line iterators can then walk forward once.
fn paint_ranges(
    bytes: []const u8,
    ranges: []const RangeHighlight,
    out: *[PAINT_RANGES_MAX]RangeHighlight,
) Error![]const RangeHighlight {
    if (ranges.len > HIGHLIGHTS_MAX) return error.TextViewLimit;
    if (ranges.len == 0) return &.{};
    var limits: [HIGHLIGHTS_MAX * 2]u32 = undefined;
    for (ranges, 0..) |range, index| {
        if (range.start >= range.end or range.end > bytes.len) return error.InvalidTextView;
        if (!boundary(bytes, range.start) or !boundary(bytes, range.end)) {
            return error.InvalidTextView;
        }
        limits[index * 2] = range.start;
        limits[index * 2 + 1] = range.end;
    }
    const sorted = limits[0 .. ranges.len * 2];
    std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
    var result: std.ArrayList(RangeHighlight) = .initBuffer(out);
    for (sorted[0 .. sorted.len - 1], sorted[1..]) |start, end| {
        if (start == end) continue;
        for (0..ranges.len) |index| {
            const range = ranges[ranges.len - 1 - index];
            if (start < range.start or end > range.end) continue;
            if (range.fill != .none) {
                if (result.getLastOrNull()) |last| {
                    if (last.end == start and last.fill == range.fill) {
                        result.items[result.items.len - 1].end = end;
                        break;
                    }
                }
                result.appendAssumeCapacity(.{ .start = start, .end = end, .fill = range.fill });
            }
            break;
        }
    }
    return result.items;
}

fn draw_inline(ctx: *Context, view: *View, input: Inline, width: f32, face: Face) Error!void {
    if (input.text.len > TEXT_BYTES_MAX) return error.TextViewLimit;
    var ranges: [PAINT_RANGES_MAX]RangeHighlight = undefined;
    var paint: Paint = .{
        .ranges = try paint_ranges(input.text, input.highlights, &ranges),
        .fade = try fade_for(input.text, input.stream_fade),
    };
    try draw_inline_painted(ctx, view, input, width, face, &paint);
}

fn draw_inline_painted(
    ctx: *Context,
    view: *View,
    input: Inline,
    width: f32,
    face: Face,
    paint: *Paint,
) Error!void {
    if (input.spans.len > SPANS_MAX) return error.TextViewLimit;
    var run_buffer: [RUNS_MAX]Run = undefined;
    var runs: std.ArrayList(Run) = .initBuffer(&run_buffer);
    var from: u32 = 0;
    for (input.spans) |span| {
        if (span.start < from or span.end < span.start or span.end > input.text.len) {
            return error.InvalidTextView;
        }
        if (!boundary(input.text, span.start) or !boundary(input.text, span.end)) {
            return error.InvalidTextView;
        }
        append_run(&runs, from, span.start, .plain, face);
        append_run(&runs, span.start, span.end, span.style, face);
        from = span.end;
    }
    append_run(&runs, from, @intCast(input.text.len), .plain, face);
    var measure_runs: [RUNS_MAX]wrap.Run = undefined;
    for (runs.items, measure_runs[0..runs.items.len]) |run, *measure_run| {
        measure_run.* = .{
            .start = run.span.start,
            .len = run.span.end - run.span.start,
            .role = run.face.role,
        };
    }
    var pieces_buffer: [LINES_MAX]wrap.Piece = undefined;
    var pieces: std.ArrayList(wrap.Piece) = .initBuffer(&pieces_buffer);
    const measure = ctx.measure orelse return error.InvalidTextView;
    wrap.wrap(
        std.mem.Allocator.failing,
        measure,
        input.text,
        measure_runs[0..runs.items.len],
        width,
        &pieces,
    ) catch |err| switch (err) {
        error.OutOfMemory => {
            if (view.options.clamp_lines == null or view.remaining > pieces.items.len) {
                return error.TextViewLimit;
            }
            view.result.clamped = true;
        },
    };
    var links_seen: std.bit_set.Static(RUNS_MAX) = .empty;
    for (pieces.items, 0..) |piece, index| {
        if (view.remaining == 0) {
            view.result.clamped = true;
            break;
        }
        view.remaining -= 1;
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .height_min = ctx.metrics.line,
            .align_y = .center,
        });
        defer element.box_end(ctx);
        for (runs.items, 0..) |run, run_index| {
            const low = @max(piece.start, run.span.start);
            const high = @min(piece.end, run.span.end);
            if (low >= high) continue;
            const tab = !links_seen.isSet(run_index);
            const bounds: wrap.Piece = .{ .start = paint.offset + low, .end = paint.offset + high };
            try draw_run(ctx, view, input.text[low..high], run, run_index, tab, paint, bounds);
            links_seen.set(run_index);
        }
    }
}

fn boundary(bytes: []const u8, at: u32) bool {
    return at == bytes.len or (bytes[at] & 0xc0) != 0x80;
}

fn draw_run(
    ctx: *Context,
    view: *View,
    bytes: []const u8,
    run: Run,
    index: usize,
    tab: bool,
    paint: *Paint,
    bounds: wrap.Piece,
) Error!void {
    const style = run.span.style;
    const link = if (style == .link) style.link else "";
    if (link.len > TEXT_BYTES_MAX) return error.TextViewLimit;
    const key: Key = .{ .number = index };
    var mods: metrics.Modifiers = .{
        .italic = style == .emphasis,
        .underline = link.len != 0,
        .bold = style == .strong,
    };
    var link_id: Id = .none;
    if (link.len != 0) {
        const id = try ctx.make_id(@src(), key);
        link_id = id;
        const hit = try element.interact(ctx, @src(), id, .{
            .disabled = view.options.disabled,
            .tab = if (tab) .stop else null,
            .tab_index = view.options.tab_index,
            .click = view.selection == null,
        });
        mods.bold = hit.ring;
        if (hit.fired() or view.clicked_link == id) view.result.link = link;
        try element.box_open(ctx, id, .{
            .border = if (hit.ring) .focus else .none,
            .border_color = .focus,
            .reserve_border = false,
        });
    }
    defer if (link.len != 0) element.box_end(ctx);
    const color = if (view.selection != null and link.len > 0) .strong else run.face.color;
    try paint_run(ctx, bytes, bounds, paint, view, link_id, .{
        .role = run.face.role,
        .color = if (view.options.disabled) .faint else color,
        .mods = mods,
        .link = if (view.options.disabled) "" else link,
        .wrap = .none,
        .text_width = .advance,
        .shine = view.options.shine,
    });
}

fn paint_run(
    ctx: *Context,
    bytes: []const u8,
    bounds: wrap.Piece,
    paint: *Paint,
    view: *const View,
    link: Id,
    label: element.LabelOptions,
) Error!void {
    std.debug.assert(bytes.len == bounds.end - bounds.start);
    var start = bounds.start;
    for (0..PAINT_RANGES_MAX * 2 + 4) |_| {
        if (start == bounds.end) return;
        var end = bounds.end;
        if (paint.fade) |fade| {
            if (start < fade.start) end = @min(end, fade.start);
        }
        var fill: command.ColorToken = .none;
        if (paint.index < paint.ranges.len) {
            const range = paint.ranges[paint.index];
            if (range.end <= start) {
                paint.index += 1;
                continue;
            }
            if (range.start <= start) {
                end = @min(end, range.end);
                fill = range.fill;
            } else end = @min(end, range.start);
        }
        if (view.selection) |selection| {
            if (!view.options.disabled) {
                const chosen = selection.range();
                const absolute = view.source_offset + start;
                if (chosen.start == chosen.end) {
                    // An empty selection does not split a ligature or kerning pair.
                } else if (absolute < chosen.start) {
                    end = @min(end, chosen.start - view.source_offset);
                } else if (absolute < chosen.end) {
                    end = @min(end, chosen.end - view.source_offset);
                    if (fill == .none) fill = .selection;
                }
            }
        }
        std.debug.assert(start < end);
        var options = label;
        options.key = .{ .number = start };
        if (paint.fade) |fade| {
            if (start >= fade.start) options.opacity = stream_opacity(ctx, paint, fade);
        }
        if (fill != .none) _ = try element.box_begin(ctx, @src(), .{
            .key = options.key,
            .fill = fill,
        });
        defer if (fill != .none) element.box_end(ctx);
        const fragment = bytes[start - bounds.start .. end - bounds.start];
        const id = try element.label(ctx, @src(), fragment, options);
        if (view.selection) |selection| {
            if (!view.options.disabled) try selection.record(id, link, .{
                .start = view.source_offset + start,
                .end = view.source_offset + end,
            }, options.role);
        }
        if (paint.index < paint.ranges.len) {
            if (end == paint.ranges[paint.index].end) paint.index += 1;
        }
        start = end;
    }
    std.debug.assert(start == bounds.end);
}

fn code_header(ctx: *Context, view: *View, block: BlockIndex, code: Code) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .align_x = .end,
        .align_y = .center,
        .gap = .sm,
    });
    defer element.box_end(ctx);
    if (view.options.code_actions) |actions| {
        const action = try actions(ctx, code, .{
            .block = block,
            .disabled = view.options.disabled,
            .tab_index = view.options.tab_index,
        });
        if (action) |id| {
            if (!view.options.disabled and view.result.code_action == null) {
                view.result.code_action = .{ .block = block, .action = id };
            }
        }
        return;
    }
    if (code.language.len != 0) _ = try element.label(ctx, @src(), code.language, .{
        .role = .small,
        .color = .muted,
        .wrap = .none,
    });
    if (try buttons.button(ctx, @src(), "Copy code", .{
        .variant = .subtle,
        .size = .compact,
        .disabled = view.options.disabled,
        .tab_index = view.options.tab_index,
    })) try ctx.copy(code.text);
}

fn draw_code(ctx: *Context, view: *View, block: BlockIndex, code: Code, width: f32) Error!void {
    if (code.text.len > TEXT_BYTES_MAX or code.language.len > TEXT_BYTES_MAX) {
        return error.TextViewLimit;
    }
    var ranges: [PAINT_RANGES_MAX]RangeHighlight = undefined;
    var paint: Paint = .{
        .ranges = try paint_ranges(code.text, code.highlights, &ranges),
        .fade = try fade_for(code.text, code.stream_fade),
    };
    try code_header(ctx, view, block, code);
    var lines = std.mem.splitScalar(u8, code.text, '\n');
    for (0..LINES_MAX + 1) |index| {
        const line = lines.next() orelse break;
        if (view.remaining == 0) {
            view.result.clamped = true;
            break;
        }
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .direction = .column,
        });
        defer element.box_end(ctx);
        try draw_inline_painted(ctx, view, .{ .text = line }, width, .{ .role = .mono }, &paint);
        paint.offset += @as(u32, @intCast(line.len)) + 1;
    }
}
