//! Markdown: shared kit renderer for chat replies, thinking bodies, documents and dialogs.
//! Parses with `ymui.markdown` (single parser) and renders blocks, inline spans, code fences
//! with kit `Clipboard`, aligned tables, links and selection hooks with zero per-frame
//! allocations.

const std = @import("std");
const command = @import("ymui").command;
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const markdown = @import("ymui").markdown;
const metrics = @import("ymui").metrics;
const scroll_file = @import("ymui").scroll;
const selection = @import("ymui").selection;
const text_wrap = @import("ymui").text_wrap;
const themes = @import("ymui").themes;
const tooltip = @import("../overlays/tooltip.zig");
const Clipboard = @import("../controls/clipboard.zig");
const Gap = @import("../controls/gap.zig");
const IconButton = @import("../controls/icon_button.zig");
const OverlayBar = @import("../overlays/overlay_bar.zig");
const ScriptCard = @import("script_card.zig");

const assert = std.debug.assert;
const ColorToken = command.ColorToken;
const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const FileIcon = command.FileIcon;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const TextRole = metrics.TextRole;
const Window = elements.Window;
const div = elements.div;
const rich = metrics.RichText;

pub const DEFAULT_TAG = "kit_markdown";
pub const BLOCKS_MAX: u32 = 512;
pub const FENCE_LINES_MAX: u32 = 512;
pub const TABLE_ROWS_MAX: u32 = 128;
pub const INLINE_SPANS_MAX: u32 = 1024;
pub const PATH_SPANS_MAX: usize = 64;
pub const INLINE_RUNS_MAX: usize = 256;
pub const INLINE_CHIPS_MAX: usize = 32;
pub const PathMask = std.bit_set.Static(INLINE_SPANS_MAX);
pub const CODE_PARTS_MAX: u32 = 64;
pub const LINE_BYTES_MAX: usize = 1024;
pub const MARKS_MAX: usize = 64;
const LABEL_TABS_MAX: u32 = 64;

/// Display mode of a Markdown view. `.document` adds document page insets for file previews.
pub const Mode = enum(u8) {
    chat,
    document,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = DEFAULT_TAG,
    mode: Mode = .chat,
    color: ColorToken = .text,
    heading_color: ColorToken = .strong,
    fence_copy: bool = true,
    wrap_lines: bool = false,
    width: f32 = 0,
    max_blocks: u32 = BLOCKS_MAX,
};

pub const MarkSpan = struct {
    start: u32,
    end: u32,
};

/// Search hits, pulse and pointer selection ranges inside one source buffer.
pub const TextMarks = struct {
    hits: []const MarkSpan = &.{},
    current: ?u32 = null,
    body: []const u8 = "",
    pulse: ?MarkSpan = null,
    selected: ?MarkSpan = null,

    fn before_text(offset: usize, hit: MarkSpan) bool {
        return hit.end <= offset;
    }

    pub fn label(
        marks: TextMarks,
        ctx: *Context,
        src: SourceLocation,
        bytes: []const u8,
        options: element.LabelOptions,
    ) Error!void {
        _ = try marks.label_id(ctx, src, bytes, options);
    }

    /// The label's box. Marks are painted under the text and never divide it.
    pub fn label_id(
        marks: TextMarks,
        ctx: *Context,
        src: SourceLocation,
        bytes: []const u8,
        options: element.LabelOptions,
    ) Error!Id {
        var pulse_buf: [1]MarkSpan = undefined;
        var hits = marks.hits;
        var current = marks.current;
        if (hits.len == 0) {
            if (marks.pulse) |hit| {
                pulse_buf[0] = hit;
                hits = &pulse_buf;
                current = 0;
            }
        }
        const body_start = @intFromPtr(marks.body.ptr);
        const inside = bytes.len > 0 and marks.body.len > 0 and
            @intFromPtr(bytes.ptr) >= body_start and
            @intFromPtr(bytes.ptr) + bytes.len <= body_start + marks.body.len;
        if (!inside or (hits.len == 0 and marks.selected == null)) {
            return element.label(ctx, src, bytes, options);
        }
        const base = bytes.ptr - marks.body.ptr;
        var select_lo: usize = 0;
        var select_hi: usize = 0;
        if (marks.selected) |span| {
            if (span.start < base + bytes.len and span.end > base) {
                select_lo = @max(span.start, base) - base;
                select_hi = @min(span.end, base + bytes.len) - base;
            }
        }
        const first = std.sort.partitionPoint(MarkSpan, hits, base, before_text);
        const hit_here = first < hits.len and hits[first].start < base + bytes.len;
        if (!hit_here and select_lo >= select_hi) {
            return element.label(ctx, src, bytes, options);
        }
        var list: command.TextMarkList = .{};
        list.add(select_lo, select_hi, .text_selection);
        for (hits[first..], first..) |hit, i| {
            if (hit.start >= base + bytes.len) break;
            const active = if (current) |cur| cur == i else false;
            list.add(
                hit.start -| base,
                @min(bytes.len, hit.end - base),
                if (active) .text_selection else .selection,
            );
        }
        var marked = options;
        marked.marks = list.slice();
        if (hit_here and marks.hits.len == 0) marked.tag = "ask_pulse";
        return element.label(ctx, src, bytes, marked);
    }
};

pub const CodeSpan = struct {
    start: u32,
    len: u32,
    role: command.CodeRole,
};

pub const DrawnRun = struct {
    id: Id,
    start: u32,
    len: u32,
    role: TextRole,
};

/// Selection runs, skip chips and link clicks collected while drawing one inline sequence.
pub const InlineEvents = struct {
    runs: [INLINE_RUNS_MAX]DrawnRun = undefined,
    run_count: u16 = 0,
    skip_chips: [INLINE_CHIPS_MAX]Id = undefined,
    skip_count: u8 = 0,
    clicked_url: ?markdown.WebUrl = null,
    clicked_chip_id: Id = .none,
    clicked_chip_text: []const u8 = "",

    pub fn add_run(events: *InlineEvents, id: Id, start: u32, len: u32, role: TextRole) void {
        if (events.run_count >= INLINE_RUNS_MAX) return;
        events.runs[events.run_count] = .{ .id = id, .start = start, .len = len, .role = role };
        events.run_count += 1;
    }

    pub fn add_skip(events: *InlineEvents, id: Id) void {
        if (events.skip_count >= INLINE_CHIPS_MAX) return;
        events.skip_chips[events.skip_count] = id;
        events.skip_count += 1;
    }
};

/// Context for link click clipping, file-chip masks and byte-offset selection runs.
pub const LinkOptions = struct {
    row_hash: u64 = 0,
    body_base: usize = 0,
    list_clip: Id = .none,
    column_clip: Id = .none,
    record_runs: bool = false,
    /// Unescape `\|` to `|` inside table cells (GFM table rule).
    unescape_pipes: bool = false,
    /// Null: every `.path` span is a file chip. Otherwise bit `span_index` enables it.
    file_chip_mask: ?PathMask = null,
};

pub const PathSpan = struct {
    index: u16,
    text: []const u8,
};

pub const FenceAction = enum(u8) {
    none,
    toggle_wrap,
    run,
};

pub const TableCopyFormat = enum(u8) {
    none,
    csv,
    markdown,
};

pub const Scope = struct {
    tree: elements.Tree,

    pub fn end(scope: Scope, ctx: *Context) void {
        scope.tree.end(ctx);
    }
};

pub const DrawResult = struct {
    clicked_url: ?markdown.WebUrl = null,
    clicked_path: ?markdown.SourceTarget = null,
};

const MarkdownSlot = struct {
    source: []const u8,
    options: Options,
};

/// Element API constructor: draws `source` as Markdown in an element tree with zero allocations.
pub fn new(source: []const u8) Element {
    return with_options(source, .{});
}

/// Element API constructor with explicit `options`.
pub fn with_options(source: []const u8, options: Options) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(MarkdownSlot, .{
        .source = source,
        .options = options,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).tag(options.tag);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(MarkdownSlot, window.widget_of(node).data);
    var opts = slot.options;
    opts.key = .{ .number = @backingInt(id) };
    if (meta.tag.len > 0) opts.tag = meta.tag;
    _ = try draw(ctx, @src(), slot.source, opts);
}

/// Opens the Markdown body container with `tag` (used by chat replies and standalone `draw`).
pub fn begin_body(ctx: *Context, id: Id, tag: []const u8) Error!Scope {
    const open = elements.open(ctx);
    const box = div().with_id(id).tag(tag).flex_col().w(.{ .percent = 1 });
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

pub fn rich_scale(ctx: *const Context) f32 {
    return ctx.metrics.line / 20;
}

pub fn heading_role(level: u8) TextRole {
    return switch (level) {
        1 => .h1,
        2 => .h2,
        else => .h3,
    };
}

pub fn bullet_of(item: markdown.ListItem, buffer: *[16]u8) []const u8 {
    const marker = switch (item.task) {
        .open => "☐",
        .done => "☑",
        .none => if (item.ordered()) item.marker else "•",
    };
    return std.mem.print(buffer, "{s} ", .{marker}) catch unreachable;
}

pub fn file_icon(kind: FileIcon) Element {
    return components.Icon.file(kind).text_color(.muted).icon_size(.normal);
}

pub fn file_icon_of(path: []const u8) Element {
    return file_icon(FileIcon.from_path(path));
}

/// Info strings start with a language name. Common short names are file extensions.
pub fn fence_icon(info: []const u8) FileIcon {
    const lang = info[0 .. std.mem.findAny(u8, info, " \t") orelse info.len];
    var extension: [32]u8 = undefined;
    if (lang.len == 0 or lang.len >= extension.len) return .default;
    extension[0] = '.';
    std.ascii.lowerString(extension[1 .. lang.len + 1], lang);
    const lower_lang = extension[1 .. lang.len + 1];
    if (std.meta.stringToEnum(FileIcon, lower_lang)) |icon| return icon;
    const aliases = comptime std.StaticStringMap(FileIcon).initComptime(.{
        .{ "c#", .csharp }, .{ "bash", .shell }, .{ "shellscript", .shell },
    });
    return aliases.get(lower_lang) orelse FileIcon.from_path(extension[0 .. lower_lang.len + 1]);
}

pub fn rule_element(ctx: *const Context) Element {
    const thickness: f32 = @floatFromInt(ctx.metrics.border(.thin));
    return div().w(.grow).h(.{ .fixed = thickness }).border(.thin)
        .border_sides(.{ .left = false, .right = false, .bottom = false });
}

pub fn task_box(ctx: *const Context, task: markdown.Task) Element {
    assert(task != .none);
    const check_icon: command.Icon = .check;
    const side = check_icon.side(&ctx.metrics);
    const done = task == .done;
    const check: Element = if (done)
        elements.text(check_icon.glyph()).icon(check_icon).text_color(.background)
            .whitespace_nowrap()
    else
        .none;
    return div().w(.{ .fixed = side }).h(.{ .fixed = side }).justify_center().items_center()
        .bg(if (done) .accent else .surface).border(if (done) .none else .thin)
        .border_color(.muted).rounded(.inner)
        .child(check);
}

pub fn blank(ctx: *Context, comptime src: SourceLocation, sample: []const u8) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(src).w(.{ .fixed = ctx.text_size(.ui, sample).width })
        .h(.{ .fixed = ctx.metrics.line }));
}

/// Collects whole `.path` spans in `bytes[from..to]` so a caller can check a file cache and
/// build `LinkOptions.file_chip_mask` without storing callbacks or pointers.
pub fn collect_paths(
    bytes: []const u8,
    from: u32,
    to: u32,
    out: *[PATH_SPANS_MAX]PathSpan,
) u8 {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var found: u8 = 0;
    while (parts.next()) |span| {
        count += 1;
        if (count >= INLINE_SPANS_MAX or found >= PATH_SPANS_MAX) break;
        const span_end = span.start + span.len;
        if (span.start >= to) break;
        const shown_start = @max(span.start, from);
        const shown_end = @min(span_end, to);
        if (shown_start >= shown_end) continue;
        if (span.kind == .path and span.start >= from and span_end <= to) {
            out[found] = .{
                .index = @intCast(count - 1),
                .text = bytes[shown_start..shown_end],
            };
            found += 1;
        }
    }
    return found;
}

pub fn draw_rule(ctx: *Context) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, rule_element(ctx));
}

pub fn draw_heading(
    ctx: *Context,
    content: []const u8,
    level: u8,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    try draw_heading_span(
        ctx,
        content,
        0,
        @intCast(content.len),
        level,
        color,
        marks,
        link_opts,
        events,
    );
}

pub fn draw_heading_span(
    ctx: *Context,
    bytes: []const u8,
    from: u32,
    to: u32,
    level: u8,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    const role = heading_role(level);
    var probe: markdown.Inline = .init(bytes);
    const first_span = probe.next();
    const is_plain = first_span == null or
        (first_span.?.kind == .text and
            first_span.?.start == 0 and
            first_span.?.len == bytes.len and
            probe.next() == null);
    if (is_plain) {
        const options: element.LabelOptions = .{
            .role = role,
            .color = color,
            .wrap = .none,
        };
        try emit_label(ctx, @src(), marks, link_opts, events, bytes[from..to], options);
        return;
    }
    try draw_inline_role(ctx, bytes, from, to, role, color, marks, link_opts, events);
}

pub fn draw_quote(
    ctx: *Context,
    part: []const u8,
    from: u32,
    to: u32,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, elements.text("│ ").text_color(.faint).whitespace_nowrap());
    }
    try draw_inline(ctx, part, from, to, color, marks, link_opts, events);
}

pub fn draw_list_item(
    ctx: *Context,
    item: markdown.ListItem,
    continued: bool,
    from: u32,
    to: u32,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    if (item.indent.len > 0) {
        try blank(ctx, @src(), markdown.clip_utf8(item.indent, LINE_BYTES_MAX));
    }
    var buffer: [16]u8 = undefined;
    const bullet = bullet_of(item, &buffer);
    if (ctx.metrics.unit == .pixel) {
        const scale = rich_scale(ctx);
        const trimmed = std.mem.trimEnd(u8, bullet, " ");
        var tree = elements.open(ctx);
        defer tree.close();
        const mark: Element = if (continued) .none else switch (item.task) {
            .open, .done => task_box(ctx, item.task),
            .none => elements.text(trimmed).text_color(.muted).whitespace_nowrap().advance_width(),
        };
        try tree.lower(ctx, div().w(.{ .fixed = rich.LIST_INDENT * scale }).h(.grow)
            .items_center().child(Gap.w(rich.LIST_MARK_X * scale)).child(mark));
    } else if (continued) {
        try blank(ctx, @src(), bullet);
    } else {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, elements.text(bullet).text_color(.accent_text).whitespace_nowrap());
    }
    try draw_inline(
        ctx,
        item.content,
        from,
        to,
        if (item.task == .done) .muted else color,
        marks,
        link_opts,
        events,
    );
}

/// Draws inline Markdown spans in `bytes[from..to]` side by side: plain text, bold, italic,
/// strikethrough, inline code chips, file path chips and clickable web links.
pub fn draw_inline(
    ctx: *Context,
    bytes: []const u8,
    from: u32,
    to: u32,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    try draw_inline_role(ctx, bytes, from, to, .ui, color, marks, link_opts, events);
}

