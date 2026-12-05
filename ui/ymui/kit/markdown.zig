//! Markdown: shared kit renderer for chat replies, thinking bodies, documents and dialogs.
//! Parses with `ymui.markdown` (single parser) and renders blocks, inline spans, code fences
//! with kit `Clipboard`, aligned tables, links and selection hooks with zero per-frame
//! allocations.

const std = @import("std");
const command = @import("../command.zig");
const components = @import("../components.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const markdown = @import("../markdown.zig");
const metrics = @import("../metrics.zig");
const tooltip = @import("../tooltip.zig");
const Clipboard = @import("clipboard.zig");
const Gap = @import("gap.zig");
const IconButton = @import("icon_button.zig");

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
pub const PathMask = std.StaticBitSet(INLINE_SPANS_MAX);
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

    /// The label's box, or the enclosing row when marks divide it into pieces.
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
        const id = try ctx.make_id(src, options.key);
        const row = try elements.open(ctx).begin_and_close(ctx, div().with_id(id));
        defer row.end(ctx);
        var at: usize = 0;
        for (hits[first..], first..) |hit, i| {
            if (hit.start >= base + bytes.len) break;
            const lo = hit.start -| base;
            const hi = @min(bytes.len, hit.end - base);
            var style = options;
            style.key = .{ .number = i };
            if (at < lo) try selected_label(ctx, bytes, at, lo, select_lo, select_hi, style);
            const active = if (current) |cur| cur == i else false;
            const mark_tag = if (marks.hits.len == 0 and marks.pulse != null) "ask_pulse" else "";
            const mark = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(i)
                .tag(mark_tag).bg(if (active) .text_selection else .selection));
            _ = try element.label(ctx, @src(), bytes[lo..hi], style);
            mark.end(ctx);
            at = hi;
        }
        if (at < bytes.len) {
            try selected_label(ctx, bytes, at, bytes.len, select_lo, select_hi, options);
        }
        return id;
    }

    fn selected_label(
        ctx: *Context,
        bytes: []const u8,
        from: usize,
        to: usize,
        select_lo: usize,
        select_hi: usize,
        options: element.LabelOptions,
    ) Error!void {
        assert(from < to);
        const cut_lo = std.math.clamp(select_lo, from, to);
        const cut_hi = std.math.clamp(select_hi, cut_lo, to);
        var style = options;
        if (from < cut_lo) {
            style.key = .{ .number = from };
            _ = try element.label(ctx, @src(), bytes[from..cut_lo], style);
        }
        if (cut_lo < cut_hi) {
            style.key = .{ .number = cut_lo };
            const band = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(cut_lo)
                .bg(.text_selection));
            _ = try element.label(ctx, @src(), bytes[cut_lo..cut_hi], style);
            band.end(ctx);
        }
        if (cut_hi < to) {
            style.key = .{ .number = cut_hi };
            _ = try element.label(ctx, @src(), bytes[cut_hi..to], style);
        }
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

fn lower(ctx: *Context, window: *Window, _: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(MarkdownSlot, window.widget_of(node).data);
    var opts = slot.options;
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
    const lower_lang = std.ascii.lowerString(extension[1..], lang);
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
    const options: element.LabelOptions = .{
        .role = heading_role(level),
        .color = color,
        .wrap = .none,
    };
    try emit_label(ctx, @src(), marks, link_opts, events, content, options);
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
        try tree.lower(ctx, elements.text(bullet).text_color(.accent).whitespace_nowrap());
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
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        count += 1;
        var options: element.LabelOptions = .{
            .key = .{ .number = count },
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
                var tree = elements.open(ctx);
                defer tree.close();
                const space_box = div().key(count).w(.{ .fixed = ctx.text_advance(.ui, shown) })
                    .h(.{ .fixed = ctx.metrics.line });
                record_run(link_opts, events, try tree.lower_id(ctx, space_box), shown, .ui);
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
                options.role = .bold;
                if (color == .text) options.color = .strong;
            },
            .link => {
                if (color == .text) options.color = .accent;
                options.mods = .{ .underline = true };
                const image = start > 0 and bytes[start - 1] == '!';
                if (!image) if (markdown.WebUrl.parse(parts.url(span))) |url| {
                    options.link = url.bytes;
                    if (ctx.metrics.unit == .pixel) {
                        try draw_web_link(ctx, link_opts, events, shown, url, options);
                        continue;
                    }
                };
            },
        }
        const body = if (ctx.metrics.unit == .pixel and span.kind == .text)
            std.mem.trimEnd(u8, shown, " ")
        else
            shown;
        try emit_label(ctx, @src(), marks, link_opts, events, body, options);
        if (body.len < shown.len) {
            var tree = elements.open(ctx);
            defer tree.close();
            const rest = ctx.text_advance(.ui, shown[body.len..]);
            const id = try tree.lower_id(ctx, div().key(count).w(.{ .fixed = rest }));
            record_run(link_opts, events, id, shown[body.len..], .ui);
        }
    }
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
    const id = try marks.label_id(ctx, src, shown, options);
    record_run(link_opts, events, id, shown, options.role);
}

