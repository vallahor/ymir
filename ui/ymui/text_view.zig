//! Read-only rich text. The caller owns parsing, link policy, and source storage.
const std = @import("std");
const context = @import("context.zig");
const command = @import("command.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const wrap = @import("text_wrap.zig");
const buttons = @import("buttons.zig");
const image = @import("image.zig");
const Key = @import("id.zig").Key;
const Context = context.Context;

pub const Error = context.Error || error{ TextViewLimit, InvalidTextView };
pub const BLOCKS_MAX = 256;
pub const ITEMS_MAX = 128;
pub const SPANS_MAX = 128;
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
pub const Inline = struct {
    /// One logical line. Ordered, non-overlapping spans override the default style;
    /// gaps are plain text. For a hard line break, use a separate block.
    text: []const u8,
    spans: []const Span = &.{},
};
pub const Heading = enum { h1, h2, h3 };
pub const Bullet = union(enum) { dot, number: u32, task: bool };
pub const Item = struct { text: Inline, bullet: Bullet = .dot };
pub const Code = struct { text: []const u8, language: []const u8 = "" };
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

pub const Block = union(enum) {
    paragraph: Inline,
    heading: struct { level: Heading, text: Inline },
    quote: Inline,
    list: []const Item,
    code: Code,
    image: image.ImageOptions,
};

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
/// Drag selection across styled runs is not provided here.
pub fn text_view(
    ctx: *Context,
    src: std.lang.SourceLocation,
    blocks: []const Block,
    options: TextViewOptions,
) Error!Result {
    if (blocks.len > BLOCKS_MAX) return error.TextViewLimit;
    if (!std.math.isFinite(options.width) or options.width < 0) return error.InvalidTextView;
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .direction = .column,
        .width = .{ .fixed = options.width },
        .gap = .sm,
        .clip_x = true,
        .semantic = .group,
    });
    defer element.box_end(ctx);
    var view: View = .{ .options = options, .remaining = options.clamp_lines orelse LINES_MAX };
    for (blocks, 0..) |block, index| {
        if (view.remaining == 0) {
            view.result.clamped = true;
            break;
        }
        try draw_block(ctx, &view, index, block);
    }
    if (view.result.clamped) _ = try element.label(ctx, @src(), "…", .{ .color = .muted });
    return view.result;
}

const View = struct {
    options: TextViewOptions,
    remaining: u16,
    result: Result = .{},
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
            }
        },
        .code => |code| {
            const block_index: BlockIndex = @fromBackingInt(@as(u16, @intCast(index)));
            try draw_code(ctx, view, block_index, code, width);
        },
        .image => |options| {
            var bounded = options;
            bounded.width = @min(@max(1, width), options.width orelse ctx.metrics.line * 8);
            bounded.disabled = bounded.disabled or view.options.disabled;
            _ = try image.image(ctx, @src(), bounded);
            view.remaining -= 1;
        },
    }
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

fn draw_inline(ctx: *Context, view: *View, input: Inline, width: f32, face: Face) Error!void {
    if (input.text.len > TEXT_BYTES_MAX or input.spans.len > SPANS_MAX) return error.TextViewLimit;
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
            try draw_run(ctx, view, input.text[low..high], run, run_index, tab);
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
    if (link.len != 0) {
        const id = try ctx.make_id(@src(), key);
        const hit = try element.interact(ctx, @src(), id, .{
            .disabled = view.options.disabled,
            .tab = if (tab) .stop else null,
            .tab_index = view.options.tab_index,
        });
        mods.bold = hit.ring;
        if (hit.fired()) view.result.link = link;
        try element.box_open(ctx, id, .{
            .border = if (hit.ring) .focus else .none,
            .border_color = .focus,
            .reserve_border = false,
        });
    }
    defer if (link.len != 0) element.box_end(ctx);
    _ = try element.label(ctx, @src(), bytes, .{
        .key = key,
        .role = run.face.role,
        .color = if (view.options.disabled) .faint else run.face.color,
        .mods = mods,
        .link = if (view.options.disabled) "" else link,
        .wrap = .none,
        .text_width = .advance,
        .shine = view.options.shine,
    });
}

fn code_header(ctx: *Context, view: *View, block: BlockIndex, code: Code) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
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
        try draw_inline(ctx, view, .{ .text = line }, width, .{ .role = .mono });
    }
}