pub fn draw_inline_role(
    ctx: *Context,
    bytes: []const u8,
    from: u32,
    to: u32,
    base_role: TextRole,
    color: ColorToken,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
) Error!void {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        count += 1;
        var options: element.LabelOptions = .{
            .key = .{ .number = count },
            .role = base_role,
            .color = color,
            .wrap = .none,
            .text_width = .advance,
        };
        const last = count == INLINE_SPANS_MAX;
        const span_start = if (last) start else span.start;
        const span_end: u32 = if (last) @intCast(bytes.len) else span.start + span.len;
        if (span_start >= to) return;
        const shown_start = @max(span_start, from);
        const shown_end = @min(span_end, to);
        if (shown_start >= shown_end) {
            if (last) return;
            continue;
        }
        const shown = bytes[shown_start..shown_end];
        if (last) {
            try emit_label(ctx, @src(), marks, link_opts, events, shown, options);
            return;
        }
        switch (span.kind) {
            .text => if (std.mem.trimStart(u8, shown, " ").len == 0) {
                const selected = marks_selected(marks, shown);
                var tree = elements.open(ctx);
                defer tree.close();
                const space_h = if (base_role == .ui)
                    ctx.metrics.line
                else
                    ctx.text_size(base_role, " ").height;
                var space_box = div().key(count).w(.{ .fixed = ctx.text_advance(base_role, shown) })
                    .h(.{ .fixed = space_h });
                if (selected) space_box = space_box.bg(.text_selection);
                record_run(link_opts, events, try tree.lower_id(ctx, space_box), shown, base_role);
                continue;
            },
            .code, .path => {
                const whole = span.start >= from and span_end <= to;
                const mask_ok = if (link_opts.file_chip_mask) |mask|
                    mask.isSet(count - 1)
                else
                    true;
                const file = span.kind == .path and whole and mask_ok;
                const chip = try chip_begin(ctx, count, file);
                const pixels = ctx.metrics.unit == .pixel;
                const pad: f32 = if (file) rich.FILE_PAD else rich.CODE_PAD;
                if (pixels) try Gap.put_w(ctx, @src(), pad * rich_scale(ctx));
                if (file and pixels) {
                    const slot = rich.FILE_ICON_SLOT * rich_scale(ctx);
                    {
                        var tree = elements.open(ctx);
                        defer tree.close();
                        try tree.lower(ctx, div().w(.{ .fixed = slot }).child(file_icon_of(shown)));
                    }
                    try handle_file_chip(ctx, chip.id, shown, events);
                } else if (file) {
                    var tree = elements.open(ctx);
                    defer tree.close();
                    try tree.lower(ctx, file_icon_of(shown));
                }
                options.role = if (file) .ui else .mono;
                const display = if (file) std.fs.path.basenamePosix(shown) else shown;
                try emit_label(ctx, @src(), marks, link_opts, events, display, options);
                if (pixels) try Gap.put_w(ctx, @src(), pad * rich_scale(ctx));
                chip.box.end(ctx);
                continue;
            },
            .italic => options.mods.italic = true,
            .strike => options.mods.strike = true,
            .bold => {
                if (base_role == .ui) options.role = .bold;
                if (color == .text) options.color = .strong;
            },
            .link => {
                if (base_role == .ui and span.bold) options.role = .bold;
                if (color == .text or base_role != .ui) options.color = .accent_text;
                options.mods = .{ .underline = true };
                const image = span.start >= 2 and bytes[span.start - 2] == '!';
                const whole = span.start >= from and span_end <= to;
                if (whole and ctx.metrics.unit == .pixel) if (parts.file_link(span)) |target| {
                    options.role = .ui;
                    options.color = color;
                    options.mods = .{};
                    const chip = try chip_begin(ctx, count, true);
                    const scale = rich_scale(ctx);
                    try Gap.put_w(ctx, @src(), rich.FILE_PAD * scale);
                    {
                        const source = markdown.SourceTarget.parse(target);
                        const path = if (source) |found| found.path else target;
                        var tree = elements.open(ctx);
                        defer tree.close();
                        try tree.lower(ctx, div().w(.{ .fixed = rich.FILE_ICON_SLOT * scale })
                            .child(file_icon_of(path)));
                    }
                    try handle_file_chip(ctx, chip.id, target, events);
                    try emit_label(ctx, @src(), marks, link_opts, events, shown, options);
                    try Gap.put_w(ctx, @src(), rich.FILE_PAD * scale);
                    chip.box.end(ctx);
                    continue;
                };
                if (!image) {
                    const raw_url = parts.url(span);
                    if (markdown.WebUrl.parse(raw_url)) |url| {
                        options.link = url.bytes;
                        if (ctx.metrics.unit == .pixel) {
                            try draw_link(ctx, link_opts, events, shown, .{ .web = url }, options);
                            continue;
                        }
                    } else if (parts.file_link(span)) |target| {
                        if (ctx.metrics.unit == .pixel) {
                            try draw_link(
                                ctx,
                                link_opts,
                                events,
                                shown,
                                .{ .file = target },
                                options,
                            );
                            continue;
                        }
                    }
                }
            },
        }
        const body = if (ctx.metrics.unit == .pixel and span.kind == .text)
            std.mem.trimEnd(u8, shown, " ")
        else
            shown;
        try emit_label(ctx, @src(), marks, link_opts, events, body, options);
        if (body.len < shown.len) {
            const tail = shown[body.len..];
            const selected = marks_selected(marks, tail);
            var tree = elements.open(ctx);
            defer tree.close();
            const rest = ctx.text_advance(base_role, tail);
            const space_h = if (base_role == .ui)
                ctx.metrics.line
            else
                ctx.text_size(base_role, " ").height;
            var box = div().key(count).w(.{ .fixed = rest });
            if (selected) box = box.h(.{ .fixed = space_h }).bg(.text_selection);
            const id = try tree.lower_id(ctx, box);
            record_run(link_opts, events, id, tail, base_role);
        }
    }
}

fn marks_selected(marks: TextMarks, slice: []const u8) bool {
    const span = marks.selected orelse return false;
    if (slice.len == 0 or marks.body.len == 0) return false;
    const body_lo = @intFromPtr(marks.body.ptr);
    const body_hi = body_lo + marks.body.len;
    const addr = @intFromPtr(slice.ptr);
    if (addr < body_lo or addr + slice.len > body_hi) return false;
    const base = addr - body_lo;
    return span.start < base + slice.len and span.end > base;
}

fn record_run(
    link_opts: LinkOptions,
    events: *InlineEvents,
    id: Id,
    shown: []const u8,
    role: TextRole,
) void {
    if (!link_opts.record_runs or shown.len == 0) return;
    const addr = @intFromPtr(shown.ptr);
    if (addr < link_opts.body_base) return;
    const start: u32 = @intCast(addr - link_opts.body_base);
    events.add_run(id, start, @intCast(shown.len), role);
}

fn emit_label(
    ctx: *Context,
    src: SourceLocation,
    marks: TextMarks,
    link_opts: LinkOptions,
    events: *InlineEvents,
    shown: []const u8,
    options: element.LabelOptions,
) Error!void {
    if (link_opts.unescape_pipes and std.mem.find(u8, shown, "\\|") != null) {
        var inner_opts = link_opts;
        inner_opts.unescape_pipes = false;
        const base: usize = switch (options.key) {
            .number => |number| number * (2 * LABEL_TABS_MAX + 2),
            else => 0,
        };
        var part = options;
        var pieces: markdown.UnescapedPipeSlices = .{ .text = shown };
        var index: usize = 0;
        while (pieces.next()) |piece| : (index += 1) {
            part.key = .{ .number = base + index };
            try emit_label(ctx, src, marks, inner_opts, events, piece, part);
        }
        return;
    }
    if (std.mem.findScalar(u8, shown, '\t') == null) {
        const id = try marks.label_id(ctx, src, shown, options);
        record_run(link_opts, events, id, shown, options.role);
        return;
    }
    const base: usize = switch (options.key) {
        .number => |number| number * (2 * LABEL_TABS_MAX + 2),
        else => 0,
    };
    var part = options;
    var rest = shown;
    var index: usize = 0;
    for (0..LABEL_TABS_MAX) |_| {
        const tab = std.mem.findScalar(u8, rest, '\t') orelse break;
        if (tab > 0) {
            part.key = .{ .number = base + index };
            const id = try marks.label_id(ctx, src, rest[0..tab], part);
            record_run(link_opts, events, id, rest[0..tab], options.role);
        }
        var end = tab;
        while (end < rest.len and rest[end] == '\t') end += 1;
        const columns: f32 = @floatFromInt((end - tab) * rich.TAB_COLUMNS);
        var tree = elements.open(ctx);
        defer tree.close();
        const tab_width = columns * ctx.text_advance(options.role, " ");
        var tab_box = div().key(base + index + 1).w(.{ .fixed = tab_width })
            .h(.{ .fixed = ctx.metrics.line }).at(@src());
        if (marks_selected(marks, rest[tab..end])) tab_box = tab_box.bg(.text_selection);
        const tab_id = try tree.lower_id(ctx, tab_box);
        record_run(link_opts, events, tab_id, rest[tab..end], options.role);
        index += 2;
        rest = rest[end..];
    }
    if (rest.len == 0) return;
    part.key = .{ .number = base + index };
    const id = try marks.label_id(ctx, src, rest, part);
    record_run(link_opts, events, id, rest, options.role);
}

fn handle_file_chip(
    ctx: *Context,
    chip: Id,
    text: []const u8,
    events: *InlineEvents,
) Error!void {
    // A `file://` URL with escapes has no plain path here; the click decodes it.
    const source = markdown.SourceTarget.parse(text);
    if (source == null and !markdown.SourceTarget.is_file_url(text)) return;
    events.add_skip(chip);
    const tip = if (source) |found| found.path else text;
    try tooltip.Tooltip.new(chip).text(tip).side(.above).show(ctx);
    const target = ctx.target_of(chip) orelse return;
    if (!element.clicked(ctx, @src(), target)) return;
    events.clicked_chip_id = chip;
    events.clicked_chip_text = text;
}

const LinkTarget = union(enum) {
    web: markdown.WebUrl,
    file: []const u8,

    fn raw_bytes(target: LinkTarget) []const u8 {
        return switch (target) {
            .web => |url| url.bytes,
            .file => |raw| raw,
        };
    }
};

fn draw_link(
    ctx: *Context,
    link_opts: LinkOptions,
    events: *InlineEvents,
    shown: []const u8,
    link_target: LinkTarget,
    options: element.LabelOptions,
) Error!void {
    const hash = std.hash.Wyhash.hash;
    const addr = @intFromPtr(shown.ptr);
    const offset: u32 = if (addr >= link_opts.body_base)
        @intCast(addr - link_opts.body_base)
    else
        0;
    const key = hash(
        hash(hash(link_opts.row_hash, std.mem.asBytes(&offset)), shown),
        link_target.raw_bytes(),
    );
    var tree = elements.open(ctx);
    defer tree.close();
    const id = try tree.lower_id(ctx, div().key(key).child(elements.label(shown, options)));
    record_run(link_opts, events, id, shown, options.role);
    events.add_skip(id);
    var target = ctx.target_of(id) orelse return;
    if (link_opts.list_clip != .none) {
        target.clip = ctx.box_of(link_opts.list_clip) orelse return;
    }
    if (link_opts.column_clip != .none) {
        const column = ctx.box_of(link_opts.column_clip) orelse return;
        const left = @max(column.x, target.box.x);
        const right = @min(column.x + column.width, target.box.x + target.box.width);
        target.box.x = left;
        target.box.width = @max(0, right - left);
    }
    for (ctx.frame_events()) |*event| {
        if (event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .left or ctx.match(event, target, @src()) != .yes) continue;
        switch (mouse.action) {
            .press => ctx.capture_set(id),
            .release => {
                if (ctx.capture != id) continue;
                ctx.capture_release(id);
                if (ctx.match_point(mouse.position, target) == .yes) {
                    switch (link_target) {
                        .web => |url| events.clicked_url = url,
                        .file => |raw| {
                            events.clicked_chip_id = id;
                            events.clicked_chip_text = raw;
                        },
                    }
                }
            },
        }
        ctx.handle(event, @src());
    }
}

const Chip = struct { id: Id, box: elements.Tree };

fn chip_begin(ctx: *Context, count: u32, file: bool) Error!Chip {
    const pixels = ctx.metrics.unit == .pixel;
    const id = try ctx.make_id(@src(), .{ .number = count });
    var tree = elements.open(ctx);
    const box = try tree.begin_free(ctx, div().with_id(id)
        .bg(if (pixels and !file) .text else .raised)
        .rounded(if (pixels) .chip else .round)
        .border(if (pixels and file) .thin else .none)
        .items_center()
        .h(.{ .fixed = if (pixels) ctx.metrics.chat.body_line else ctx.metrics.line })
        .inset_x(0).inset_y(0)
        .paint_inset_y(if (pixels) rich.CHIP_INSET_Y * rich_scale(ctx) else 0)
        .fill_alpha_max(if (pixels and !file) rich.CODE_FILL_ALPHA else 255));
    return .{ .id = id, .box = box };
}

fn span_ends_at_or_before(offset: u32, span: CodeSpan) bool {
    return span.start + span.len <= offset;
}

/// Draws a code line with syntax highlight spans and tab expansion to 4-column stops. Spans of
/// one role with only spaces between them are one label: a row of brackets or operators costs
/// one element of the frame, not one for each token.
pub fn draw_code_line(
    ctx: *Context,
    text: []const u8,
    from: u32,
    offset: u32,
    spans: []const CodeSpan,
    color: ColorToken,
    marks: TextMarks,
) Error!void {
    try draw_code_line_impl(ctx, text, from, offset, spans, color, marks, false);
}

/// Draws a Lua codemode script line using the exact Targino Workbench v2 Lua syntax token palette
/// (`ScriptCard.lua_token_rgba`).
pub fn draw_lua_code_line(
    ctx: *Context,
    text: []const u8,
    from: u32,
    offset: u32,
    spans: []const CodeSpan,
    color: ColorToken,
    marks: TextMarks,
) Error!void {
    try draw_code_line_impl(ctx, text, from, offset, spans, color, marks, true);
}

fn draw_code_line_impl(
    ctx: *Context,
    text: []const u8,
    from: u32,
    offset: u32,
    spans: []const CodeSpan,
    color: ColorToken,
    marks: TextMarks,
    lua_palette: bool,
) Error!void {
    assert(from <= text.len);
    const end = offset + @as(u32, @intCast(text.len));
    var index = std.sort.partitionPoint(CodeSpan, spans, offset, span_ends_at_or_before);
    var position = from;
    var count: u32 = 0;
    while (position < text.len) {
        while (index < spans.len) : (index += 1) {
            if (spans[index].start + spans[index].len > offset + position) break;
        }
        count += 1;
        var options: element.LabelOptions = .{
            .key = .{ .number = count },
            .role = .mono,
            .color = color,
            .wrap = .none,
        };
        if (count == CODE_PARTS_MAX or index == spans.len or spans[index].start >= end) {
            try draw_code_label(ctx, marks, text[position..], options);
            return;
        }
        const span = spans[index];
        const span_start = @max(span.start, offset + position) - offset;
        var span_end = @min(span.start + span.len, end) - offset;
        const gap = text[position..span_start];
        if (std.mem.trimStart(u8, gap, " ").len > 0) {
            try draw_code_label(ctx, marks, gap, options);
            position = span_start;
            continue;
        }
        while (index + 1 < spans.len) : (index += 1) {
            const next = spans[index + 1];
            if (next.role != span.role) break;
            if (next.start < offset + span_end or next.start >= end) break;
            const between = text[span_end .. next.start - offset];
            if (std.mem.trimStart(u8, between, " ").len > 0) break;
            span_end = @min(next.start + next.len, end) - offset;
        }
        assert(span_end <= text.len);
        options.code = span.role;
        if (lua_palette and ctx.metrics.unit == .pixel and span.role != .none) {
            const tok = ScriptCard.lua_token_for_role(span.role);
            if (tok != .plain) {
                options.ink_override = ScriptCard.lua_token_rgba(&ctx.options.theme, tok);
            }
        }
        try draw_code_label(ctx, marks, text[position..span_end], options);
        position = span_end;
    }
}