fn handle_file_chip(
    ctx: *Context,
    chip: Id,
    text: []const u8,
    events: *InlineEvents,
) Error!void {
    const source = markdown.SourceTarget.parse(text) orelse return;
    events.add_skip(chip);
    try tooltip.Tooltip.new(chip).text(source.path).side(.above).show(ctx);
    const target = ctx.target_of(chip) orelse return;
    if (!element.clicked(ctx, @src(), target)) return;
    events.clicked_chip_id = chip;
    events.clicked_chip_text = text;
}

fn draw_web_link(
    ctx: *Context,
    link_opts: LinkOptions,
    events: *InlineEvents,
    shown: []const u8,
    url: markdown.WebUrl,
    options: element.LabelOptions,
) Error!void {
    const hash = std.hash.Wyhash.hash;
    const addr = @intFromPtr(shown.ptr);
    const offset: u32 = if (addr >= link_opts.body_base)
        @intCast(addr - link_opts.body_base)
    else
        0;
    const key = hash(hash(hash(link_opts.row_hash, std.mem.asBytes(&offset)), shown), url.bytes);
    var tree = elements.open(ctx);
    defer tree.close();
    const id = try tree.lower_id(ctx, div().key(key).child(elements.label(shown, options)));
    record_run(link_opts, events, id, shown, options.role);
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
                if (ctx.match_point(mouse.position, target) == .yes) events.clicked_url = url;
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

/// Draws a code line with syntax highlight spans and tab expansion to 4-column stops.
pub fn draw_code_line(
    ctx: *Context,
    text: []const u8,
    from: u32,
    offset: u32,
    spans: []const CodeSpan,
    color: ColorToken,
    marks: TextMarks,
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
        const span_end = @min(span.start + span.len, end) - offset;
        const gap = text[position..span_start];
        if (std.mem.trimStart(u8, gap, " ").len > 0) {
            try draw_code_label(ctx, marks, gap, options);
            position = span_start;
            continue;
        }
        options.code = span.role;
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
        try tree.lower(ctx, div().key(base + index + 1).w(.{ .fixed = tab_width }).at(@src()));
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
    const box = div().with_id(id).tag("markdown_fence").flex_col()
        .bg(ctx.options.theme.title_fill).rounded(.card)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden();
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
    const copy_state = try Clipboard.status(ctx, lane, copy_src, copy_key);
    const held_extra = ctx.capture != .none and
        (ctx.capture == id_file.make(lane, wrap_src, .none) or
            ctx.capture == id_file.make(lane, run_src, .none));
    const focused_extra = ctx.tabs.visible and ctx.focus != .none and
        (ctx.focus == id_file.make(lane, wrap_src, .none) or
            ctx.focus == id_file.make(lane, run_src, .none));
    const active = hovered or copy_state.held or copy_state.focused or held_extra or focused_extra;
    var btns = markdown.code_buttons(language, active, copy_state.copied);
    if (!allow_wrap_run) {
        btns.show_wrap = false;
        btns.show_run = false;
    }

    const lane_open = elements.open(ctx);
    const lane_box = div().with_id(lane).w(.grow).h(.{ .fixed = height })
        .items_center().child(Gap.w(pad_x));
    if (icon != .default) {
        _ = lane_box.child(file_icon(icon));
    } else if (label_text.len > 0) {
        _ = lane_box.child(elements.text(label_text).text_role(.small).text_color(.muted)
            .whitespace_nowrap());
    }
    if (btns.show_wrap or btns.show_run or btns.show_copy) {
        _ = lane_box.child(div().w(.grow).h(.grow));
    }
    const lane_tree = try lane_open.begin_and_close(ctx, lane_box);
    defer lane_tree.end(ctx);

    var action: FenceAction = .none;
    if (btns.show_wrap) {
        if (try IconButton.button(ctx, wrap_src, .wrap, .{
            .size = .medium,
            .tag = "wrap_fence",
            .on = wrapped,
            .tooltip_text = if (wrapped) "Disable line wrap" else "Wrap lines",
        })) {
            action = .toggle_wrap;
        }
    }
    if (btns.show_run) {
        if (try IconButton.button(ctx, run_src, .play, .{
            .size = .medium,
            .tag = "run_fence",
            .tooltip_text = "Run in terminal",
        })) {
            action = .run;
        }
    }
    if (copy_state.copied) {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, elements.text("Copied").at(@src()).text_role(.small)
            .whitespace_nowrap());
    }
    if (btns.show_copy) {
        _ = try Clipboard.draw(ctx, copy_src, body, .{
            .key = copy_key,
            .size = .medium,
            .tag = "copy_fence",
            .label = "Copy code",
            .copied_label = "Copied",
        });
    }
    return action;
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

/// Floating Copy-as-CSV and Copy-as-Markdown action bar at the top right of a table header.
pub fn draw_table_copy_bar(
    ctx: *Context,
    card: Id,
    card_hovered: bool,
    bar_height: f32,
    copied: TableCopyFormat,
    deadline_ms: u64,
) Error!TableCopyFormat {
    const bar_src = @src();
    const csv_src = @src();
    const markdown_src = @src();
    const bar = id_file.make(card, bar_src, .none);
    const bar_hovered = if (ctx.target_of(bar)) |target| ctx.hovered(target) else false;
    const held = ctx.capture != .none and
        (ctx.capture == id_file.make(bar, csv_src, .none) or
            ctx.capture == id_file.make(bar, markdown_src, .none));
    if (!card_hovered and !bar_hovered and !held and copied == .none) return .none;
    const gap = ctx.metrics.gap(.sm);
    var declaration = element.box_declaration(ctx, .{
        .height = .{ .fixed = bar_height },
        .fill = .surface,
        .align_y = .center,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .right_top, .parent = .right_top },
        .clip_to = .attached_parent,
        .offset = .{ .x = -gap, .y = 0 },
        .z_index = ctx.layer.z() + 1,
    };
    try ctx.open(try ctx.make_id(bar_src, .none), declaration, .{ .color = .surface });
    defer ctx.close();
    if (copied != .none) {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, elements.text("Copied").at(@src()).text_role(.small)
            .whitespace_nowrap());
        if (deadline_ms > ctx.now_ms) ctx.wake_at(deadline_ms, @src());
    }
    if (try IconButton.button(ctx, csv_src, if (copied == .csv) .check else .file, .{
        .size = .medium,
        .tag = "copy_table_csv",
        .tooltip_text = if (copied == .csv) "" else "Copy as CSV",
    })) {
        return .csv;
    }
    const md_icon: command.Icon = if (copied == .markdown) .check else .copy;
    if (try IconButton.button(ctx, markdown_src, md_icon, .{
        .size = .medium,
        .tag = "copy_table_md",
        .tooltip_text = if (copied == .markdown) "" else "Copy as Markdown",
    })) {
        return .markdown;
    }
    return .none;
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
            .heading => {
                const h = markdown.heading_of(bytes).?;
                const h_height = heading_height(ctx, h.level);
                const row_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = h_height }),
                );
                var events: InlineEvents = .{};
                try draw_heading(
                    ctx,
                    h.content,
                    h.level,
                    options.heading_color,
                    marks,
                    link_opts,
                    &events,
                );
                row.end(ctx);
                collect_result(&result, &events);
            },
            .rule => {
                const row_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const row_h = if (pixels) ctx.metrics.chat.body_line else ctx.metrics.line;
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = row_h })
                        .items_center(),
                );
                try draw_rule(ctx);
                row.end(ctx);
            },
            .quote => {
                const row_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const row_h = if (pixels) ctx.metrics.chat.body_line else ctx.metrics.line;
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = row_h }),
                );
                const quote_body = if (bytes.len >= 2) bytes[2..] else "";
                var events: InlineEvents = .{};
                try draw_quote(
                    ctx,
                    quote_body,
                    0,
                    @intCast(quote_body.len),
                    options.color,
                    marks,
                    link_opts,
                    &events,
                );
                row.end(ctx);
                collect_result(&result, &events);
            },
            .list => {
                const item = markdown.list_item_of(bytes).?;
                const row_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const row_h = if (pixels) ctx.metrics.chat.body_line else ctx.metrics.line;
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = row_h }),
                );
                var events: InlineEvents = .{};
                try draw_list_item(
                    ctx,
                    item,
                    false,
                    0,
                    @intCast(item.content.len),
                    options.color,
                    marks,
                    link_opts,
                    &events,
                );
                row.end(ctx);
                collect_result(&result, &events);
            },
            .text, .code => {
                const row_id = try ctx.make_id(@src(), .{ .number = block_idx });
                const row_h = if (pixels) ctx.metrics.chat.body_line else ctx.metrics.line;
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = row_h }),
                );
                var events: InlineEvents = .{};
                try draw_inline(
                    ctx,
                    bytes,
                    0,
                    @intCast(bytes.len),
                    options.color,
                    marks,
                    link_opts,
                    &events,
                );
                row.end(ctx);
                collect_result(&result, &events);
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
    for (code_lines[0..code_count], 0..) |ln, i| {
        const lane_key = (@as(u64, block_idx) << 16) | (i + 1);
        const lane_id = try ctx.make_id(@src(), .{ .number = lane_key });
        const lane_tree = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(lane_id).w(.grow).h(.{ .fixed = line_h }).child(Gap.w(pad_x)),
        );
        try draw_code_line(ctx, lines.bytes(ln), 0, ln.start, &.{}, .text, marks);
        lane_tree.end(ctx);
    }
    try Gap.put_h(ctx, @src(), markdown.CODE_PAD_Y * scale);
    return next_line;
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
    const pad_x = if (ctx.metrics.unit == .pixel) rich.TABLE_PAD_X * scale else 1;
    const pad_y = if (ctx.metrics.unit == .pixel) rich.TABLE_PAD_Y * scale else 0;
    const row_h = if (ctx.metrics.unit == .pixel)
        ctx.metrics.chat.body_line + 2 * pad_y
    else
        ctx.metrics.line;

    var widths: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0);
    for (rows[0..row_count], 0..) |ln, r| {
        const cells = markdown.table_cells(lines.bytes(ln));
        const role: TextRole = if (r == 0 and ln.kind == .table_head) .bold else .ui;
        for (cells.values[0..@min(cells.count, cols)], 0..) |cell, c| {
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
        if (r > 0) try draw_grid_rule(ctx, cols + r, 0, y, total_w, scale);
        y += row_h;
        var tree = elements.open(ctx);
        defer tree.close();
        var line_box = try tree.begin(ctx, div().key(r).h(.{ .fixed = row_h }));
        defer line_box.end(ctx);
        const is_head = r == 0 and ln.kind == .table_head;
        const cells = markdown.table_cells(lines.bytes(ln));
        for (cells.values[0..@min(cells.count, cols)], 0..) |cell, c| {
            const col_id = try ctx.make_id(@src(), .{ .number = c });
            var cell_box = try line_box.begin(ctx, div().with_id(col_id)
                .w(.{ .fixed = widths[c] }).h(.grow).overflow_x_hidden().items_center());
            try cell_box.lower(ctx, Gap.w(pad_x));
            const shown = markdown.clip_utf8(cell, LINE_BYTES_MAX);
            if (is_head) {
                try marks.label(ctx, @src(), shown, .{
                    .role = .bold,
                    .wrap = .none,
                    .text_width = .advance,
                });
            } else {
                var cell_opts = link_opts;
                cell_opts.column_clip = col_id;
                var events: InlineEvents = .{};
                try draw_inline(
                    ctx,
                    shown,
                    0,
                    @intCast(shown.len),
                    options.color,
                    marks,
                    cell_opts,
                    &events,
                );
                collect_result(result, &events);
            }
            cell_box.end(ctx);
        }
    }
    return next_line;
}