pub fn draw_code_label(
    ctx: *Context,
    marks: TextMarks,
    text: []const u8,
    options: element.LabelOptions,
) Error!void {
    const base: usize = switch (options.key) {
        .number => |number| number * (2 * LABEL_TABS_MAX + 2),
        else => 0,
    };
    var part = options;
    var rest = text;
    var index: usize = 0;
    for (0..LABEL_TABS_MAX) |_| {
        const tab = std.mem.findScalar(u8, rest, '\t') orelse break;
        if (tab > 0) {
            part.key = .{ .number = base + index };
            try marks.label(ctx, @src(), rest[0..tab], part);
        }
        var end = tab;
        while (end < rest.len and rest[end] == '\t') end += 1;
        const columns: f32 = @floatFromInt((end - tab) * rich.TAB_COLUMNS);
        var tree = elements.open(ctx);
        defer tree.close();
        const tab_width = columns * ctx.text_advance(.mono, " ");
        var tab_box = div().key(base + index + 1).w(.{ .fixed = tab_width }).at(@src());
        if (marks_selected(marks, rest[tab..end])) tab_box = tab_box.h(.grow).bg(.text_selection);
        try tree.lower(ctx, tab_box);
        index += 2;
        rest = rest[end..];
    }
    if (rest.len == 0) return;
    part.key = .{ .number = base + index };
    try marks.label(ctx, @src(), rest, part);
}

/// Opens a borderless code fence card (`tag="markdown_fence"`).
pub fn begin_fence_card(ctx: *Context, id: Id, width: f32) Error!Scope {
    const open = elements.open(ctx);
    const pixels = ctx.metrics.unit == .pixel;
    var box = div().with_id(id).tag("markdown_fence").flex_col()
        .bg(ctx.options.theme.title_fill).rounded(.card)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden();
    if (pixels) {
        const tokens = themes.tokens_of(&ctx.options.theme);
        box = box.border(.thin).border_color(.border)
            .border_override(tokens.border).overlay_border();
    }
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Draws a code fence header lane with file icon or language label, plus hover/focus-within
/// Wrap, Run and kit `Clipboard` Copy buttons.
pub fn draw_fence_header(
    ctx: *Context,
    lane: Id,
    height: f32,
    pad_x: f32,
    icon: FileIcon,
    label_text: []const u8,
    language: []const u8,
    body: []const u8,
    hovered: bool,
    wrapped: bool,
    allow_wrap_run: bool,
    copy_key: Key,
) Error!FenceAction {
    const copy_src = @src();
    const wrap_src = @src();
    const run_src = @src();
    const copy_btn_id = Clipboard.button_id(lane, copy_src, copy_key);
    const copied = Clipboard.is_copied(ctx, lane, copy_src, copy_key);
    const held = ctx.capture != .none and
        (ctx.capture == copy_btn_id or
            ctx.capture == id_file.make(lane, wrap_src, .none) or
            ctx.capture == id_file.make(lane, run_src, .none));
    const focused = ctx.tabs.visible and ctx.focus != .none and
        (ctx.focus == copy_btn_id or
            ctx.focus == id_file.make(lane, wrap_src, .none) or
            ctx.focus == id_file.make(lane, run_src, .none));
    const active = hovered or held or focused;
    var btns = markdown.code_buttons(language, active, copied);
    if (!allow_wrap_run) {
        btns.show_wrap = false;
        btns.show_run = false;
    }

    const lane_open = elements.open(ctx);
    const has_meta = icon != .default or label_text.len > 0;
    const pixels = ctx.metrics.unit == .pixel;
    var lane_box = div().with_id(lane).w(.grow).h(.{ .fixed = height })
        .items_center().child(Gap.w(pad_x));
    if (pixels and has_meta) {
        const tokens = themes.tokens_of(&ctx.options.theme);
        lane_box = lane_box.bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
            .overlay_border();
    }
    if (icon != .default) {
        _ = lane_box.child(file_icon(icon));
        if (label_text.len > 0) {
            _ = lane_box.child(Gap.w(ctx.metrics.gap(.xs)));
            _ = lane_box.child(elements.text(label_text).text_role(.mono).text_color(.muted)
                .whitespace_nowrap());
        }
    } else if (label_text.len > 0) {
        _ = lane_box.child(elements.text(label_text).text_role(.mono).text_color(.muted)
            .whitespace_nowrap());
    }
    if (btns.show_wrap or btns.show_run or btns.show_copy) {
        _ = lane_box.child(div().w(.grow).h(.grow));
    }
    const lane_tree = try lane_open.begin_and_close(ctx, lane_box);
    defer lane_tree.end(ctx);

    var action: FenceAction = .none;
    const btn_gap = ctx.metrics.gap(.sm);
    if (btns.show_wrap) {
        if (try IconButton.button(ctx, wrap_src, .wrap, .{
            .tag = "wrap_fence",
            .on = wrapped,
            .tooltip_text = if (wrapped) "Disable line wrap" else "Wrap lines",
        })) {
            action = .toggle_wrap;
        }
        if (btns.show_run or btns.show_copy) try Gap.put_w(ctx, @src(), btn_gap);
    }
    if (btns.show_run) {
        if (try IconButton.button(ctx, run_src, .play, .{
            .tag = "run_fence",
            .tooltip_text = "Run in terminal",
        })) {
            action = .run;
        }
        if (btns.show_copy) try Gap.put_w(ctx, @src(), btn_gap);
    }
    if (btns.show_copy) {
        _ = try Clipboard.draw(ctx, copy_src, body, .{
            .key = copy_key,
            .tag = "copy_fence",
            .tooltip_text = "Copy code",
            .copied_tooltip = "",
            .feedback = .beside_before,
            .gap = .xs,
        });
    }
    try Gap.put_w(ctx, @src(), pad_x);
    return action;
}

/// Width of the right-aligned line-number gutter for an enhanced code block (`HTML 3590-3880`).
pub fn code_gutter_width_from(zero_advance: f32, space_md: f32, total_lines: u32) f32 {
    var digits: u32 = 1;
    var n: u32 = @max(1, total_lines);
    while (n >= 10) : (n /= 10) digits += 1;
    const chars: f32 = @floatFromInt(@max(@as(u32, 2), digits));
    return chars * zero_advance + space_md;
}

pub fn code_gutter_width(ctx: *const Context, total_lines: u32) f32 {
    if (ctx.metrics.unit != .pixel) return 0;
    return code_gutter_width_from(
        ctx.text_advance(.mono, "0"),
        @as(f32, @floatFromInt(ctx.metrics.space(.md))),
        total_lines,
    );
}

/// Draws a single line-number gutter cell in `diff_ln_color` (`.line_number`) with a quiet right
/// divider (`border_soft`).
pub fn draw_code_gutter(ctx: *Context, line_number: u32, width: f32) Error!void {
    if (width <= 0) return;
    const tokens = themes.tokens_of(&ctx.options.theme);
    var num_buf: [16]u8 = undefined;
    const num_txt = std.mem.print(&num_buf, "{d}", .{line_number}) catch "";
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(@src()).w(.{ .fixed = width }).h(.grow).px(.xs)
        .justify_end().items_center()
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .border_sides(.{ .top = false, .left = false, .right = true, .bottom = false })
        .overlay_border()
        .child(elements.text(num_txt).text_role(.mono).text_color(.line_number)
        .whitespace_nowrap()));
}

/// Draws a floating 1px grid rule inside a table card.
pub fn draw_grid_rule(
    ctx: *Context,
    key: usize,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
) Error!void {
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .fill = .border,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .offset = .{ .x = x, .y = y },
        .pointer_capture_mode = .passthrough,
    };
    const id = try ctx.make_id(@src(), .{ .number = key });
    try ctx.open(id, declaration, .{ .color = .border });
    ctx.close();
}

/// Opens a rounded bordered Markdown table card (`tag="markdown_table"`). Returns whether the
/// table card is currently hovered. Close with `end_table_card`.
pub fn begin_table_card(
    ctx: *Context,
    card_id: Id,
    total_width: f32,
    height: f32,
    col_widths: []const f32,
) Error!bool {
    var card = element.box_declaration(ctx, .{
        .direction = .column,
        .width = .{ .fixed = total_width },
        .height = .{ .fixed = height },
        .fill = .surface,
        .border = .thin,
        .radius = .round,
    });
    card.layout.padding = .{};
    const hovered = if (ctx.target_of(card_id)) |target| ctx.hovered(target) else false;
    try ctx.open(card_id, card, .{
        .color = .surface,
        .border = .thin,
        .border_color = .border,
        .radius = .round,
    });
    _ = try ctx.add_tag(card_id, "markdown_table");
    const scale = rich_scale(ctx);
    var x: f32 = 0;
    if (col_widths.len > 1) {
        for (col_widths[0 .. col_widths.len - 1], 0..) |column, i| {
            x += column;
            try draw_grid_rule(ctx, i, x, 0, scale, height);
        }
    }
    return hovered;
}

pub fn end_table_card(ctx: *Context) void {
    ctx.close();
}

fn table_copy_bar_src() SourceLocation {
    return @src();
}

pub fn table_copy_bar_id(card: Id) Id {
    return id_file.make(card, table_copy_bar_src(), .none);
}

/// Floating Copy-as-CSV and Copy-as-Markdown action bar at the top right of a table header.
/// Uses kit `Clipboard` with lazy copy (`value = null`); caller writes clipboard bytes on return.
pub fn draw_table_copy_bar(
    ctx: *Context,
    card: Id,
    card_hovered: bool,
    bar_height: f32,
) Error!TableCopyFormat {
    const csv_src = @src();
    const markdown_src = @src();
    const bar = table_copy_bar_id(card);
    const copied = Clipboard.is_copied(ctx, bar, csv_src, .none) or
        Clipboard.is_copied(ctx, bar, markdown_src, .none);
    const bar_hovered = if (ctx.target_of(bar)) |target| ctx.hovered(target) else false;
    const held = ctx.capture != .none and
        (ctx.capture == Clipboard.button_id(bar, csv_src, .none) or
            ctx.capture == Clipboard.button_id(bar, markdown_src, .none));
    if (!card_hovered and !bar_hovered and !held and !copied) return .none;
    const gap = ctx.metrics.gap(.sm);
    const chip_h = @min(bar_height, ctx.metrics.control_height(.compact));
    const offset_y = @max(0, (bar_height - chip_h) * 0.5);
    var declaration = element.box_declaration(ctx, .{
        .height = .{ .fixed = chip_h },
        .padding_x = .xs,
        .gap = .xs,
        .fill = .raised,
        .border = .thin,
        .radius = .chip,
        .align_y = .center,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .right_top, .parent = .right_top },
        .clip_to = .attached_parent,
        .offset = .{ .x = -gap, .y = offset_y },
        .z_index = ctx.layer.z() + 1,
    };
    try ctx.open(try ctx.make_id(table_copy_bar_src(), .none), declaration, .{
        .color = .raised,
        .border = .thin,
        .border_color = .border,
        .radius = .chip,
    });
    defer ctx.close();
    var action: TableCopyFormat = .none;
    if (try Clipboard.draw(ctx, csv_src, null, .{
        .tag = "copy_table_csv",
        .icon = .file,
        .tooltip_text = "Copy as CSV",
        .copied_tooltip = "",
        .feedback = .beside_before,
        .gap = .none,
    })) {
        action = .csv;
    }
    if (try Clipboard.draw(ctx, markdown_src, null, .{
        .tag = "copy_table_md",
        .tooltip_text = "Copy as Markdown",
        .copied_tooltip = "",
        .feedback = .beside_before,
        .gap = .none,
    })) {
        action = .markdown;
    }
    return action;
}

/// Standalone Markdown renderer: parses `source` with `ymui.markdown` and draws all blocks
/// (headings, paragraphs, lists, quotes, rules, code fences with kit `Clipboard`, and tables).
pub fn draw(
    ctx: *Context,
    src: SourceLocation,
    source: []const u8,
    options: Options,
) Error!DrawResult {
    const root_id = try ctx.make_id(src, options.key);
    const pixels = ctx.metrics.unit == .pixel;
    const open = elements.open(ctx);
    const outer = div().with_id(root_id).tag(options.tag).flex_col()
        .w(if (options.width > 0) .{ .fixed = options.width } else .{ .percent = 1 });
    if (options.mode == .document) _ = outer.p(.xxl);
    const root_tree = try open.begin_and_close(ctx, outer);
    defer root_tree.end(ctx);

    var result: DrawResult = .{};
    var lines = markdown.Lines.init(source, true);
    var block_idx: u32 = 0;
    var prev_kind: ?markdown.Kind = null;
    const link_opts: LinkOptions = .{
        .row_hash = std.hash.Wyhash.hash(0x4d44_4b49, source[0..@min(source.len, 64)]),
        .body_base = @intFromPtr(source.ptr),
    };
    const marks: TextMarks = .{};

    var pending: ?markdown.Line = lines.next();
    while (pending) |line| {
        if (block_idx >= options.max_blocks) break;
        const bytes = lines.bytes(line);
        if (line.kind == .text and std.mem.trim(u8, bytes, " \t").len == 0) {
            pending = lines.next();
            continue;
        }
        if (prev_kind) |prev| {
            const gap_h = block_gap(ctx, prev, line.kind);
            if (gap_h > 0) {
                var gap_tree = elements.open(ctx);
                defer gap_tree.close();
                try gap_tree.lower(ctx, Gap.h(gap_h).key(block_idx));
            }
        }
        prev_kind = line.kind;
        block_idx += 1;

        switch (line.kind) {
            .fence => {
                pending = try draw_standalone_fence(
                    ctx,
                    source,
                    &lines,
                    line,
                    block_idx,
                    options,
                    marks,
                );
                continue;
            },
            .table_head, .table_body => {
                pending = try draw_standalone_table(
                    ctx,
                    &lines,
                    line,
                    block_idx,
                    options,
                    marks,
                    link_opts,
                    &result,
                );
                continue;
            },
            .heading, .rule, .quote, .list, .text, .code => {
                var hasher = std.hash.Wyhash.init(0x4d44_424c_4f43_4b31);
                hasher.update(std.mem.asBytes(&line.kind));
                hasher.update(std.mem.asBytes(&block_idx));
                hasher.update(std.mem.asBytes(&options.width));
                hasher.update(std.mem.asBytes(&options.color));
                hasher.update(std.mem.asBytes(&options.heading_color));
                hasher.update(std.mem.asBytes(&options.mode));
                hasher.update(bytes);
                const block_cache_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const BlockArgs = struct {
                    kind: markdown.Kind,
                    bytes: []const u8,
                    block_idx: u32,
                    pixels: bool,
                    options: Options,
                    marks: TextMarks,
                    link_opts: LinkOptions,
                    result: *DrawResult,
                };
                const BlockBody = struct {
                    fn run(c: *Context, a: BlockArgs) Error!void {
                        switch (a.kind) {
                            .heading => {
                                const h = markdown.heading_of(a.bytes).?;
                                const h_height = heading_height(c, h.level);
                                const row_id = try c.make_id(@src(), .{ .number = a.block_idx });
                                const row = try elements.open(c).begin_and_close(
                                    c,
                                    div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = h_height }),
                                );
                                var events: InlineEvents = .{};
                                try draw_heading(
                                    c,
                                    h.content,
                                    h.level,
                                    a.options.heading_color,
                                    a.marks,
                                    a.link_opts,
                                    &events,
                                );
                                row.end(c);
                                collect_result(a.result, &events);
                            },
                            .rule => {
                                const row_id = try c.make_id(@src(), .{ .number = a.block_idx });
                                const row_h = if (a.pixels)
                                    c.metrics.chat.body_line
                                else
                                    c.metrics.line;
                                const row = try elements.open(c).begin_and_close(
                                    c,
                                    div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = row_h })
                                        .items_center(),
                                );
                                try draw_rule(c);
                                row.end(c);
                            },
                            .quote => {
                                const row_id = try c.make_id(@src(), .{ .number = a.block_idx });
                                const row_h = if (a.pixels)
                                    c.metrics.chat.body_line
                                else
                                    c.metrics.line;
                                const row = try elements.open(c).begin_and_close(
                                    c,
                                    div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = row_h }),
                                );
                                const quote_body = if (a.bytes.len >= 2) a.bytes[2..] else "";
                                var events: InlineEvents = .{};
                                try draw_quote(
                                    c,
                                    quote_body,
                                    0,
                                    @intCast(quote_body.len),
                                    a.options.color,
                                    a.marks,
                                    a.link_opts,
                                    &events,
                                );
                                row.end(c);
                                collect_result(a.result, &events);
                            },
                            .list => {
                                const item = markdown.list_item_of(a.bytes).?;
                                const row_id = try c.make_id(@src(), .{ .number = a.block_idx });
                                const row_h = if (a.pixels)
                                    c.metrics.chat.body_line
                                else
                                    c.metrics.line;
                                const row = try elements.open(c).begin_and_close(
                                    c,
                                    div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = row_h }),
                                );
                                var events: InlineEvents = .{};
                                try draw_list_item(
                                    c,
                                    item,
                                    false,
                                    0,
                                    @intCast(item.content.len),
                                    a.options.color,
                                    a.marks,
                                    a.link_opts,
                                    &events,
                                );
                                row.end(c);
                                collect_result(a.result, &events);
                            },
                            .text, .code => {
                                const row_id = try c.make_id(@src(), .{ .number = a.block_idx });
                                const row_h = if (a.pixels)
                                    c.metrics.chat.body_line
                                else
                                    c.metrics.line;
                                const row = try elements.open(c).begin_and_close(
                                    c,
                                    div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = row_h }),
                                );
                                var events: InlineEvents = .{};
                                try draw_inline(
                                    c,
                                    a.bytes,
                                    0,
                                    @intCast(a.bytes.len),
                                    a.options.color,
                                    a.marks,
                                    a.link_opts,
                                    &events,
                                );
                                row.end(c);
                                collect_result(a.result, &events);
                            },
                            else => {},
                        }
                    }
                };
                try ctx.cached(.{
                    .id = block_cache_id,
                    .version = hasher.final(),
                    .constraints = .{
                        .avail_width = if (options.width > 0)
                            .{ .definite = options.width }
                        else
                            .max_content,
                        .avail_height = .max_content,
                    },
                }, BlockBody.run, .{BlockArgs{
                    .kind = line.kind,
                    .bytes = bytes,
                    .block_idx = block_idx,
                    .pixels = pixels,
                    .options = options,
                    .marks = marks,
                    .link_opts = link_opts,
                    .result = &result,
                }});
            },
        }
        pending = lines.next();
    }
    return result;
}

fn collect_result(result: *DrawResult, events: *const InlineEvents) void {
    if (events.clicked_url) |url| result.clicked_url = url;
    if (events.clicked_chip_text.len > 0) {
        if (markdown.SourceTarget.parse(events.clicked_chip_text)) |target| {
            result.clicked_path = target;
        }
    }
}

fn block_gap(ctx: *const Context, prev: markdown.Kind, next: markdown.Kind) f32 {
    if (ctx.metrics.unit == .cell) return 0;
    if (prev == .list and next == .list) return ctx.metrics.chat.item;
    if (prev == .quote and next == .quote) return 0;
    if (prev == .text and next == .text) return 0;
    var gap = ctx.metrics.chat.block;
    if (next == .heading) gap += ctx.metrics.chat.heading_lead;
    return gap;
}

fn heading_height(ctx: *const Context, level: u8) f32 {
    if (ctx.metrics.unit == .cell) return ctx.metrics.line;
    const idx = @min(@as(usize, level -| 1), ctx.metrics.chat.heading_line.len - 1);
    return ctx.metrics.chat.heading_line[idx];
}

fn draw_standalone_fence(
    ctx: *Context,
    source: []const u8,
    lines: *markdown.Lines,
    open_line: markdown.Line,
    block_idx: u32,
    options: Options,
    marks: TextMarks,
) Error!?markdown.Line {
    const lang = markdown.fence_language(lines.bytes(open_line));
    const body_start = lines.position;
    var body_end = body_start;
    var code_lines: [FENCE_LINES_MAX]markdown.Line = undefined;
    var code_count: u32 = 0;
    var next_line: ?markdown.Line = null;
    while (lines.next()) |ln| {
        if (ln.kind == .fence) {
            next_line = lines.next();
            break;
        }
        body_end = ln.start + ln.len;
        if (code_count < FENCE_LINES_MAX) {
            code_lines[code_count] = ln;
            code_count += 1;
        }
    }
    const body = source[body_start..body_end];
    const pixels = ctx.metrics.unit == .pixel;
    if (!pixels) {
        for (code_lines[0..code_count], 0..) |ln, i| {
            const row_id = try ctx.make_id(@src(), .{ .number = (@as(u64, block_idx) << 16) | i });
            const row = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = ctx.metrics.line }),
            );
            try draw_code_line(ctx, lines.bytes(ln), 0, ln.start, &.{}, .text, marks);
            row.end(ctx);
        }
        return next_line;
    }

    const scale = rich_scale(ctx);
    const pad_x = rich.FENCE_PAD_X * scale;
    const card_id = try ctx.make_id(@src(), .{ .number = block_idx });
    const card_scope = try begin_fence_card(ctx, card_id, options.width);
    defer card_scope.end(ctx);
    const hovered = if (ctx.target_of(card_id)) |target| ctx.hovered(target) else false;
    const icon = if (lang.len > 0) fence_icon(lang) else FileIcon.default;
    const hdr_id = try ctx.make_id(@src(), .{ .number = (@as(u64, block_idx) << 16) });
    if (options.fence_copy) {
        _ = try draw_fence_header(
            ctx,
            hdr_id,
            markdown.CODE_HDR * scale,
            pad_x,
            icon,
            lang,
            lang,
            body,
            hovered,
            options.wrap_lines,
            false,
            .{ .number = block_idx },
        );
    }
    const line_h = ctx.text_size(.mono, "x").height + ctx.metrics.gap(.xs);
    const is_diff = std.ascii.eqlIgnoreCase(lang, "diff");
    const gutter_w: f32 = if (lang.len > 0) code_gutter_width(ctx, code_count) else 0;
    for (code_lines[0..code_count], 0..) |ln, i| {
        const lane_key = (@as(u64, block_idx) << 16) | (i + 1);
        const lane_id = try ctx.make_id(@src(), .{ .number = lane_key });
        const lane_tree = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(lane_id).w(.grow).h(.{ .fixed = line_h }).items_center(),
        );
        if (gutter_w > 0) {
            try draw_code_gutter(ctx, @intCast(i + 1), gutter_w);
            try Gap.put_w(ctx, @src(), ctx.metrics.gap(.sm));
        } else {
            try Gap.put_w(ctx, @src(), pad_x);
        }
        const raw = lines.bytes(ln);
        const line_color: ColorToken = if (is_diff and raw.len > 0) switch (raw[0]) {
            '+' => .success,
            '-' => .danger,
            else => .text,
        } else .text;
        try draw_code_line(ctx, raw, 0, ln.start, &.{}, line_color, marks);
        lane_tree.end(ctx);
    }
    try Gap.put_h(ctx, @src(), markdown.CODE_PAD_Y * scale);
    return next_line;
}

fn align_row(el: elements.Element, table_align: markdown.TableAlign) elements.Element {
    return switch (table_align) {
        .left => el.justify_start(),
        .center => el.justify_center(),
        .right => el.justify_end(),
    };
}

fn draw_standalone_table(
    ctx: *Context,
    lines: *markdown.Lines,
    first_line: markdown.Line,
    block_idx: u32,
    options: Options,
    marks: TextMarks,
    link_opts: LinkOptions,
    result: *DrawResult,
) Error!?markdown.Line {
    const aligns = lines.table_aligns;
    var rows: [TABLE_ROWS_MAX]markdown.Line = undefined;
    rows[0] = first_line;
    var row_count: u32 = 1;
    var next_line: ?markdown.Line = null;
    while (lines.next()) |ln| {
        if (ln.kind != .table_body) {
            next_line = ln;
            break;
        }
        if (row_count < TABLE_ROWS_MAX) {
            rows[row_count] = ln;
            row_count += 1;
        }
    }

    const head_cells = markdown.table_cells(lines.bytes(rows[0]));
    const cols = head_cells.count;
    if (cols == 0) return next_line;

    const scale = rich_scale(ctx);
    const pixels = ctx.metrics.unit == .pixel;
    const pad_x = if (pixels) rich.TABLE_PAD_X * scale else 1;
    const pad_y = if (pixels) rich.TABLE_PAD_Y * scale else 0;
    const row_h = if (pixels)
        ctx.metrics.chat.body_line + 2 * pad_y
    else
        ctx.metrics.line;

    var widths: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0);
    for (rows[0..row_count], 0..) |ln, r| {
        const cells = markdown.table_cells_for(lines.bytes(ln), cols);
        const role: TextRole = if (r == 0 and ln.kind == .table_head) .bold else .ui;
        for (cells.values[0..cells.count], 0..) |cell, c| {
            const w = ctx.text_advance(role, markdown.clip_utf8(cell, LINE_BYTES_MAX)) + 2 * pad_x;
            widths[c] = @max(widths[c], w);
        }
    }
    var total_w: f32 = 0;
    for (widths[0..cols]) |w| total_w += w;
    if (options.width > 0 and total_w > options.width and total_w > 0) {
        const ratio = options.width / total_w;
        total_w = 0;
        for (widths[0..cols]) |*w| {
            w.* *= ratio;
            total_w += w.*;
        }
    }
    const total_h = row_h * @as(f32, @floatFromInt(row_count));

    const card_id = try ctx.make_id(@src(), .{ .number = block_idx });
    _ = try begin_table_card(ctx, card_id, total_w, total_h, widths[0..cols]);
    defer end_table_card(ctx);

    var y: f32 = 0;
    for (rows[0..row_count], 0..) |ln, r| {
        const is_head = r == 0 and ln.kind == .table_head;
        if (r > 0) try draw_grid_rule(ctx, cols + r, 0, y, total_w, scale);
        y += row_h;
        if (is_head and row_count == 1) {
            try draw_grid_rule(ctx, cols + row_count, 0, y - scale, total_w, scale);
        }
        var tree = elements.open(ctx);
        defer tree.close();
        var row_el = div().key(r).w(.{ .fixed = total_w }).h(.{ .fixed = row_h });
        if (is_head) {
            row_el = row_el.bg(.raised);
            if (pixels) {
                row_el = row_el.rounded(.round);
                if (row_count > 1) row_el = row_el.square_bottom();
            }
        }
        var line_box = try tree.begin(ctx, row_el);
        defer line_box.end(ctx);
        const cells = markdown.table_cells_for(lines.bytes(ln), cols);
        for (cells.values[0..cells.count], 0..) |cell, c| {
            const col_id = try ctx.make_id(@src(), .{ .number = c });
            const inner_w = @max(widths[c] - 2 * pad_x, 1);
            var cell_box = try line_box.begin(ctx, div().with_id(col_id)
                .w(.{ .fixed = widths[c] }).h(.grow).overflow_x_hidden().items_center());
            try cell_box.lower(ctx, Gap.w(pad_x));
            var content_box = try cell_box.begin(ctx, align_row(
                div().w(.{ .fixed = inner_w }).h(.grow).items_center(),
                aligns[c],
            ));
            const shown = markdown.clip_utf8(cell, LINE_BYTES_MAX);
            var cell_opts = link_opts;
            cell_opts.column_clip = col_id;
            cell_opts.unescape_pipes = true;
            var events: InlineEvents = .{};
            try draw_inline_role(
                ctx,
                shown,
                0,
                @intCast(shown.len),
                if (is_head) .bold else .ui,
                options.color,
                marks,
                cell_opts,
                &events,
            );
            collect_result(result, &events);
            content_box.end(ctx);
            try cell_box.lower(ctx, Gap.w(pad_x));
            cell_box.end(ctx);
        }
    }
    return next_line;
}

// ============================================================================
// Scrollable laid-out Document view (.mode = .document)
// ============================================================================

pub const DocumentError = Error || std.mem.Allocator.Error;

const DOC_LINES_MAX: u32 = 8192;
const TABLE_CELL_LINES_MAX: u16 = 32;
const CUSTOM_FENCE_MAX: u16 = 16;
const CUSTOM_FENCE_LINES_MAX: u32 = 128;
const CUSTOM_LABEL_BYTES_MAX: usize = 256;
const CUSTOM_HEADER_HEIGHT: f32 = 34;
const CUSTOM_CHROME_HEIGHT: f32 = 40;
const DOC_COPY_BYTES_MAX: usize = 256 << 10;
const DOC_RUNS_MAX: usize = 512;
const DOC_SKIPS_MAX: usize = 512;
const WHEEL_PX: f32 = 24;
const PENDING_URL_BYTES_MAX: usize = 2048;
const PENDING_PATH_BYTES_MAX: usize = 1024;
const VISIBLE_BUDGET_MAX: u16 = 256;

/// Optional plugin for custom closed code fences (for example, diagram renderers).
pub const FencePlugin = struct {
    measure: *const fn (ctx: *const Context, language: []const u8, body: []const u8) ?f32,
    draw: *const fn (
        ctx: *Context,
        language: []const u8,
        body: []const u8,
        width: f32,
        height: f32,
    ) Error!void,
};

/// Optional predicate checking whether a path span refers to an existing workspace file.
pub const PathCheck = struct {
    ptr: *const anyopaque,
    exists: *const fn (ptr: *const anyopaque, path: []const u8) bool,

    pub fn knows(check: PathCheck, text: []const u8) bool {
        return check.exists(check.ptr, markdown.split_line(text).path);
    }
};

pub const DocumentOptions = struct {
    mode: Mode = .document,
    tag: []const u8 = DEFAULT_TAG,
    scroll_tag: []const u8 = "markdown_body",
    document_key: []const u8 = "",
    wheel_area: Id = .none,
    focused: bool = false,
    wrap_lines: bool = false,
    has_dialog: bool = false,
    paths: ?PathCheck = null,
    fence_plugin: ?FencePlugin = null,
};

const DocLineKind = enum(u8) {
    text,
    heading,
    list,
    quote,
    rule,
    language,
    code,
    table_head,
    table_body,
    custom_fence,
};

const DocLine = struct {
    kind: DocLineKind = .text,
    start: u32 = 0,
    len: u32 = 0,
    piece_start: u32 = 0,
    piece_end: u32 = 0,
    block_start: u32 = 0,
    heading_level: u8 = 0,
    table_lines: u16 = 1,
    custom_index: u16 = 0,
    lang_start: u32 = 0,
    lang_len: u16 = 0,
    fence_icon: FileIcon = .default,
    continued: bool = false,
};

const CustomFenceEntry = struct {
    diagram_height: f32 = 0,
    source_height: f32 = 0,
};

const DocBand = struct {
    before: f32 = 0,
    body: f32 = 0,
    after: f32 = 0,

    fn total(b: DocBand) f32 {
        return b.before + b.body + b.after;
    }
};

const DocGrid = struct {
    widths: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0),
    minimums: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0),
    aligns: [markdown.TABLE_COLUMNS_MAX]markdown.TableAlign = @splat(.left),
    columns: u8 = 0,
    total: f32 = 0,
    fn measure(
        grid: *DocGrid,
        cells: *const markdown.TableCells,
        measure_fn: context.MeasureText,
        scale: f32,
        density: f32,
        paths: ?PathCheck,
        head: bool,
    ) void {
        var buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        const role: TextRole = if (head) .bold else .ui;
        const pads = 2 * rich.TABLE_PAD_X * scale;
        for (cells.values[0..cells.count], 0..) |cell, i| {
            const shown = markdown.clip_utf8(cell, LINE_BYTES_MAX);
            const size = measure_fn.function(measure_fn.renderer, role, shown);
            const inf = std.math.inf(f32);
            const runs = doc_cell_runs(measure_fn, scale, paths, shown, head, inf, &buffer);
            const extent = doc_runs_extent(measure_fn, shown, runs);
            const natural = doc_cell_content(density, @max(size.width, extent.natural)) + pads;
            const min_w = doc_cell_content(density, extent.word) + pads;
            grid.widths[i] = @max(grid.widths[i], natural);
            grid.minimums[i] = @max(grid.minimums[i], min_w);
        }
    }

    fn fit(grid: *DocGrid, count: u8, width: f32, col_cap: f32) void {
        grid.columns = count;
        const widths = grid.widths[0..count];
        const minimums = grid.minimums[0..count];
        var natural: f32 = 0;
        var least: f32 = 0;
        for (widths, minimums) |column, *minimum| {
            minimum.* = @min(minimum.*, column);
            natural += column;
            least += minimum.*;
        }
        if (natural > width) {
            if (least >= width) {
                var capped_least: f32 = 0;
                for (minimums) |minimum| capped_least += @min(minimum, col_cap);
                if (capped_least <= width and natural > capped_least) {
                    const share = (width - capped_least) / (natural - capped_least);
                    for (widths, minimums) |*column, minimum| {
                        const floor = @min(minimum, col_cap);
                        column.* = floor + (column.* - floor) * share;
                    }
                } else {
                    for (widths, minimums) |*column, minimum| column.* = minimum;
                }
            } else {
                const share = (width - least) / (natural - least);
                for (widths, minimums) |*column, minimum| {
                    column.* = minimum + (column.* - minimum) * share;
                }
            }
        }
        grid.total = 0;
        for (widths) |column| grid.total += column;
    }

    fn inner(grid: *const DocGrid, column: usize, scale: f32) f32 {
        return @max(grid.widths[column] - 2 * rich.TABLE_PAD_X * scale, 1);
    }
};

const DocSelRun = struct {
    box: Id,
    start: u32,
    end: u32,
    role: TextRole = .ui,
    left_inset: f32 = 0,
    scroll_x: f32 = 0,
    clipped_code: bool = false,
};

const DocSelection = struct {
    anchor: ?u32 = null,
    end: ?u32 = null,
    capture: Id = .none,
    layout: u64 = 0,
    runs: [DOC_RUNS_MAX]DocSelRun = undefined,
    count: u32 = 0,
    skips: [DOC_SKIPS_MAX]Id = undefined,
    skip_count: u32 = 0,
    click_tracker: selection.ClickTracker = .{},
    drag_mode: selection.DragMode = .char,
    press_pos: metrics.Point = .{ .x = 0, .y = 0 },
    drag_moved: bool = false,
    drag_lo: u32 = 0,
    drag_hi: u32 = 0,
    edge: f32 = 0,

    fn clear(s: *DocSelection) void {
        s.anchor = null;
        s.end = null;
        s.capture = .none;
        s.count = 0;
        s.skip_count = 0;
        s.layout = 0;
        s.drag_mode = .char;
        s.drag_moved = false;
        s.edge = 0;
    }

    fn begin(s: *DocSelection, ctx: *const Context) void {
        s.count = 0;
        s.skip_count = 0;
        s.layout = ctx.frame_index + 1;
    }

    fn add_skip(s: *DocSelection, id: Id) void {
        if (id == .none or s.skip_count >= s.skips.len) return;
        s.skips[s.skip_count] = id;
        s.skip_count += 1;
    }

    fn add_run(s: *DocSelection, run: DocSelRun) void {
        if (s.count >= s.runs.len or run.end <= run.start) return;
        if (run.end - run.start > LINE_BYTES_MAX) return;
        s.runs[s.count] = run;
        s.count += 1;
    }

    fn ordered(s: *const DocSelection, body_len: usize) ?MarkSpan {
        const a = s.anchor orelse return null;
        const b = s.end orelse return null;
        const lo = @min(a, b);
        const hi = @min(@max(a, b), @as(u32, @intCast(body_len)));
        if (lo >= hi) return null;
        return .{ .start = lo, .end = hi };
    }

    fn over_skip(s: *const DocSelection, ctx: *const Context, point: metrics.Point) bool {
        for (s.skips[0..s.skip_count]) |skip_id| {
            const target = ctx.target_of(skip_id) orelse continue;
            if (target.box.contains(point)) return true;
        }
        return false;
    }

    fn hit(
        s: *const DocSelection,
        ctx: *const Context,
        body: []const u8,
        lane_box: metrics.Rect,
        p: metrics.Point,
    ) ?u32 {
        if (s.layout != ctx.frame_index) return null;
        var matcher = selection.HitMatcher.init(p);
        for (s.runs[0..s.count], 0..) |r, idx| {
            if (r.end > body.len) continue;
            const target = ctx.target_of(r.box) orelse continue;
            const b = target.box;
            if (b.height <= 0) continue;
            const left = b.x + r.left_inset;
            const op: metrics.Rect = .{
                .x = left - r.scroll_x,
                .y = b.y,
                .width = @max(b.width - r.left_inset, 0) + r.scroll_x,
                .height = b.height,
            };
            const clip: metrics.Rect = if (r.clipped_code)
                selection.intersect(.{
                    .x = left,
                    .y = b.y,
                    .width = @max(b.width - r.left_inset, 0),
                    .height = b.height,
                }, lane_box)
            else
                lane_box;
            matcher.consider(@intCast(idx), op, clip);
        }
        const found = matcher.finish() orelse return null;
        const r = s.runs[found.index];
        const slice = body[r.start..r.end];
        const offset = if (r.clipped_code)
            doc_byte_at_mono_x(slice, found.local_x, ctx.text_advance(.mono, " "))
        else
            doc_byte_at_x(ctx, r.role, slice, found.local_x);
        return r.start + offset;
    }

    fn input(
        s: *DocSelection,
        ctx: *Context,
        body: []const u8,
        list_id: Id,
        outer_id: Id,
        allow_input: bool,
    ) Error!void {
        s.edge = 0;
        if (!allow_input or ctx.metrics.unit != .pixel or body.len == 0) return;
        const lane = ctx.target_of(list_id) orelse return;
        const pane = if (outer_id != .none) ctx.target_of(outer_id) orelse lane else lane;
        const lane_box = lane.box;
        if (s.capture != .none and ctx.capture != s.capture) {
            s.capture = .none;
        }
        for (ctx.frame_events()) |*ev| {
            if (ev.handled) continue;
            switch (ev.data) {
                .mouse => |m| {
                    if (m.button != .left) continue;
                    if (m.action == .press) {
                        if (ctx.match(ev, pane, @src()) != .yes) {
                            if (s.anchor != null) {
                                ctx.capture_release(s.capture);
                                s.capture = .none;
                                s.anchor = null;
                                s.end = null;
                                ctx.refresh(@src());
                            }
                            continue;
                        }
                        if (s.over_skip(ctx, m.position)) continue;
                        const pos = s.hit(ctx, body, lane_box, m.position) orelse continue;
                        const clicks = s.click_tracker.resolve(m.clicks, ctx.now_ms, m.position);
                        s.press_pos = m.position;
                        if (clicks == 2) {
                            const lo, const hi = selection.word_bounds(body, pos);
                            s.drag_mode = .word;
                            s.drag_moved = true;
                            s.drag_lo = lo;
                            s.drag_hi = hi;
                            s.anchor = lo;
                            s.end = hi;
                        } else if (clicks >= 3) {
                            const lo, const hi = selection.para_bounds(body, pos);
                            s.drag_mode = .para;
                            s.drag_moved = true;
                            s.drag_lo = lo;
                            s.drag_hi = hi;
                            s.anchor = lo;
                            s.end = hi;
                        } else {
                            s.drag_mode = .char;
                            s.drag_moved = false;
                            s.anchor = pos;
                            s.end = pos;
                        }
                        s.capture = list_id;
                        ctx.capture_set(list_id);
                        ctx.handle(ev, @src());
                        ctx.refresh(@src());
                    } else if (m.action == .release and s.capture != .none) {
                        if (s.drag_mode == .char and !s.drag_moved and
                            selection.past_drag_threshold(s.press_pos, m.position))
                        {
                            s.drag_moved = true;
                        }
                        const in_y = m.position.y >= lane_box.y and
                            m.position.y <= lane_box.y + lane_box.height;
                        if (s.drag_moved and in_y) {
                            if (s.hit(ctx, body, lane_box, m.position)) |pos| {
                                s.update_drag(body, pos);
                            }
                        }
                        ctx.capture_release(s.capture);
                        s.capture = .none;
                        ctx.handle(ev, @src());
                        ctx.refresh(@src());
                    }
                },
                .motion => |m| {
                    if (s.capture == .none or m.button != .left) continue;
                    if (s.drag_mode == .char and !s.drag_moved) {
                        if (!selection.past_drag_threshold(s.press_pos, m.position)) {
                            ctx.handle(ev, @src());
                            continue;
                        }
                        s.drag_moved = true;
                    }
                    if (s.hit(ctx, body, lane_box, m.position)) |pos| {
                        s.update_drag(body, pos);
                        ctx.refresh(@src());
                    }
                    ctx.handle(ev, @src());
                },
                .key => |k| {
                    const letter_c = k.code == .codepoint and
                        (k.codepoint == 'c' or k.codepoint == 'C');
                    if (letter_c and k.mods.is_command()) {
                        if (try s.copy_plain(ctx, body)) {
                            ctx.handle(ev, @src());
                            ctx.refresh(@src());
                        }
                    } else if (k.code == .escape and s.anchor != null) {
                        ctx.capture_release(s.capture);
                        s.capture = .none;
                        s.anchor = null;
                        s.end = null;
                        ctx.handle(ev, @src());
                        ctx.refresh(@src());
                    }
                },
                .focus_lost => {
                    ctx.capture_release(s.capture);
                    s.capture = .none;
                    s.anchor = null;
                    s.end = null;
                },
                else => {},
            }
        }
        if (s.capture != .none and s.drag_moved) {
            const pointer = ctx.pointer_any();
            s.edge = selection.edge_delta(pointer.y, lane_box.y, lane_box.y + lane_box.height);
            if (s.edge != 0) {
                if (s.hit(ctx, body, lane_box, pointer)) |pos| s.update_drag(body, pos);
            }
        }
    }

    fn update_drag(s: *DocSelection, body: []const u8, pos: u32) void {
        switch (s.drag_mode) {
            .char => s.end = pos,
            .word => {
                const lo, const hi = selection.word_bounds(body, pos);
                const pair = selection.extend_unit_bytes(s.drag_lo, s.drag_hi, lo, hi);
                s.anchor = pair[0];
                s.end = pair[1];
            },
            .para => {
                const lo, const hi = selection.para_bounds(body, pos);
                const pair = selection.extend_unit_bytes(s.drag_lo, s.drag_hi, lo, hi);
                s.anchor = pair[0];
                s.end = pair[1];
            },
        }
    }

    fn copy_plain(s: *const DocSelection, ctx: *Context, body: []const u8) Error!bool {
        const span = s.ordered(body.len) orelse return false;
        const free = ctx.text.unusedCapacitySlice();
        var out: std.Io.Writer = .fixed(free[0..@min(free.len, DOC_COPY_BYTES_MAX)]);
        markdown.write_plain(body, span.start, span.end, &out) catch |err| switch (err) {
            error.WriteFailed => return false,
        };
        const size = out.end;
        if (size == 0) return false;
        const start: u32 = @intCast(ctx.text.items.len);
        ctx.text.items.len += size;
        ctx.extras.clipboard = .{ .start = start, .len = @intCast(size) };
        return true;
    }
};

fn doc_byte_at_x(ctx: *const Context, role: TextRole, slice: []const u8, local_x: f32) u32 {
    if (local_x <= 0 or slice.len == 0) return 0;
    var prev_w: f32 = 0;
    var i: usize = 0;
    while (i < slice.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
        const next_i = @min(i + seq_len, slice.len);
        const next_w = ctx.text_advance(role, slice[0..next_i]);
        if (local_x < (prev_w + next_w) * 0.5) return @intCast(i);
        prev_w = next_w;
        i = next_i;
    }
    return @intCast(slice.len);
}

fn doc_byte_at_mono_x(line: []const u8, local_x: f32, cell_width: f32) u32 {
    if (local_x <= 0 or cell_width <= 0) return 0;
    var x: f32 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const step = @min(seq_len, line.len - i);
        const adv = if (line[i] == '\t')
            cell_width * @as(f32, @floatFromInt(rich.TAB_COLUMNS))
        else
            cell_width;
        if (local_x < x + adv * 0.5) return @intCast(i);
        x += adv;
        i += step;
    }
    return @intCast(line.len);
}

fn doc_cell_content(density: f32, width: f32) f32 {
    return (@ceil(width * density - 0.01) + rich.TABLE_BEARING) / density;
}

fn doc_measure_width(measure: context.MeasureText, bytes: []const u8) f32 {
    return measure.function(measure.renderer, .ui, bytes).width;
}

fn doc_plain_runs(
    bytes: []const u8,
    role: TextRole,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    if (bytes.len == 0) return &.{};
    buffer[0] = .{ .start = 0, .len = @intCast(bytes.len), .role = role };
    return buffer[0..1];
}

fn doc_inline_runs(
    measure: context.MeasureText,
    scale: f32,
    paths: ?PathCheck,
    bytes: []const u8,
    max_width: f32,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    return doc_inline_runs_role(measure, scale, paths, bytes, .ui, max_width, buffer);
}

fn doc_inline_runs_role(
    measure: context.MeasureText,
    scale: f32,
    paths: ?PathCheck,
    bytes: []const u8,
    base_role: TextRole,
    max_width: f32,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        if (count + 1 == INLINE_SPANS_MAX) {
            buffer[count] = .{
                .start = start,
                .len = @as(u32, @intCast(bytes.len)) - start,
                .role = base_role,
            };
            return buffer[0 .. count + 1];
        }
        const slice = bytes[span.start..][0..span.len];
        const path_ok = if (paths) |check| check.knows(slice) else true;
        const kind: markdown.SpanKind = if (span.kind == .path and !path_ok) .code else span.kind;
        const file_link = scale > 0 and parts.file_link(span) != null;
        const role: TextRole = switch (kind) {
            .code => .mono,
            .bold => if (base_role == .ui) .bold else base_role,
            .link => if (file_link)
                .ui
            else if (base_role == .ui and span.bold) .bold else base_role,
            .path => .ui,
            .text, .italic, .strike => base_role,
        };
        buffer[count] = .{ .start = span.start, .len = span.len, .role = role };
        if (scale > 0) {
            defer if (buffer[count].box_width) |chip| {
                if (chip > max_width) {
                    buffer[count].box_width = null;
                    if (kind != .link) {
                        buffer[count].role = .mono;
                        buffer[count].pad = 2 * rich.CODE_PAD * scale;
                    }
                }
            };
            buffer[count].box_width = switch (kind) {
                .code => measure.function(measure.renderer, .mono, slice).width +
                    2 * rich.CODE_PAD * scale,
                .path => doc_measure_width(measure, std.fs.path.basenamePosix(slice)) +
                    (rich.FILE_ICON_SLOT + 2 * rich.FILE_PAD) * scale,
                .link => if (file_link) doc_measure_width(measure, slice) +
                    (rich.FILE_ICON_SLOT + 2 * rich.FILE_PAD) * scale else null,
                .text, .italic, .strike, .bold => null,
            };
        }
        count += 1;
    }
    return buffer[0..count];
}

fn doc_cell_runs(
    measure: context.MeasureText,
    scale: f32,
    paths: ?PathCheck,
    bytes: []const u8,
    head: bool,
    max_width: f32,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    return doc_inline_runs_role(
        measure,
        scale,
        paths,
        bytes,
        if (head) .bold else .ui,
        max_width,
        buffer,
    );
}

const DocExtent = struct { natural: f32 = 0, word: f32 = 0 };

fn doc_runs_extent(
    measure: context.MeasureText,
    bytes: []const u8,
    runs: []const text_wrap.Run,
) DocExtent {
    var out: DocExtent = .{};
    var word: f32 = 0;
    for (runs) |run| {
        const part = bytes[run.start..][0..run.len];
        if (run.box_width) |chip| {
            out.natural += chip;
            word += chip;
            out.word = @max(out.word, word);
            continue;
        }
        var rest = part;
        for (0..LINE_BYTES_MAX) |_| {
            if (rest.len == 0) break;
            if (rest[0] == ' ') {
                var end: usize = 1;
                while (end < rest.len and rest[end] == ' ') end += 1;
                out.natural += measure.function(measure.renderer, run.role, rest[0..end]).width;
                word = 0;
                rest = rest[end..];
                continue;
            }
            const end = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
            const w = measure.function(measure.renderer, run.role, rest[0..end]).width + run.pad;
            out.natural += w;
            word += w;
            out.word = @max(out.word, word);
            rest = rest[end..];
        }
    }
    return out;
}

/// Virtualized, scrollable laid-out Markdown document renderer (`kit.Markdown.Document`).
/// Lays out blocks once per `(source, width, scale, wrap_lines)` and draws only the visible window
/// with zero allocations per steady frame or scroll.
pub const Document = struct {
    source: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(CodeSpan) = .empty,
    lines: std.ArrayList(DocLine) = .empty,
    pieces: std.ArrayList(text_wrap.Piece) = .empty,
    grids: std.hash_map.Auto(u32, DocGrid) = .empty,
    fence_wrap: std.hash_map.Auto(u32, bool) = .empty,
    code_scrolls: std.hash_map.Auto(u32, markdown.CodeScroll) = .empty,
    table_scrolls: std.hash_map.Auto(u32, markdown.CodeScroll) = .empty,
    custom_entries: [CUSTOM_FENCE_MAX]CustomFenceEntry = undefined,
    custom_count: u16 = 0,
    custom_source: std.bit_set.Static(CUSTOM_FENCE_MAX) = .empty,
    layout_valid: bool = false,
    layout_dirty: bool = false,
    layout_width: f32 = 0,
    layout_scale: f32 = 0,
    layout_wrap: bool = false,
    laid_out: u32 = 0,
    last_list: Id = .none,
    hbar_grab: f32 = 0,
    selection: DocSelection = .{},
    pending_web_buf: [PENDING_URL_BYTES_MAX]u8 = undefined,
    pending_web_len: u16 = 0,
    pending_source_buf: [PENDING_PATH_BYTES_MAX]u8 = undefined,
    pending_source_len: u16 = 0,
    pending_source_line: ?u32 = null,

    pub fn deinit(doc: *Document, gpa: std.mem.Allocator) void {
        doc.source.deinit(gpa);
        doc.spans.deinit(gpa);
        doc.lines.deinit(gpa);
        doc.pieces.deinit(gpa);
        doc.grids.deinit(gpa);
        doc.fence_wrap.deinit(gpa);
        doc.code_scrolls.deinit(gpa);
        doc.table_scrolls.deinit(gpa);
        doc.* = undefined;
    }

    pub fn reset(doc: *Document) void {
        doc.source.clearRetainingCapacity();
        doc.spans.clearRetainingCapacity();
        doc.lines.clearRetainingCapacity();
        doc.pieces.clearRetainingCapacity();
        doc.grids.clearRetainingCapacity();
        doc.fence_wrap.clearRetainingCapacity();
        doc.code_scrolls.clearRetainingCapacity();
        doc.table_scrolls.clearRetainingCapacity();
        doc.custom_count = 0;
        doc.custom_source = .empty;
        doc.layout_valid = false;
        doc.layout_dirty = false;
        doc.laid_out = 0;
        doc.last_list = .none;
        doc.hbar_grab = 0;
        doc.selection.clear();
        doc.pending_web_len = 0;
        doc.pending_source_len = 0;
        doc.pending_source_line = null;
    }

    pub fn has_source(doc: *const Document) bool {
        return doc.source.items.len > 0;
    }

    pub fn set_source(
        doc: *Document,
        gpa: std.mem.Allocator,
        text: []const u8,
        spans: []const CodeSpan,
    ) std.mem.Allocator.Error!void {
        try doc.source.ensureTotalCapacity(gpa, text.len);
        try doc.spans.ensureTotalCapacity(gpa, spans.len);
        doc.source.clearRetainingCapacity();
        doc.source.appendSliceAssumeCapacity(text);
        doc.spans.clearRetainingCapacity();
        doc.spans.appendSliceAssumeCapacity(spans);
        doc.lines.clearRetainingCapacity();
        doc.grids.clearRetainingCapacity();
        doc.fence_wrap.clearRetainingCapacity();
        doc.code_scrolls.clearRetainingCapacity();
        doc.custom_count = 0;
        doc.custom_source = .empty;
        doc.layout_valid = false;
        doc.layout_dirty = false;
        doc.selection.clear();
        doc.pending_web_len = 0;
        doc.pending_source_len = 0;
        doc.pending_source_line = null;
    }

    pub fn take_web_url(doc: *Document) ?[:0]const u8 {
        if (doc.pending_web_len == 0) return null;
        const len = doc.pending_web_len;
        doc.pending_web_len = 0;
        return doc.pending_web_buf[0..len :0];
    }

    pub fn take_source(doc: *Document) ?markdown.SourceTarget {
        if (doc.pending_source_len == 0) return null;
        const len = doc.pending_source_len;
        const line = doc.pending_source_line;
        doc.pending_source_len = 0;
        doc.pending_source_line = null;
        return .{
            .path = doc.pending_source_buf[0..len],
            .line = line,
        };
    }

    fn record_web_url(doc: *Document, url: markdown.WebUrl) void {
        if (url.bytes.len == 0 or url.bytes.len + 1 > doc.pending_web_buf.len) return;
        @memcpy(doc.pending_web_buf[0..url.bytes.len], url.bytes);
        doc.pending_web_buf[url.bytes.len] = 0;
        doc.pending_web_len = @intCast(url.bytes.len);
    }

    fn record_source_target(doc: *Document, target: markdown.SourceTarget) void {
        if (target.path.len == 0 or target.path.len > doc.pending_source_buf.len) return;
        @memcpy(doc.pending_source_buf[0..target.path.len], target.path);
        doc.pending_source_len = @intCast(target.path.len);
        doc.pending_source_line = target.line;
    }

    fn fence_wraps(doc: *const Document, block_start: u32, default_wrap: bool) bool {
        return doc.fence_wrap.get(block_start) orelse default_wrap;
    }

    fn ensure_layout(
        doc: *Document,
        gpa: std.mem.Allocator,
        ctx: *const Context,
        width: f32,
        options: DocumentOptions,
    ) std.mem.Allocator.Error!void {
        const scale = if (ctx.metrics.unit == .pixel) rich_scale(ctx) else 0;
        const density = @max(1, ctx.metrics.density);
        if (doc.layout_valid and !doc.layout_dirty and
            @abs(doc.layout_width - width) <= 0.5 and
            doc.layout_scale == scale and
            doc.layout_wrap == options.wrap_lines)
        {
            return;
        }
        doc.laid_out += 1;
        doc.lines.clearRetainingCapacity();
        doc.grids.clearRetainingCapacity();
        doc.custom_count = 0;
        const body = doc.source.items;
        const measure = ctx.measure orelse {
            doc.layout_valid = true;
            doc.layout_dirty = false;
            doc.layout_width = width;
            doc.layout_scale = scale;
            doc.layout_wrap = options.wrap_lines;
            return;
        };

        var runs_buf: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        var lines = markdown.Lines.init(body, true);
        var block_start: u32 = 0;
        var fence_left_pad: f32 = rich.FENCE_PAD_X * scale;

        while (lines.next()) |line| {
            if (doc.lines.items.len >= DOC_LINES_MAX) break;
            const part = lines.bytes(line);
            var base: DocLine = .{
                .start = line.start,
                .len = line.len,
            };
            var content = part;
            var line_width = width;

            const runs: []const text_wrap.Run = switch (line.kind) {
                .fence => {
                    if (!lines.in_code) {
                        fence_left_pad = rich.FENCE_PAD_X * scale;
                        continue;
                    }
                    const language = std.mem.trim(u8, part, " `\t");
                    block_start = line.start;
                    base.block_start = block_start;
                    fence_left_pad = rich.FENCE_PAD_X * scale;
                    if (scale > 0 and language.len > 0) {
                        var fscan = lines;
                        var code_lines: u32 = 0;
                        for (0..DOC_LINES_MAX) |_| {
                            const next = fscan.next() orelse break;
                            if (next.kind != .code) break;
                            code_lines += 1;
                        }
                        const gw = code_gutter_width(ctx, code_lines);
                        if (gw > 0 and code_lines > 0) {
                            fence_left_pad = gw + ctx.metrics.gap(.sm);
                        }
                    }
                    if (options.fence_plugin) |plugin| {
                        if (doc.custom_count < CUSTOM_FENCE_MAX) {
                            if (lines.closed_fence(CUSTOM_FENCE_LINES_MAX)) |fence| {
                                const from = lines.position;
                                const fbody = lines.text[from..fence.end];
                                if (plugin.measure(ctx, language, fbody)) |diag_h| {
                                    const idx = doc.custom_count;
                                    doc.custom_entries[idx] = .{
                                        .diagram_height = diag_h,
                                        .source_height = measure_custom_source(ctx, fbody),
                                    };
                                    doc.custom_count += 1;
                                    base.kind = .custom_fence;
                                    base.start = from;
                                    base.len = fence.end - from;
                                    base.custom_index = idx;
                                    const lang_off: u32 = @intCast(language.ptr - part.ptr);
                                    base.lang_start = line.start + lang_off;
                                    const max_u16 = std.math.maxInt(u16);
                                    base.lang_len = @intCast(@min(language.len, max_u16));
                                    try doc.lines.append(gpa, base);
                                    lines = fence.after;
                                    continue;
                                }
                            }
                        }
                    }
                    base.kind = .language;
                    base.fence_icon = fence_icon(language);
                    base.start += @intCast(language.ptr - part.ptr);
                    base.len = @intCast(language.len);
                    try doc.lines.append(gpa, base);
                    continue;
                },
                .quote => runs: {
                    base.kind = .quote;
                    base.start += 2;
                    base.len -= 2;
                    content = part[2..];
                    line_width -= doc_measure_width(measure, "│ ");
                    break :runs doc_inline_runs(
                        measure,
                        scale,
                        options.paths,
                        content,
                        line_width,
                        &runs_buf,
                    );
                },
                .table_head, .table_body => {
                    if (line.kind == .table_head) {
                        base.kind = .table_head;
                        const cells = markdown.table_cells(part);
                        block_start = line.start;
                        var grid: DocGrid = .{ .aligns = lines.table_aligns };
                        if (scale > 0) {
                            grid.measure(&cells, measure, scale, density, options.paths, true);
                        }
                        var scan = lines;
                        for (0..DOC_LINES_MAX) |_| {
                            const next = scan.next() orelse break;
                            if (next.kind != .table_body) break;
                            const values = markdown.table_cells_for(scan.bytes(next), cells.count);
                            if (scale > 0) {
                                grid.measure(
                                    &values,
                                    measure,
                                    scale,
                                    density,
                                    options.paths,
                                    false,
                                );
                            }
                        }
                        if (scale > 0) {
                            grid.fit(cells.count, width, rich.TABLE_COL_MIN_CAP * scale);
                            try doc.grids.put(gpa, block_start, grid);
                        }
                    } else {
                        base.kind = .table_body;
                    }
                    base.block_start = block_start;
                    if (scale > 0) if (doc.grids.get(block_start)) |grid| {
                        const is_head = line.kind == .table_head;
                        base.table_lines = try doc.measure_table_lines(
                            gpa,
                            measure,
                            scale,
                            options.paths,
                            &grid,
                            part,
                            is_head,
                        );
                    };
                    try doc.lines.append(gpa, base);
                    continue;
                },
                .code => {
                    base.kind = .code;
                    base.block_start = block_start;
                    if (scale > 0 and doc.fence_wraps(block_start, options.wrap_lines)) {
                        const code_runs = doc_plain_runs(content, .mono, &runs_buf);
                        const inner = @max(1, width - fence_left_pad - rich.FENCE_PAD_X * scale);
                        try doc.append_pieces(gpa, measure, base, content, code_runs, inner);
                        continue;
                    }
                    base.piece_end = line.len;
                    try doc.lines.append(gpa, base);
                    continue;
                },
                .rule => {
                    base.kind = .rule;
                    try doc.lines.append(gpa, base);
                    continue;
                },
                .heading => runs: {
                    base.kind = .heading;
                    const heading = markdown.heading_of(part).?;
                    base.heading_level = heading.level;
                    content = heading.content;
                    break :runs doc_inline_runs_role(
                        measure,
                        scale,
                        options.paths,
                        content,
                        heading_role(heading.level),
                        line_width,
                        &runs_buf,
                    );
                },
                .list => runs: {
                    base.kind = .list;
                    const item = markdown.list_item_of(part).?;
                    content = item.content;
                    var bullet_buf: [16]u8 = undefined;
                    line_width -= doc_measure_width(measure, item.indent);
                    line_width -= if (scale > 0)
                        rich.LIST_INDENT * scale
                    else
                        doc_measure_width(measure, bullet_of(item, &bullet_buf));
                    break :runs doc_inline_runs(
                        measure,
                        scale,
                        options.paths,
                        content,
                        line_width,
                        &runs_buf,
                    );
                },
                .text => runs: {
                    if (line.len == 0) {
                        try doc.lines.append(gpa, base);
                        continue;
                    }
                    break :runs doc_inline_runs(
                        measure,
                        scale,
                        options.paths,
                        content,
                        line_width,
                        &runs_buf,
                    );
                },
            };

            try doc.append_pieces(gpa, measure, base, content, runs, @max(1, line_width));
        }

        doc.layout_valid = true;
        doc.layout_dirty = false;
        doc.layout_width = width;
        doc.layout_scale = scale;
        doc.layout_wrap = options.wrap_lines;
    }

    fn append_pieces(
        doc: *Document,
        gpa: std.mem.Allocator,
        measure: context.MeasureText,
        base: DocLine,
        content: []const u8,
        runs: []const text_wrap.Run,
        width: f32,
    ) std.mem.Allocator.Error!void {
        doc.pieces.clearRetainingCapacity();
        try text_wrap.wrap(gpa, measure, content, runs, width, &doc.pieces);
        try doc.lines.ensureUnusedCapacity(gpa, doc.pieces.items.len);
        for (doc.pieces.items, 0..) |piece, idx| {
            var line = base;
            line.piece_start = piece.start;
            line.piece_end = piece.end;
            line.continued = idx > 0;
            doc.lines.appendAssumeCapacity(line);
        }
    }

    fn measure_table_lines(
        doc: *Document,
        gpa: std.mem.Allocator,
        measure: context.MeasureText,
        scale: f32,
        paths: ?PathCheck,
        grid: *const DocGrid,
        part: []const u8,
        head: bool,
    ) std.mem.Allocator.Error!u16 {
        const cells = markdown.table_cells_for(part, grid.columns);
        var tallest: usize = 1;
        for (cells.values[0..cells.count], 0..) |cell, col| {
            const clipped = markdown.clip_utf8(cell, LINE_BYTES_MAX);
            try doc.wrap_cell(gpa, measure, scale, paths, grid, col, clipped, head);
            tallest = @max(tallest, doc.pieces.items.len);
        }
        return @intCast(@min(tallest, TABLE_CELL_LINES_MAX));
    }

    fn wrap_cell(
        doc: *Document,
        gpa: std.mem.Allocator,
        measure: context.MeasureText,
        scale: f32,
        paths: ?PathCheck,
        grid: *const DocGrid,
        col: usize,
        shown: []const u8,
        head: bool,
    ) std.mem.Allocator.Error!void {
        const inner = grid.inner(col, scale);
        var buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        const runs = doc_cell_runs(measure, scale, paths, shown, head, inner, &buffer);
        doc.pieces.clearRetainingCapacity();
        try text_wrap.wrap(gpa, measure, shown, runs, inner, &doc.pieces);
    }

    fn line_bytes(doc: *const Document, line: DocLine) []const u8 {
        if (line.start + line.len > doc.source.items.len) return "";
        return doc.source.items[line.start..][0..line.len];
    }

    fn doc_band(doc: *const Document, ctx: *const Context, index: u32) DocBand {
        const n: u32 = @intCast(doc.lines.items.len);
        if (index >= n) return .{ .body = ctx.metrics.line };
        if (ctx.metrics.unit == .cell) return .{ .body = ctx.metrics.line };
        const s = &ctx.metrics.chat;
        const scale = rich_scale(ctx);
        const line = doc.lines.items[index];
        const prev: ?DocLine = if (index > 0) doc.lines.items[index - 1] else null;
        const next: ?DocLine = if (index + 1 < n) doc.lines.items[index + 1] else null;
        const last = next == null;
        var b: DocBand = .{ .body = s.body_line };
        switch (line.kind) {
            .language => b.body = rich.FENCE_HEADER * scale,
            .code => b.body = rich.MONO_PITCH * scale,
            .custom_fence => {
                const entry = doc.custom_entries[line.custom_index];
                const body_h = if (doc.custom_source.isSet(line.custom_index))
                    entry.source_height
                else
                    entry.diagram_height;
                b.body = body_h + CUSTOM_CHROME_HEIGHT * scale;
            },
            .table_head, .table_body => {
                const row_lines: f32 = @floatFromInt(@max(line.table_lines, 1));
                b.body = row_lines * s.body_line + 2 * rich.TABLE_PAD_Y * scale;
            },
            .heading => {
                if (line.heading_level >= 1 and line.heading_level <= 3) {
                    b.body = s.heading_line[line.heading_level - 1];
                }
            },
            .text => if (line.len == 0) {
                b.body = 0;
            },
            .list, .quote, .rule => {},
        }
        if (prev != null and !line.continued and b.body > 0) {
            const p = prev.?;
            if (line.kind == .list and p.kind == .list) {
                b.before = s.item;
            } else if (p.kind == .heading or line.kind == .heading or
                (p.kind == .text and p.len == 0) or
                (p.kind != line.kind and line.kind != .code and line.kind != .table_body))
            {
                b.before = s.block;
                if (line.kind == .heading) b.before += s.heading_lead;
            }
        }
        if ((line.kind == .code or line.kind == .language) and
            (last or next.?.kind != .code))
        {
            b.after += rich.FENCE_PAD_Y * scale;
        }
        return b;
    }

    fn fence_bottom(doc: *const Document, ctx: *const Context, index: u32) f32 {
        const n: u32 = @intCast(doc.lines.items.len);
        const line = doc.lines.items[index];
        const next: ?DocLine = if (index + 1 < n) doc.lines.items[index + 1] else null;
        if ((line.kind == .code or line.kind == .language) and
            (next == null or next.?.kind != .code))
        {
            return rich.FENCE_PAD_Y * rich_scale(ctx);
        }
        return 0;
    }

    fn first_ending_at(
        doc: *const Document,
        ctx: *const Context,
        last_index: u32,
        height: f32,
    ) u32 {
        const n: u32 = @intCast(doc.lines.items.len);
        if (n == 0) return 0;
        var first = @min(last_index, n - 1);
        var used = doc.doc_band(ctx, first).total();
        while (first > 0) {
            const prev_h = doc.doc_band(ctx, first - 1).total();
            if (used + prev_h > height) break;
            first -= 1;
            used += prev_h;
        }
        return first;
    }

    pub fn draw(
        doc: *Document,
        gpa: std.mem.Allocator,
        ctx: *Context,
        width: f32,
        height: f32,
        options: DocumentOptions,
    ) DocumentError!void {
        doc.laid_out = 0;
        const body = doc.source.items;
        try doc.selection.input(ctx, body, doc.last_list, options.wheel_area, !options.has_dialog);
        doc.selection.begin(ctx);
        try doc.ensure_layout(gpa, ctx, width, options);

        const count: u32 = @intCast(doc.lines.items.len);
        const line_h = @max(1, ctx.metrics.line);
        const row_budget: u16 = @intFromFloat(@min(
            @as(f32, @floatFromInt(VISIBLE_BUDGET_MAX)),
            @max(1, @ceil(height / line_h)),
        ));
        const cells = ctx.metrics.unit == .cell;
        const last_first = if (!cells and count > 0)
            doc.first_ending_at(ctx, count - 1, height)
        else
            0;

        const edge = doc.selection.edge;
        const reach = 40 * rich_scale(ctx);
        const nudge = if (edge == 0 or line_h <= 0)
            0
        else
            std.math.clamp(edge, -reach, reach) / 2 / line_h;
        var window = try scroll_file.scroll_list_begin(ctx, @src(), count, .{
            .key = .{ .text = options.document_key },
            .tag = options.scroll_tag,
            .rows = row_budget,
            .row_height = height / @as(f32, @floatFromInt(row_budget)),
            .width = .{ .fixed = width },
            .wheel_area = options.wheel_area,
            .nudge = nudge,
            .measured = if (cells) null else .{ .last_first = last_first, .reveal_first = 0 },
        });
        if ((edge < 0 and window.first > 0) or (edge > 0 and window.end < count)) {
            ctx.refresh(@src());
        }
        defer scroll_file.scroll_list_end(ctx);
        doc.last_list = window.id;

        if (!cells) {
            window.end = window.first;
            var used: f32 = 0;
            while (window.end < count and used < height) : (window.end += 1) {
                used += doc.doc_band(ctx, window.end).total();
            }
        }

        const body_group = try ctx.make_id(@src(), .none);
        const body_scope = try begin_body(ctx, body_group, options.tag);
        defer body_scope.end(ctx);

        const body_hash = std.hash.Wyhash.hash(0x4d44_4443, body[0..@min(body.len, 64)]);
        const marks: TextMarks = .{
            .body = body,
            .selected = doc.selection.ordered(body.len),
        };
        var sideways = window.sideways;
        var index = window.first;
        while (index < window.end) : (index += 1) {
            const line = doc.lines.items[index];
            const b = doc.doc_band(ctx, index);
            try doc_vertical_gap(ctx, @src(), index, b.before);
            if (b.body == 0) continue;

            if (!cells and line.kind == .custom_fence) {
                try doc.draw_custom_fence(ctx, line, index, width, b.body, options.fence_plugin);
                continue;
            }
            if (!cells and (line.kind == .language or line.kind == .code)) {
                index = try doc.draw_doc_fence(
                    gpa,
                    ctx,
                    index,
                    window.end,
                    width,
                    options.wrap_lines,
                    marks,
                    &sideways,
                );
                const tail = doc.doc_band(ctx, index);
                const pad = doc.fence_bottom(ctx, index);
                try doc_vertical_gap(ctx, @src(), index, tail.after - pad);
                continue;
            }
            if (!cells and (line.kind == .table_head or line.kind == .table_body)) {
                index = try doc.draw_doc_table(
                    gpa,
                    ctx,
                    index,
                    window.end,
                    width,
                    body_hash,
                    marks,
                    options,
                    &sideways,
                );
                const tail = doc.doc_band(ctx, index);
                try doc_vertical_gap(ctx, @src(), index, tail.after);
                continue;
            }

            const row_id = try ctx.make_id(@src(), .{ .number = index });
            const row_open = elements.open(ctx);
            const row_box = div().with_id(row_id).w(.{ .percent = 1 })
                .h(.{ .fixed = b.body }).gap(.none);
            if (line.kind == .rule) _ = row_box.items_center();
            const row_tree = try row_open.begin_and_close(ctx, row_box);
            try doc.draw_doc_line(ctx, line, body_hash, marks, options);
            row_tree.end(ctx);
            try doc_vertical_gap(ctx, @src(), index, b.after);
        }
    }

    fn draw_doc_line(
        doc: *Document,
        ctx: *Context,
        line: DocLine,
        body_hash: u64,
        marks: TextMarks,
        options: DocumentOptions,
    ) Error!void {
        const part = doc.line_bytes(line);
        var link_opts: LinkOptions = .{
            .row_hash = body_hash,
            .body_base = @intFromPtr(doc.source.items.ptr),
            .list_clip = doc.last_list,
            .record_runs = ctx.metrics.unit == .pixel,
        };
        var events: InlineEvents = .{};
        switch (line.kind) {
            .heading => {
                const heading = markdown.heading_of(part).?;
                link_opts.file_chip_mask = doc_path_mask(
                    heading.content,
                    line.piece_start,
                    line.piece_end,
                    options.paths,
                );
                try draw_heading_span(
                    ctx,
                    heading.content,
                    line.piece_start,
                    line.piece_end,
                    heading.level,
                    .strong,
                    marks,
                    link_opts,
                    &events,
                );
            },
            .quote => {
                const mask = doc_path_mask(part, line.piece_start, line.piece_end, options.paths);
                link_opts.file_chip_mask = mask;
                try draw_quote(
                    ctx,
                    part,
                    line.piece_start,
                    line.piece_end,
                    .text,
                    marks,
                    link_opts,
                    &events,
                );
            },
            .list => {
                const item = markdown.list_item_of(part).?;
                const mask = doc_path_mask(
                    item.content,
                    line.piece_start,
                    line.piece_end,
                    options.paths,
                );
                link_opts.file_chip_mask = mask;
                try draw_list_item(
                    ctx,
                    item,
                    line.continued,
                    line.piece_start,
                    line.piece_end,
                    .text,
                    marks,
                    link_opts,
                    &events,
                );
            },
            .rule => try draw_rule(ctx),
            .text => {
                const mask = doc_path_mask(part, line.piece_start, line.piece_end, options.paths);
                link_opts.file_chip_mask = mask;
                try draw_inline(
                    ctx,
                    part,
                    line.piece_start,
                    line.piece_end,
                    .text,
                    marks,
                    link_opts,
                    &events,
                );
            },
            .code, .language => {
                const raw = part[line.piece_start..line.piece_end];
                const piece = markdown.clip_utf8(raw, LINE_BYTES_MAX);
                const off = line.start + line.piece_start;
                try draw_code_line(ctx, piece, 0, off, doc.spans.items, .text, marks);
            },
            .table_head, .table_body, .custom_fence => {},
        }
        doc.collect_inline_events(&events);
    }

    fn collect_inline_events(doc: *Document, events: *const InlineEvents) void {
        for (events.runs[0..events.run_count]) |r| {
            doc.selection.add_run(.{
                .box = r.id,
                .start = r.start,
                .end = r.start + r.len,
                .role = r.role,
            });
        }
        for (events.skip_chips[0..events.skip_count]) |skip| {
            doc.selection.add_skip(skip);
        }
        if (events.clicked_url) |url| doc.record_web_url(url);
        if (events.clicked_chip_text.len > 0) {
            var path_buf: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined;
            if (markdown.SourceTarget.parse_into(&path_buf, events.clicked_chip_text)) |target| {
                doc.record_source_target(target);
            }
        }
    }

    fn draw_doc_fence(
        doc: *Document,
        gpa: std.mem.Allocator,
        ctx: *Context,
        first: u32,
        end: u32,
        width: f32,
        wrap_lines: bool,
        marks: TextMarks,
        sideways: *f32,
    ) DocumentError!u32 {
        const initial = doc.lines.items[first];
        const key = initial.block_start;
        const scale = rich_scale(ctx);
        const pad_x = rich.FENCE_PAD_X * scale;
        // Scan full fence bounds across `doc.lines` (not viewport-clipped `first..end`) so the
        // language header, gutter width, and source line numbers remain invariant during scroll.
        var fence_start = first;
        while (fence_start > 0) {
            const prev = doc.lines.items[fence_start - 1];
            if ((prev.kind != .language and prev.kind != .code) or prev.block_start != key) break;
            fence_start -= 1;
        }
        const fence_head = doc.lines.items[fence_start];
        const has_lang = fence_head.kind == .language and doc.line_bytes(fence_head).len > 0;
        var code_line_count: u32 = 0;
        var pre_code_lines: u32 = 0;
        if (has_lang) {
            const total_doc_lines: u32 = @intCast(doc.lines.items.len);
            var cscan = fence_start;
            while (cscan < total_doc_lines) : (cscan += 1) {
                const sl = doc.lines.items[cscan];
                if (cscan != fence_start and (sl.kind != .code or sl.block_start != key)) break;
                if (sl.kind == .code and sl.piece_start == 0) {
                    code_line_count += 1;
                    if (cscan < first) pre_code_lines += 1;
                }
            }
        }
        const gutter_w: f32 = if (has_lang and code_line_count > 0)
            code_gutter_width(ctx, code_line_count)
        else
            0;
        const left_pad: f32 = if (gutter_w > 0) gutter_w + ctx.metrics.gap(.sm) else pad_x;
        const view_w = @max(width - left_pad - pad_x, 0);
        const cell_w = ctx.text_advance(.mono, " ");
        const wrapped = doc.fence_wraps(key, wrap_lines);
        const card = try ctx.make_id(@src(), .{ .number = key });
        const card_scope = try begin_fence_card(ctx, card, width);
        const card_target = ctx.target_of(card);
        const hovered = if (card_target) |target| ctx.hovered(target) else false;
        const bar_id = try ctx.make_id(@src(), .none);
        var scroll: markdown.CodeScroll = .{ .view_width = view_w };
        if (!wrapped) {
            var widest: f32 = 0;
            var scan = first;
            while (scan < end) : (scan += 1) {
                const sl = doc.lines.items[scan];
                if (scan != first and (sl.kind != .code or sl.block_start != key)) break;
                if (sl.kind != .code) continue;
                const slice = doc.line_bytes(sl)[sl.piece_start..sl.piece_end];
                const sp = markdown.clip_utf8(slice, LINE_BYTES_MAX);
                const cols = markdown.tab_fwd(sp, sp.len);
                widest = @max(widest, @as(f32, @floatFromInt(cols)) * cell_w);
            }
            const gop = try doc.code_scrolls.getOrPutValue(gpa, key, .{});
            gop.value_ptr.view_width = view_w;
            gop.value_ptr.content_width = widest;
            gop.value_ptr.clamp_offset(gop.value_ptr.offset);
            if (hovered and sideways.* != 0) {
                if (gop.value_ptr.wheel(sideways.* * WHEEL_PX * scale)) ctx.refresh(@src());
                sideways.* = 0;
            }
            if (card_target) |target| {
                var bar: OverlayBar = .{
                    .offset = gop.value_ptr.offset,
                    .view_width = gop.value_ptr.view_width,
                    .content_width = gop.value_ptr.content_width,
                };
                OverlayBar.drag(&doc.hbar_grab, ctx, bar_id, target.box, &bar);
                gop.value_ptr.clamp_offset(bar.offset);
                doc.selection.add_skip(bar_id);
            }
            scroll = gop.value_ptr.*;
        }

        var i = first;
        var src_line_no: u32 = pre_code_lines;
        while (i < end) : (i += 1) {
            const line = doc.lines.items[i];
            if (i != first and (line.kind != .code or line.block_start != key)) break;
            const height = doc.doc_band(ctx, i).body;
            const lane = try ctx.make_id(@src(), .{ .number = i });
            if (line.kind == .language) {
                const raw_lang = doc.line_bytes(line);
                const lang_end = std.mem.findAny(u8, raw_lang, " \t") orelse raw_lang.len;
                const lang_word = raw_lang[0..lang_end];
                const fbody = doc_fence_body(doc.source.items, key);
                doc.selection.add_skip(lane);
                switch (try draw_fence_header(
                    ctx,
                    lane,
                    height,
                    pad_x,
                    line.fence_icon,
                    raw_lang,
                    lang_word,
                    fbody,
                    hovered,
                    wrapped,
                    true,
                    .{ .number = key },
                )) {
                    .none, .run => {},
                    .toggle_wrap => {
                        const next = !wrapped;
                        try doc.fence_wrap.put(gpa, key, next);
                        if (next) _ = doc.code_scrolls.remove(key);
                        doc.layout_dirty = true;
                        ctx.refresh(@src());
                    },
                }
                continue;
            }
            if (line.piece_start == 0) src_line_no += 1;
            const lane_tree = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(lane).w(.grow).h(.{ .fixed = height }).items_center(),
            );
            if (gutter_w > 0) {
                if (line.piece_start == 0) {
                    try draw_code_gutter(ctx, src_line_no, gutter_w);
                } else {
                    try Gap.put_w(ctx, @src(), gutter_w);
                }
                try Gap.put_w(ctx, @src(), ctx.metrics.gap(.sm));
            } else {
                try Gap.put_w(ctx, @src(), pad_x);
            }
            const raw_part = doc.line_bytes(line)[line.piece_start..line.piece_end];
            const piece = markdown.clip_utf8(raw_part, LINE_BYTES_MAX);
            if (!wrapped) {
                const vis = markdown.code_visible_range(piece, scroll.offset, view_w, cell_w);
                const visible = vis.slice(piece);
                if (piece.len > 0) {
                    doc.selection.add_run(.{
                        .box = lane,
                        .start = line.start + line.piece_start,
                        .end = line.start + line.piece_start + @as(u32, @intCast(piece.len)),
                        .role = .mono,
                        .left_inset = left_pad,
                        .scroll_x = scroll.offset,
                        .clipped_code = true,
                    });
                }
                try draw_code_line(
                    ctx,
                    visible,
                    0,
                    line.start + line.piece_start + @as(u32, @intCast(vis.start)),
                    doc.spans.items,
                    .text,
                    marks,
                );
            } else {
                if (piece.len > 0) {
                    doc.selection.add_run(.{
                        .box = lane,
                        .start = line.start + line.piece_start,
                        .end = line.start + line.piece_start + @as(u32, @intCast(piece.len)),
                        .role = .mono,
                        .left_inset = left_pad,
                    });
                }
                try draw_code_line(
                    ctx,
                    piece,
                    0,
                    line.start + line.piece_start,
                    doc.spans.items,
                    .text,
                    marks,
                );
            }
            lane_tree.end(ctx);
        }
        try doc_vertical_gap(ctx, @src(), i, doc.fence_bottom(ctx, i - 1));
        if (card_target) |target| {
            if (!wrapped) {
                const bar: OverlayBar = .{
                    .offset = scroll.offset,
                    .view_width = scroll.view_width,
                    .content_width = scroll.content_width,
                };
                try OverlayBar.draw(ctx, bar_id, "code_hbar", target.box, hovered, bar);
            }
        }
        card_scope.end(ctx);
        return i - 1;
    }

    fn draw_doc_table(
        doc: *Document,
        gpa: std.mem.Allocator,
        ctx: *Context,
        first: u32,
        end: u32,
        width: f32,
        body_hash: u64,
        marks: TextMarks,
        options: DocumentOptions,
        sideways: *f32,
    ) DocumentError!u32 {
        const initial = doc.lines.items[first];
        const key = initial.block_start;
        const grid = doc.grids.get(key) orelse return first;
        const columns = grid.columns;
        const scale = rich_scale(ctx);
        const measure = ctx.measure orelse return first;
        var stop = first + 1;
        while (stop < end) : (stop += 1) {
            if (doc.lines.items[stop].kind != .table_body) break;
        }
        var total_h: f32 = 0;
        for (first..stop) |i| total_h += doc.doc_band(ctx, @intCast(i)).body;
        const scrollable = width > 0 and grid.total > width + 0.5;
        var view_tree: ?elements.Tree = null;
        var shift_tree: ?elements.Tree = null;
        var view_target: ?context.Target = null;
        var view_hovered = false;
        var table_bar_id: Id = .none;
        var table_scroll: markdown.CodeScroll = .{
            .view_width = width,
            .content_width = grid.total,
        };
        var copy_anchor: Id = .none;
        if (scrollable) {
            const view_id = try ctx.make_id(@src(), .{ .number = first });
            view_target = ctx.target_of(view_id);
            view_hovered = if (view_target) |target| ctx.hovered(target) else false;
            table_bar_id = try ctx.make_id(@src(), .{ .number = first });
            const gop = try doc.table_scrolls.getOrPutValue(gpa, key, .{});
            gop.value_ptr.view_width = width;
            gop.value_ptr.content_width = grid.total;
            gop.value_ptr.clamp_offset(gop.value_ptr.offset);
            if (view_hovered and sideways.* != 0) {
                if (gop.value_ptr.wheel(sideways.* * WHEEL_PX * scale)) ctx.refresh(@src());
                sideways.* = 0;
            }
            if (view_target) |target| {
                var bar: OverlayBar = .{
                    .offset = gop.value_ptr.offset,
                    .view_width = gop.value_ptr.view_width,
                    .content_width = gop.value_ptr.content_width,
                };
                OverlayBar.drag(&doc.hbar_grab, ctx, table_bar_id, target.box, &bar);
                gop.value_ptr.clamp_offset(bar.offset);
                doc.selection.add_skip(table_bar_id);
            }
            table_scroll = gop.value_ptr.*;
            view_tree = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(view_id).w(.{ .fixed = width }).h(.{ .fixed = total_h })
                    .overflow_x_hidden(),
            );
            shift_tree = try elements.open(ctx).begin_and_close(
                ctx,
                div().w(.{ .fixed = width }).h(.{ .fixed = total_h })
                    .overflow_x_hidden()
                    .child_offset(-table_scroll.offset, 0),
            );
            copy_anchor = view_id;
        } else {
            _ = doc.table_scrolls.remove(key);
        }
        const card_id = try ctx.make_id(@src(), .{ .number = first });
        const card_hovered = try begin_table_card(
            ctx,
            card_id,
            grid.total,
            total_h,
            grid.widths[0..columns],
        );
        if (!scrollable) copy_anchor = card_id;
        var y: f32 = 0;
        for (first..stop) |i| {
            const pitch = doc.doc_band(ctx, @intCast(i)).body;
            const head = i == first and initial.kind == .table_head;
            if (i != first) try draw_grid_rule(ctx, columns + i, 0, y, grid.total, scale);
            y += pitch;
            if (head and stop == first + 1) {
                try draw_grid_rule(ctx, columns + stop, 0, y - scale, grid.total, scale);
            }
            var tree = elements.open(ctx);
            defer tree.close();
            var row_el = div().key(i).w(.{ .fixed = grid.total }).h(.{ .fixed = pitch });
            if (head) {
                row_el = row_el.bg(.raised).rounded(.round);
                if (stop > first + 1) row_el = row_el.square_bottom();
            }
            var line_box = try tree.begin(ctx, row_el);
            defer line_box.end(ctx);
            const cells = markdown.table_cells_for(doc.line_bytes(doc.lines.items[i]), columns);
            for (cells.values[0..cells.count], 0..) |cell, j| {
                const col_id = try ctx.make_id(@src(), .{ .number = j });
                const inner_w = grid.inner(j, scale);
                var cell_box = try line_box.begin(ctx, div().with_id(col_id)
                    .w(.{ .fixed = grid.widths[j] }).h(.grow).overflow_x_hidden());
                try cell_box.lower(ctx, Gap.w(rich.TABLE_PAD_X * scale));
                var text_box = try cell_box.begin(ctx, div().flex_col().w(.{ .fixed = inner_w }));
                try text_box.lower(ctx, Gap.h(rich.TABLE_PAD_Y * scale));
                const shown = markdown.clip_utf8(cell, LINE_BYTES_MAX);
                try doc.wrap_cell(gpa, measure, scale, options.paths, &grid, j, shown, head);
                const shown_lines = @min(doc.pieces.items.len, TABLE_CELL_LINES_MAX);
                for (doc.pieces.items[0..shown_lines], 0..) |piece, k| {
                    var piece_box = try text_box.begin(ctx, align_row(
                        div().key(k).w(.{ .fixed = inner_w })
                            .h(.{ .fixed = ctx.metrics.chat.body_line }).items_center(),
                        grid.aligns[j],
                    ));
                    const mask = doc_path_mask(shown, piece.start, piece.end, options.paths);
                    const link_opts: LinkOptions = .{
                        .row_hash = body_hash,
                        .body_base = @intFromPtr(doc.source.items.ptr),
                        .list_clip = doc.last_list,
                        .column_clip = col_id,
                        .record_runs = true,
                        .unescape_pipes = true,
                        .file_chip_mask = mask,
                    };
                    var events: InlineEvents = .{};
                    try draw_inline_role(
                        ctx,
                        shown,
                        piece.start,
                        piece.end,
                        if (head) .bold else .ui,
                        .text,
                        marks,
                        link_opts,
                        &events,
                    );
                    doc.collect_inline_events(&events);
                    piece_box.end(ctx);
                }
                try text_box.lower(ctx, Gap.h(rich.TABLE_PAD_Y * scale));
                text_box.end(ctx);
                try cell_box.lower(ctx, Gap.w(rich.TABLE_PAD_X * scale));
                cell_box.end(ctx);
            }
        }
        const bar_h = ctx.metrics.chat.body_line + 2 * rich.TABLE_PAD_Y * scale;
        const bar_hovered = if (scrollable) view_hovered else card_hovered;
        if (scrollable) {
            end_table_card(ctx);
            shift_tree.?.end(ctx);
            doc.selection.add_skip(table_copy_bar_id(copy_anchor));
            try doc.handle_table_copy(gpa, ctx, key, copy_anchor, bar_hovered, bar_h);
            if (view_target) |target| {
                const bar: OverlayBar = .{
                    .offset = table_scroll.offset,
                    .view_width = table_scroll.view_width,
                    .content_width = table_scroll.content_width,
                };
                try OverlayBar.draw(ctx, table_bar_id, "table_hbar", target.box, view_hovered, bar);
            }
            view_tree.?.end(ctx);
        } else {
            doc.selection.add_skip(table_copy_bar_id(copy_anchor));
            try doc.handle_table_copy(gpa, ctx, key, copy_anchor, bar_hovered, bar_h);
            end_table_card(ctx);
        }
        return stop - 1;
    }

    fn handle_table_copy(
        doc: *Document,
        gpa: std.mem.Allocator,
        ctx: *Context,
        key: u32,
        anchor: Id,
        hovered: bool,
        bar_h: f32,
    ) DocumentError!void {
        switch (try draw_table_copy_bar(ctx, anchor, hovered, bar_h)) {
            .none => {},
            .csv => {
                const table_src = markdown.table_source(doc.source.items, key);
                var csv: std.Io.Writer.Allocating = .init(gpa);
                defer csv.deinit();
                markdown.write_table_csv(table_src, &csv.writer) catch return error.OutOfMemory;
                try ctx.copy(csv.written());
            },
            .markdown => try ctx.copy(markdown.table_source(doc.source.items, key)),
        }
    }

    fn draw_custom_fence(
        doc: *Document,
        ctx: *Context,
        line: DocLine,
        index: u32,
        width: f32,
        height: f32,
        plugin: ?FencePlugin,
    ) Error!void {
        const idx = line.custom_index;
        const show_source = doc.custom_source.isSet(idx);
        const scale = rich_scale(ctx);
        const fbody = doc.line_bytes(line);
        const lang = if (line.lang_start + line.lang_len <= doc.source.items.len)
            doc.source.items[line.lang_start..][0..line.lang_len]
        else
            "diagram";
        var tree = elements.open(ctx);
        defer tree.close();
        const card_id = try ctx.make_id(@src(), .{ .number = index });
        doc.selection.add_skip(card_id);
        var column = try tree.begin(ctx, div().with_id(card_id).flex_col().w(.{ .fixed = width })
            .h(.{ .fixed = height }).bg(.code).rounded(.card).overflow_hidden());
        defer column.end(ctx);
        const hdr_h = CUSTOM_HEADER_HEIGHT * scale;
        const header = div().at(@src()).w(.grow).h(.{ .fixed = hdr_h }).px(.sm).items_center()
            .child(elements.text(lang).text_role(.small).text_color(.muted))
            .child(div().w(.grow).h(.grow));
        const head_row = try column.begin(ctx, header);
        const action = if (show_source) "Show diagram" else "Show diagram source";
        if (try IconButton.button(ctx, @src(), .eye, .{
            .tag = "diagram_mode",
            .accessible_label = action,
            .tooltip_text = action,
            .on = !show_source,
        })) {
            doc.custom_source.toggle(idx);
            ctx.refresh(@src());
        }
        head_row.end(ctx);
        if (!show_source) {
            if (plugin) |p| {
                try p.draw(ctx, lang, fbody, width, @max(1, height - CUSTOM_CHROME_HEIGHT * scale));
            }
        } else {
            var lines = std.mem.splitScalar(u8, fbody, '\n');
            for (0..CUSTOM_FENCE_LINES_MAX) |line_no| {
                const raw = lines.next() orelse break;
                const trimmed = std.mem.trimEnd(u8, raw, "\r");
                const clean = markdown.clip_utf8(trimmed, CUSTOM_LABEL_BYTES_MAX);
                _ = try element.label(ctx, @src(), clean, .{
                    .key = .{ .number = line_no },
                    .role = .mono,
                    .wrap = .none,
                });
            }
        }
    }
};

fn measure_custom_source(ctx: *const Context, text: []const u8) f32 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var height: f32 = 0;
    for (0..CUSTOM_FENCE_LINES_MAX) |_| {
        _ = lines.next() orelse break;
        height += ctx.metrics.line;
    }
    return height;
}

fn doc_vertical_gap(ctx: *Context, comptime src: SourceLocation, key: u32, height: f32) Error!void {
    if (height <= 0) return;
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, Gap.h(height).at(src).key(key));
}

fn doc_path_mask(bytes: []const u8, from: u32, to: u32, paths: ?PathCheck) ?PathMask {
    const check = paths orelse return null;
    var buf: [PATH_SPANS_MAX]PathSpan = undefined;
    const found_count = collect_paths(bytes, from, to, &buf);
    if (found_count == 0) return null;
    var mask: PathMask = .empty;
    for (buf[0..found_count]) |span| {
        if (check.knows(span.text)) mask.set(span.index);
    }
    return mask;
}

fn doc_fence_body(source: []const u8, fence_start: u32) []const u8 {
    if (fence_start >= source.len) return "";
    const nl = std.mem.findScalarPos(u8, source, fence_start, '\n') orelse return "";
    const body_start = nl + 1;
    var lines = markdown.Lines.init(source[fence_start..], true);
    _ = lines.next() orelse return "";
    var body_end = body_start;
    while (lines.next()) |ln| {
        if (ln.kind == .fence) break;
        body_end = fence_start + ln.start + ln.len;
    }
    return source[body_start..@min(body_end, source.len)];
}
