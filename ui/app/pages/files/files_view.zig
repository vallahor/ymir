//! A bounded project path list and its open source preview.
const Files = @This();
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const frame_layout = @import("../../layouts/shell/frame_layout.zig");
const SourceTarget = titan.markdown.SourceTarget;
const ImagePipeline = @import("../../services/ImagePipeline.zig");
const MarkdownPreview = @import("../chat/timeline/MarkdownPreview.zig");
const DiffView = @import("../diff/diff_view.zig").DiffView;
const DiffFind = @import("../diff/diff_find.zig");
const status_pill = @import("../diff/status_pill.zig");
const diff_body = @import("../diff/diff_body.zig");
const sel = @import("../diff/diff_selection.zig");
const PathCache = @import("../../state/PathCache.zig");
const Tree = @import("FileTree.zig");
const palette = @import("../../layouts/overlays/palette.zig");
const ymir_client = @import("ymir_client");
const CodeSpan = ymir_client.timeline.CodeSpan;
const HighlightSpan = ymir_client.wire.HighlightSpan;
const TREE_ROW_HEIGHT: f32 = 26;
const MenuAction = enum { copy, reveal, add };
const REVEAL = @import("builtin").os.tag == .macos;
const MENU_ACTIONS: []const MenuAction =
    if (REVEAL) &.{ .copy, .reveal, .add } else &.{ .copy, .add };
const MENU_ITEMS: []const titan.Menu.Item = if (REVEAL) &.{
    .{ .label = "Copy relative path", .tag = "file_copy" },
    .{ .label = "Reveal in Finder", .tag = "file_reveal" },
    .{ .label = "Add to prompt", .tag = "file_add_to_prompt" },
} else &.{
    .{ .label = "Copy relative path", .tag = "file_copy" },
    .{ .label = "Add to prompt", .tag = "file_add_to_prompt" },
};

result: Result = .loading,
menu: ?Path = null,
/// The row of `menu` in the last frame: the anchor of the menu.
menu_id: titan.Id = .none,
mention: ?Path = null,
reveal: ?Path = null,
tree: Tree = .{},
selected: ?Tree.Id = null,
filter: Query = .{},
finder: Query = .{},
finder_shown: bool = false,
finder_id: titan.Id = .none,
/// The control that had the focus when the finder opened.
finder_opener: titan.Id = .none,
drag: ?Drag = null,
open_len: u16 = 0,
open_bytes: [SourceTarget.PATH_BYTES_MAX]u8 = undefined,
reveal_line: ?u32 = null,
pulse_row: ?u32 = null,
active_line: ?u32 = null,
pulse_pending: bool = false,
body: diff_body.Body = .{},
find: DiffFind = .{},
/// The sideways scroll of the open file's code in px, its widest line in columns, and the
/// thumb's grab point while its bar is dragged.
scroll_x: f32 = 0,
widest: u32 = 0,
bar_grab: f32 = 0,
vbar_grab: f32 = 0,
/// The last frame drew a vertical bar: the list reserves its gutter before its box is known.
has_vbar: bool = false,
/// Set when the user activates a file row this frame so the host opens/activates its tab.
opened_this_frame: bool = false,
copied_path: ?Path = null,
copied_at_ms: u64 = 0,
preview: Preview = .loading,
markdown: MarkdownPreview = .{},
source: std.ArrayList(u8) = .empty,
lines: std.ArrayList(u32) = .empty,
/// The code spans of `source`, sorted and apart.
spans: std.ArrayList(CodeSpan) = .empty,
bytes: [PATH_BYTES_MAX]u8 = undefined,
ends: [PATHS_MAX + 1]u32 = undefined,

pub const PATHS_MAX = Tree.FILES_MAX;
comptime {
    std.debug.assert(PATH_BYTES_MAX <= std.math.maxInt(u16));
}
const PATH_BYTES_MAX = 60 * 1024;
pub const SOURCE_BYTES_MAX = 64 << 10;
const LINE_BYTES_MAX = 4096;
const VISIBLE_ROWS_MAX = 128;
/// The rows of the finder dialog: it stays inside the smallest window.
const FINDER_ROWS_MAX = 12;
const REVEAL_MS = 800;
const Path = Tree.File;
const Drag = struct { owner: titan.Id, origin: titan.event.Point, moved: bool = false };
const Query = struct {
    bytes: [palette.FILTER_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    /// The field of the last frame: Up and Down in it move `cursor`.
    field: titan.Id = .none,
    /// The match that Enter opens.
    cursor: u32 = 0,

    fn text(query: *const Query) []const u8 {
        return query.bytes[0..query.len];
    }

    fn input(
        query: *Query,
        ctx: *titan.Context,
        tag: []const u8,
        placeholder: []const u8,
        focus: ?bool,
    ) Error!titan.TextField.Result {
        query.step(ctx);
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &query.bytes, .len = query.len };
        const result = try titan.TextField.new(.none).value(&buffer)
            .tag(tag)
            .label(placeholder)
            .placeholder(placeholder)
            .placeholder_focused(true)
            .escape(.clear)
            .focus(focus)
            .show(ctx, @src());
        query.field = result.id;
        query.len = buffer.len;
        if (result.changed) query.cursor = 0;
        return result;
    }

    /// Up and Down in the focused field. `draw_matches` keeps the cursor in the results.
    fn step(query: *Query, ctx: *titan.Context) void {
        if (query.field == .none or ctx.focus != query.field) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => query.cursor -|= 1,
                .down => query.cursor +|= 1,
                else => continue,
            }
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
    }
};
const Error = titan.context.Error;
const Preview = union(enum) {
    loading,
    ready: bool, // More bytes exist after the preview.
    binary: u64,
    unavailable,
};

pub fn deinit(files: *Files, gpa: std.mem.Allocator) void {
    files.markdown.deinit(gpa);
    files.lines.deinit(gpa);
    files.source.deinit(gpa);
    files.spans.deinit(gpa);
    files.* = undefined;
}

pub fn open_path(files: *const Files) ?[]const u8 {
    if (files.open_len == 0) return null;
    return files.open_bytes[0..files.open_len];
}

pub fn take_reveal(files: *Files) ?[]const u8 {
    const index = files.reveal orelse return null;
    files.reveal = null;
    return files.path(index);
}

pub fn take_opened(files: *Files) bool {
    const opened = files.opened_this_frame;
    files.opened_this_frame = false;
    return opened;
}
pub fn wanted_path(files: *const Files) ?[]const u8 {
    if (files.preview != .loading or files.open_len == 0) return null;
    return files.open_bytes[0..files.open_len];
}

pub fn open(files: *Files, target: SourceTarget) bool {
    if (target.path.len == 0 or target.path.len > files.open_bytes.len) return false;
    if (target.line) |line| if (line == 0) return false;
    @memcpy(files.open_bytes[0..target.path.len], target.path);
    files.open_len = @intCast(target.path.len);
    files.preview = .loading;
    files.markdown.reset(if (target.line == null) .rendered else .source);
    files.reveal_line = target.line;
    files.pulse_row = if (target.line) |line| line - 1 else null;
    files.active_line = if (target.line) |line| line - 1 else null;
    files.pulse_pending = target.line != null;
    files.scroll_x = 0;
    files.body = .{};
    files.find = .{};
    files.menu = null;
    return true;
}

pub fn close(files: *Files) void {
    files.open_len = 0;
    files.body = .{};
    files.find = .{};
    files.reveal_line = null;
    files.pulse_row = null;
    files.pulse_pending = false;
}

pub fn showing_source(files: *const Files, ctx: *const titan.Context) bool {
    if (files.open_len == 0 or files.preview != .ready) return false;
    const name = files.open_bytes[0..files.open_len];
    if (ctx.metrics.unit == .pixel and MarkdownPreview.supports(name) and
        files.source.items.len <= MarkdownPreview.BYTES_MAX and
        files.markdown.mode == .rendered)
    {
        return false;
    }
    return true;
}

pub fn copy_selection(files: *const Files, ctx: *titan.Context) Error!void {
    if (files.body.comment_open) return;
    const selection = files.body.selection orelse return;
    if (selection.is_empty()) return;
    try selection.copy_lines(files.source.items, files.lines.items, ctx);
}

/// The menu of the row that a right press opened, anchored below that row. It runs before the
/// rows take their input, so that a press outside the menu closes it first. A row that the
/// last frame did not draw closes its menu.
pub fn draw_menu(files: *Files, ctx: *titan.Context) Error!void {
    const anchor = files.menu_id;
    files.menu_id = .none;
    if (anchor == .none) files.menu = null;
    const index = files.menu;
    var shown = index != null;
    const result = try titan.Menu.new().tag("files_menu")
        .show(ctx, @src(), anchor, &shown, MENU_ITEMS);
    if (!shown) files.menu = null;
    const picked = result.picked orelse return;
    const path_index = index orelse return;
    switch (MENU_ACTIONS[picked]) {
        .copy => try ctx.copy(files.path(path_index)),
        .reveal => files.reveal = path_index,
        .add => files.mention = path_index,
    }
    ctx.refresh(@src());
}

pub fn take_mention(files: *Files) ?[]const u8 {
    const index = files.mention orelse return null;
    files.mention = null;
    return files.path(index);
}

fn path(files: *const Files, index: Path) []const u8 {
    const at = @backingInt(index);
    std.debug.assert(files.result == .ready);
    std.debug.assert(at < files.result.ready);
    return files.bytes[files.ends[at]..files.ends[at + 1]];
}

pub fn missing(files: *Files) void {
    std.debug.assert(files.wanted_path() != null);
    files.preview = .unavailable;
}

/// Takes the file bytes from the reader's scratch storage. Close or switch paths to read again.
pub fn receive_source(
    files: *Files,
    gpa: std.mem.Allocator,
    bytes: []const u8,
    file_size: u64,
    spans: []const HighlightSpan,
) std.mem.Allocator.Error!void {
    std.debug.assert(files.wanted_path() != null);
    if (bytes.len > SOURCE_BYTES_MAX) return files.missing();
    if (std.mem.findScalar(u8, bytes[0..@min(8192, bytes.len)], 0) != null) {
        files.preview = .{ .binary = file_size };
        return;
    }
    const cut = file_size > bytes.len;
    const end = if (cut) if (std.mem.findLast(u8, bytes, "\n")) |last|
        last + 1
    else
        bytes.len else bytes.len;
    const text = bytes[0..end];
    if (!std.unicode.utf8ValidateSlice(text)) {
        files.preview = .{ .binary = file_size };
        return;
    }
    const line_count = std.mem.countScalar(u8, text, '\n') + @intFromBool(
        text.len != 0 and text[text.len - 1] != '\n',
    );
    try files.source.ensureTotalCapacity(gpa, text.len);
    try files.lines.ensureTotalCapacity(gpa, line_count + 1);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const decoded = try ymir_client.diff.decode_diff_spans(scratch.allocator(), spans, text.len);
    try files.spans.ensureTotalCapacity(gpa, decoded.len);
    if (files.open_path()) |name| {
        if (MarkdownPreview.supports(name) and text.len <= MarkdownPreview.BYTES_MAX) {
            try files.markdown.set_source(gpa, text, decoded);
        }
    }
    errdefer comptime unreachable;
    files.spans.clearRetainingCapacity();
    files.spans.appendSliceAssumeCapacity(decoded);
    files.source.clearRetainingCapacity();
    files.source.appendSliceAssumeCapacity(text);
    files.lines.clearRetainingCapacity();
    files.lines.appendAssumeCapacity(0);
    files.widest = 0;
    var columns: u32 = 0;
    for (text, 1..) |byte, at| {
        if (byte == '\n') {
            files.lines.appendAssumeCapacity(@intCast(at));
            columns = 0;
            continue;
        }
        // A tab counts as 4 columns: the bar may then reach past the text, never short of it.
        if (byte == '\t') columns += 4 else if (byte & 0xC0 != 0x80) columns += 1;
        files.widest = @max(files.widest, columns);
    }
    if (files.lines.getLast() < text.len) files.lines.appendAssumeCapacity(@intCast(text.len));
    if (files.body.selection) |s| {
        if (!s.fits_lines(files.source.items, files.lines.items)) files.body.clear_selection();
    }
    files.find.invalidate();
    files.preview = .{ .ready = cut };
}
const Result = union(enum) {
    loading,
    ready: u32,
    failed: enum { refused, unavailable, too_large, session_required },
};

pub fn receive(files: *Files, paths: []const []const u8) void {
    std.debug.assert(files.result == .loading);
    files.result = .{ .failed = .too_large };
    if (paths.len > PATHS_MAX) return;
    var used: u32 = 0;
    files.ends[0] = 0;
    for (paths, 1..) |name, end| {
        if (name.len > files.bytes.len - used) return;
        @memcpy(files.bytes[used..][0..name.len], name);
        used += @intCast(name.len);
        files.ends[end] = used;
    }
    if (!files.tree.populate(files.bytes[0..used], files.ends[0 .. paths.len + 1])) return;
    files.selected = null;
    files.result = .{ .ready = @intCast(paths.len) };
}

pub fn draw(
    files: *Files,
    gpa: std.mem.Allocator,
    ctx: *titan.Context,
    width: f32,
    options: Options,
) Error!void {
    if (files.open_len != 0) return files.draw_file_preview(gpa, ctx, width, options);
    return files.draw_tree_view(ctx, options);
}

pub fn draw_tree_view(
    files: *Files,
    ctx: *titan.Context,
    options: Options,
) Error!void {
    return files.draw_pane(null, ctx, 0, options, .tree);
}

pub fn draw_file_preview(
    files: *Files,
    gpa: std.mem.Allocator,
    ctx: *titan.Context,
    width: f32,
    options: Options,
) Error!void {
    return files.draw_pane(gpa, ctx, width, options, .preview);
}

fn draw_pane(
    files: *Files,
    gpa: ?std.mem.Allocator,
    ctx: *titan.Context,
    width: f32,
    options: Options,
    mode: enum { tree, preview },
) Error!void {
    if (ctx.metrics.unit == .pixel) try frame_layout.body_begin(ctx, @src());
    defer if (ctx.metrics.unit == .pixel) titan.column_end(ctx);
    const pane = try ctx.make_id(@src(), .none);
    const column = try elements.open(ctx).begin_and_close(ctx, div().with_id(pane).flex_col()
        .tag("files_view").size_full().px(.md).py(.sm).gap(.xs).overflow_hidden());
    defer column.end(ctx);
    switch (mode) {
        .preview => {
            if (files.open_len == 0) return;
            try files.draw_preview(gpa.?, ctx, width, options);
        },
        .tree => switch (files.result) {
            .loading => try draw_loading(ctx, "files_loading"),
            .failed => |reason| {
                const message = switch (reason) {
                    .refused => "File search refused",
                    .unavailable => "File search unavailable",
                    .too_large => "Path list exceeds display limit",
                    .session_required => "Open a session to list project files",
                };
                const detail = switch (reason) {
                    .refused => "Check access settings for this folder, then try again.",
                    .unavailable => "The file index is unavailable right now.",
                    .too_large => "Narrow the project root or refresh after " ++
                        "ignoring build folders.",
                    .session_required => "Open or start a session to browse project files.",
                };
                var state = kit.EmptyState.new(message)
                    .tag("files_error")
                    .icon(.triangle_alert)
                    .description(detail);
                if (reason != .session_required) {
                    state = state.action("Retry").action_tag("files_retry");
                }
                if (try state.show(ctx, @src())) {
                    files.menu = null;
                    files.result = .loading;
                    ctx.refresh(@src());
                }
            },
            .ready => |count| {
                if (count == 0) {
                    try files.draw_empty_project(ctx);
                } else try files.draw_tree(ctx, pane, options);
            },
        },
    }
}

fn draw_loading(ctx: *titan.Context, tag: []const u8) Error!void {
    try kit.LoadingRow.show(ctx, @src(), "Loading paths…", .{ .tag = tag });
}

fn draw_empty_project(files: *Files, ctx: *titan.Context) Error!void {
    if (try kit.EmptyState.new("No project files found")
        .tag("files_empty")
        .icon(.folder)
        .description("This folder has no listed files yet.")
        .action("Refresh")
        .action_tag("files_empty_refresh")
        .show(ctx, @src()))
    {
        files.menu = null;
        files.result = .loading;
        ctx.refresh(@src());
    }
}

pub const Options = struct {
    font: i32,
    focused: bool,
    composer: titan.Id,
    diff: ?*DiffView = null,
    paths: ?*PathCache = null,
    session: ?[]const u8 = null,
    root: []const u8 = "",
    wrap_lines: bool = false,
    has_dialog: bool = false,
    /// Loads the picture of an open image file; null: the page names the file size only.
    images: ?*ImagePipeline = null,
};

/// Human-readable byte size (`src/gui/app_files.odin:233`).
pub fn size_text(buf: []u8, size: u64) []const u8 {
    if (size >= (1 << 30)) {
        const gb = @as(f64, @floatFromInt(size)) / @as(f64, 1 << 30);
        return std.mem.print(buf, "{d:.1} GB", .{gb}) catch unreachable;
    }
    if (size >= (1 << 20)) {
        const mb = @as(f64, @floatFromInt(size)) / @as(f64, 1 << 20);
        return std.mem.print(buf, "{d:.1} MB", .{mb}) catch unreachable;
    }
    return std.mem.print(buf, "{d} KB", .{(size +| 1023) / 1024}) catch unreachable;
}

fn draw_tree(files: *Files, ctx: *titan.Context, pane: titan.Id, options: Options) Error!void {
    const controls = try ctx.make_id(@src(), .none);
    const bar = try elements.open(ctx).begin_and_close(ctx, div().with_id(controls).w(.grow)
        .gap(.sm).items_center());
    const typed = try files.filter.input(ctx, "files_filter", "Filter files", null);
    if (typed.changed) ctx.refresh(@src());
    const refresh = if (ctx.metrics.unit == .pixel)
        try titan.IconButton.button(ctx, @src(), .refresh, .{
            .shape = .fixed,
            .side = titan.IconButton.side_of(&ctx.metrics, .default),
            .tag = "files_refresh",
            .tooltip_text = "Refresh",
        })
    else
        try titan.Button.wide(ctx, @src(), "Refresh", .{ .tag = "files_refresh" });
    bar.end(ctx);
    if (refresh) {
        files.menu = null;
        files.result = .loading;
        // The keys go to the new list, not to the button again.
        ctx.focus = .none;
        ctx.refresh(@src());
        return;
    }
    const height = ctx.metrics.line * (TREE_ROW_HEIGHT / 20.0);
    const row_max = if (ctx.metrics.unit == .cell) 1 else height;
    // Use the pane, not the old list: a short result must not cap the next one.
    const pane_height = if (ctx.box_of(pane)) |box| box.height else ctx.metrics.size.height;
    const filter_height = if (ctx.box_of(controls)) |box| box.height else ctx.metrics.line * 2;
    const room = pane_height - filter_height - 2 * ctx.metrics.gap(.sm) - ctx.metrics.gap(.xs);
    const rows: u16 = @intFromFloat(@max(1, @min(Tree.NODES_MAX, @floor(room / row_max))));
    if (files.filter.len != 0) {
        return files.draw_matches(ctx, &files.filter, typed, rows, options);
    }
    var buffer: [Tree.NODES_MAX]Tree.Id = undefined;
    const visible = files.tree.visible(&buffer);
    if (visible.len == 0) {
        try files.draw_empty_project(ctx);
        return;
    }
    if (options.focused and !typed.focused and files.menu == null and !files.finder_shown) {
        files.tree_keys(ctx, visible);
    }
    const selected = if (files.selected) |id| std.mem.findScalar(Tree.Id, visible, id) else null;
    const clicked = try files.draw_rows(ctx, .{ .tree = visible }, .{
        .row_height = row_max,
        .rows = rows,
        .reveal = if (selected) |i| @intCast(i) else null,
    }, options);
    if (clicked) |i| files.activate(ctx, visible[i]);
}

const Rows = union(enum) { tree: []const Tree.Id, matches: []const Match };

/// Draws the rows in view of the tree or of the matches. The result is the clicked row.
fn draw_rows(
    files: *Files,
    ctx: *titan.Context,
    rows: Rows,
    list: titan.scroll.ScrollListOptions,
    options: Options,
) Error!?u32 {
    const count: u32 = switch (rows) {
        inline else => |items| @intCast(items.len),
    };
    const window = try titan.scroll.scroll_list_begin(ctx, @src(), count, list);
    defer titan.scroll.scroll_list_end(ctx);
    var clicked: ?u32 = null;
    for (window.first..window.end) |at| {
        const i: u32 = @intCast(at);
        const hit = switch (rows) {
            .tree => |ids| try files.draw_node(ctx, ids[i], options),
            .matches => |matches| hit: {
                const index = matches[i].index;
                const name = files.path(index);
                const base = std.fs.path.basenamePosix(name);
                const folder = std.fs.path.dirnamePosix(name) orelse "";
                const selected = list.reveal == i;
                break :hit try files.draw_path(ctx, index, base, folder, selected, options);
            },
        };
        if (hit) clicked = i;
    }
    return clicked;
}

fn draw_node(files: *Files, ctx: *titan.Context, id: Tree.Id, options: Options) Error!bool {
    const node = files.tree.at(id);
    const name = files.bytes[node.start..node.end];
    const row_id = try ctx.make_id(@src(), .{ .number = @backingInt(id) });
    const row = try elements.open(ctx).begin_and_close(
        ctx,
        div().with_id(row_id).w(.grow).items_center(),
    );
    defer row.end(ctx);
    if (node.depth != 0) {
        const indent = @as(f32, @floatFromInt(node.depth)) * ctx.metrics.line / 2;
        try kit.Gap.put_w(ctx, @src(), indent);
    }
    const selected = files.selected == id;
    return switch (node.kind) {
        .folder => |expanded| files.draw_folder(ctx, id, name, expanded, selected, options),
        .file => files.draw_path(ctx, node.file, name, "", selected, options),
    };
}

fn draw_folder(
    files: *Files,
    ctx: *titan.Context,
    id: Tree.Id,
    name: []const u8,
    expanded: bool,
    selected: bool,
    options: Options,
) Error!bool {
    const pixels = ctx.metrics.unit == .pixel;
    const folder_id = try ctx.make_id(@src(), .{ .number = @backingInt(id) });
    const hit = try titan.element.interact(ctx, @src(), folder_id, .{});
    const height = ctx.metrics.line * (TREE_ROW_HEIGHT / 20.0);
    var tree = elements.open(ctx);
    defer tree.close();
    const chevron = kit.Icon.new(titan.components.Chevron.icon_of(expanded))
        .text_color(.muted)
        .icon_size(.normal);
    const name_box = div().flex_row().flex_1().min_w(0).items_center().overflow_x_hidden()
        .child(elements.text(name).whitespace_nowrap());
    var folder_row = try tree.begin(ctx, div().with_id(folder_id).hit(hit).style(.list)
        .selected(selected).tag("files_folder").w(.grow)
        .h(if (pixels) .{ .fixed = height } else .fit)
        .semantic(.list_item).accessible_label(name).items_center().gap(.sm)
        .px(if (pixels) .sm else .xs).overflow_x_hidden()
        .child(chevron)
        .child(name_box));
    defer folder_row.end(ctx);
    if (pixels) {
        if (options.diff) |diff| if (files.folder_has_dirty(id, diff)) {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            try folder_row.lower(ctx, div().tag("files_folder_dirty")
                .w(.{ .fixed = 5 }).h(.{ .fixed = 5 })
                .rounded(.pill).bg(.tool).fill_override(tokens.tool));
        };
    }
    return hit.fired();
}

fn activate(files: *Files, ctx: *titan.Context, id: Tree.Id) void {
    files.selected = id;
    const node = files.tree.at(id);
    switch (node.kind) {
        .folder => |expanded| files.tree.folder(id, !expanded),
        .file => if (files.open(.{ .path = files.path(node.file) })) {
            files.opened_this_frame = true;
        },
    }
    ctx.refresh(@src());
}

fn tree_keys(files: *Files, ctx: *titan.Context, visible: []const Tree.Id) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .key) continue;
        const key = event.data.key;
        if (!key.mods.is_none()) continue;
        const position = if (files.selected) |id|
            std.mem.findScalar(Tree.Id, visible, id)
        else
            null;
        const at = position orelse 0;
        const id = visible[at];
        const node = files.tree.at(id);
        switch (key.code) {
            .up => files.selected = visible[at -| 1],
            .down => files.selected = visible[
                if (position == null) 0 else @min(at + 1, visible.len - 1)
            ],
            .left => if (node.kind == .folder and node.kind.folder) {
                files.tree.folder(id, false);
            } else if (node.parent) |parent| {
                files.selected = parent;
            },
            .right => if (node.kind == .folder) {
                if (!node.kind.folder) {
                    files.tree.folder(id, true);
                } else if (at + 1 < visible.len) {
                    files.selected = visible[at + 1];
                }
            },
            .enter => files.activate(ctx, id),
            else => continue,
        }
        ctx.handle(event, @src());
        ctx.refresh(@src());
        if (key.code == .enter or key.code == .left or key.code == .right) break;
    }
}

const Match = struct { index: Path, score: i32 };

fn draw_matches(
    files: *Files,
    ctx: *titan.Context,
    query: *Query,
    typed: titan.TextField.Result,
    /// The most rows in view; the list scrolls through the other matches.
    rows_max: u16,
    options: Options,
) Error!void {
    if (files.result == .loading) {
        return draw_loading(ctx, "files_finder_loading");
    }
    if (files.result != .ready) return;
    var buffer: [PATHS_MAX]Match = undefined;
    var matches = std.ArrayList(Match).initBuffer(&buffer);
    var runs: [palette.FILTER_BYTES_MAX]palette.Span = undefined;
    for (0..files.result.ready) |i| {
        const index: Path = @fromBackingInt(@as(u32, @intCast(i)));
        const path_text = files.path(index);
        const found = palette.fuzzy_match(path_text, query.text(), &runs) orelse continue;
        const score = palette.match_score(path_text, found);
        matches.appendAssumeCapacity(.{ .index = index, .score = score });
    }
    std.mem.sort(Match, matches.items, {}, struct {
        fn less(_: void, left: Match, right: Match) bool {
            return left.score > right.score;
        }
    }.less);
    if (matches.items.len == 0) {
        if (try kit.EmptyState.new("No matching files")
            .variant(.compact)
            .tag("files_matches_empty")
            .icon(.search)
            .description("Try another path or clear the filter.")
            .action("Clear filter")
            .action_tag("files_clear_filter")
            .show(ctx, @src()))
        {
            query.len = 0;
            ctx.refresh(@src());
        }
        return;
    }
    const count: u32 = @intCast(matches.items.len);
    query.cursor = @min(query.cursor, count - 1);
    const height = ctx.metrics.line * (TREE_ROW_HEIGHT / 20.0);
    const clicked = try files.draw_rows(ctx, .{ .matches = matches.items }, .{
        .tag = "files_matches",
        .row_height = if (ctx.metrics.unit == .cell) 1 else height,
        .rows = @intCast(@min(rows_max, count)),
        .reveal = query.cursor,
        .force_reveal = typed.changed,
    }, options);
    const opened = clicked orelse if (typed.submitted) query.cursor else return;
    files.open_match(ctx, query, matches.items[opened].index);
}

fn open_match(files: *Files, ctx: *titan.Context, query: *const Query, index: Path) void {
    if (!files.open(.{ .path = files.path(index) })) return;
    files.opened_this_frame = true;
    if (query == &files.finder) files.close_finder(ctx);
    ctx.refresh(@src());
}

pub fn open_finder(files: *Files, ctx: *titan.Context) void {
    if (!files.finder_shown) files.finder_opener = ctx.focus;
    files.finder = .{};
    files.finder_shown = true;
    files.finder_id = .none;
    files.menu = null;
    ctx.refresh(@src());
}

fn close_finder(files: *Files, ctx: *titan.Context) void {
    files.finder_shown = false;
    ctx.focus = files.finder_opener;
    files.finder_opener = .none;
    ctx.refresh(@src());
}

pub fn draw_finder(files: *Files, ctx: *titan.Context) Error!void {
    if (!files.finder_shown) return;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| if (key.action != .press or key.code != .escape or
                !key.mods.is_none()) continue,
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                const box = ctx.box_of(files.finder_id) orelse continue;
                if (box.contains(mouse.position)) continue;
            },
            else => continue,
        }
        ctx.handle(event, @src());
        return files.close_finder(ctx);
    }
    files.finder_id = try titan.Overlay.new()
        .placement(.center)
        .trap(true)
        .card(.{
            .tag = "files_finder",
            .direction = .column,
            .width = .{ .fixed = @min(ctx.metrics.size.width * 0.9, ctx.metrics.line * 26) },
            .padding = .md,
            .gap = .sm,
            .fill = .surface,
            .border = .thin,
            .radius = .round,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    _ = try titan.label(ctx, @src(), "Files", .{ .color = .strong });
    const typed = try files.finder.input(ctx, "files_find", "Find project files", true);
    try files.draw_matches(ctx, &files.finder, typed, FINDER_ROWS_MAX, .{
        .font = 0,
        .focused = false,
        .composer = .none,
    });
}

fn draw_path(
    files: *Files,
    ctx: *titan.Context,
    index: Path,
    name: []const u8,
    folder: []const u8,
    selected: bool,
    options: Options,
) Error!bool {
    const full = files.path(index);
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const row = try ctx.make_id(@src(), .{ .number = @backingInt(index) });
    const hit = try titan.element.interact(ctx, @src(), row, .{ .click = false });
    const height = ctx.metrics.line * (TREE_ROW_HEIGHT / 20.0);
    if (files.copied_path == index and ctx.now_ms >= files.copied_at_ms + 1400) {
        files.copied_path = null;
    }
    const copied = files.copied_path == index;
    const diff_index = if (options.diff) |diff| diff.find_path(full) else null;
    var tree = elements.open(ctx);
    defer tree.close();
    const file_icon = kit.Icon.file(titan.command.FileIcon.from_path(full))
        .text_color(.muted)
        .icon_size(.normal);
    const name_box = div().flex_row().flex_1().min_w(0).items_center().gap(.sm).overflow_x_hidden()
        .child(elements.text(name).whitespace_nowrap())
        .child(if (folder.len > 0) kit.Label.muted(folder).whitespace_nowrap() else .none);
    var path_row = try tree.begin(ctx, div().with_id(row).hit(hit).style(.list).selected(selected)
        .tag("files_path").w(.grow)
        .h(if (ctx.metrics.unit == .cell) .fit else .{ .fixed = height })
        .semantic(.tree_item).accessible_label(full).items_center().gap(.sm)
        .px(.sm).overflow_x_hidden().child(file_icon)
        .child(name_box));
    defer path_row.end(ctx);
    var copy_clicked = false;
    var open_clicked = false;
    const seed = ctx.id_seed();
    const copy_src = @src();
    const copy_key: titan.id.Key = .{ .number = @backingInt(index) };
    const copy_id = titan.id.make(seed, copy_src, copy_key);
    const open_src = @src();
    const open_key: titan.id.Key = .{ .number = @backingInt(index) };
    const open_id = titan.id.make(seed, open_src, open_key);
    const action_active = ctx.capture == copy_id or ctx.focus == copy_id or
        ctx.capture == open_id or ctx.focus == open_id;
    if (pixels and (hit.hovered or selected or copied or action_active)) {
        const btn_side = @min(height - 4, titan.IconButton.side_of(&ctx.metrics, .compact));
        copy_clicked = try titan.IconButton.button(ctx, copy_src, if (copied) .check else .copy, .{
            .key = copy_key,
            .shape = .fixed,
            .side = btn_side,
            .tag = "files_row_copy",
            .on = copied,
            .tooltip_text = if (copied) "Copied" else "Copy path",
            .tab = false,
        });
        if (copy_clicked) {
            try ctx.copy(full);
            files.copied_path = index;
            files.copied_at_ms = ctx.now_ms;
            ctx.wake_at(ctx.now_ms + 1400, @src());
            ctx.refresh(@src());
        }
        open_clicked = try titan.IconButton.button(ctx, open_src, .file, .{
            .key = open_key,
            .shape = .fixed,
            .side = btn_side,
            .tag = "files_row_open",
            .tooltip_text = "Open file",
            .tab = false,
        });
    }
    if (pixels and diff_index != null) {
        const diff = options.diff.?;
        try path_row.lower(ctx, div().w(.{ .fixed = 5 }).h(.{ .fixed = 5 })
            .rounded(.pill).bg(.tool).fill_override(tokens.tool));
        try path_row.lower(ctx, status_pill.new(ctx, diff.files[diff_index.?].status)
            .tag("files_row_status"));
    }
    const clicked = if (!copy_clicked and !open_clicked)
        (if (hit.target) |target|
            files.path_pointer(ctx, target, index, options.composer)
        else
            false)
    else
        false;
    if (files.menu == index) files.menu_id = row;
    return open_clicked or (!copy_clicked and (clicked or hit.fired()));
}

fn folder_has_dirty(files: *const Files, folder_id: Tree.Id, diff: *const DiffView) bool {
    if (diff.count == 0) return false;
    var prefix_buf: [SourceTarget.PATH_BYTES_MAX]u8 = undefined;
    var parts: [Tree.DEPTH_MAX + 1][]const u8 = undefined;
    var depth: usize = 0;
    var cur: ?Tree.Id = folder_id;
    while (cur) |id| {
        const n = files.tree.at(id);
        if (depth >= parts.len) return false;
        parts[depth] = files.bytes[n.start..n.end];
        depth += 1;
        cur = n.parent;
    }
    var len: usize = 0;
    var k = depth;
    while (k > 0) {
        k -= 1;
        const part = parts[k];
        if (len + part.len + 1 > prefix_buf.len) return false;
        @memcpy(prefix_buf[len..][0..part.len], part);
        len += part.len;
        prefix_buf[len] = '/';
        len += 1;
    }
    const prefix = prefix_buf[0..len];
    for (0..diff.count) |i| {
        if (std.mem.startsWith(u8, diff.path(@intCast(i)), prefix)) return true;
    }
    return false;
}

fn find_path_index(files: *const Files, target: []const u8) ?Path {
    const count: usize = switch (files.result) {
        .ready => |n| n,
        else => return null,
    };
    for (0..count) |i| {
        const idx: Path = @fromBackingInt(@as(u32, @intCast(i)));
        if (std.mem.eql(u8, files.path(idx), target)) return idx;
    }
    return null;
}

/// The row holds the pointer until release so a drag cannot also open the file.
fn path_pointer(
    files: *Files,
    ctx: *titan.Context,
    target: titan.context.Target,
    index: Path,
    composer: titan.Id,
) bool {
    var clicked = false;
    for (ctx.frame_events()) |*event| {
        if (event.data == .focus_lost and ctx.capture == target.id) {
            files.drag = null;
            ctx.capture_release(target.id);
            continue;
        }
        if (ctx.match(event, target, @src()) != .yes) continue;
        switch (event.data) {
            .mouse => |mouse| switch (mouse.button) {
                .right => {
                    if (mouse.action != .press or ctx.capture != .none) continue;
                    files.menu = index;
                    ctx.refresh(@src());
                },
                .left => switch (mouse.action) {
                    .press => {
                        ctx.capture_set(target.id);
                        files.drag = .{ .owner = target.id, .origin = mouse.position };
                    },
                    .release => {
                        const drag = files.drag orelse continue;
                        if (drag.owner != target.id or ctx.capture != target.id) continue;
                        ctx.capture_release(target.id);
                        files.drag = null;
                        if (drag.moved or moved(drag, ctx, mouse.position)) {
                            if (ctx.target_of(composer)) |destination| {
                                if (ctx.match_point(mouse.position, destination) == .yes) {
                                    files.mention = index;
                                }
                            }
                        } else clicked = ctx.match_point(mouse.position, target) == .yes;
                    },
                },
                else => continue,
            },
            .motion => |motion| {
                const drag = if (files.drag) |*item| item else continue;
                if (drag.owner != target.id or ctx.capture != target.id) continue;
                drag.moved = drag.moved or moved(drag.*, ctx, motion.position);
            },
            else => continue,
        }
        ctx.handle(event, @src());
        ctx.refresh(@src());
    }
    return clicked;
}

fn moved(drag: Drag, ctx: *const titan.Context, point: titan.event.Point) bool {
    const distance = @max(@abs(point.x - drag.origin.x), @abs(point.y - drag.origin.y));
    return distance > ctx.metrics.line / 5;
}

fn draw_preview(
    files: *Files,
    gpa: std.mem.Allocator,
    ctx: *titan.Context,
    width: f32,
    options: Options,
) Error!void {
    const font = options.font;
    const name = files.open_bytes[0..files.open_len];
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const wrap_card: ?elements.Tree = if (pixels)
        try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("file_viewer_card")
            .size_full().bg(.code).fill_override(tokens.code).rounded(.group)
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .overlay_border().overflow_hidden())
    else
        null;
    defer if (wrap_card) |card| card.end(ctx);
    var closed_viewer = false;
    if (pixels) {
        const head = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("file_viewer_hdr")
            .w(.grow).h(.{ .fixed = 34 * ctx.metrics.line / 20.0 })
            .px(.sm).gap(.xs).items_center()
            .bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
            .overlay_border());
        defer head.end(ctx);
        const btn_size = titan.IconButton.side_of(&ctx.metrics, .default);
        if (try titan.IconButton.button(ctx, @src(), .chevron_left, .{
            .shape = .fixed,
            .side = btn_size,
            .tag = "file_back",
            .tooltip_text = "Back to file tree",
        })) {
            files.close();
            ctx.refresh(@src());
            closed_viewer = true;
        }
        {
            var icon_tree = elements.open(ctx);
            defer icon_tree.close();
            try icon_tree.lower(ctx, kit.Icon.file(titan.command.FileIcon.from_path(name))
                .icon_size(.small).text_color(.muted));
        }
        const folder_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .items_center().overflow_x_hidden());
        const base = std.fs.path.basenamePosix(name);
        if (std.fs.path.dirnamePosix(name)) |folder| {
            var bytes: [SourceTarget.PATH_BYTES_MAX]u8 = undefined;
            const prefix = std.mem.print(&bytes, "{s}/", .{folder}) catch unreachable;
            _ = try titan.label(ctx, @src(), prefix, .{
                .role = .mono,
                .color = .muted,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
        _ = try titan.label(ctx, @src(), base, .{
            .role = .mono,
            .color = .strong,
            .ink_override = tokens.strong,
            .wrap = .none,
        });
        if (files.active_line) |line_zero| {
            var line_buf: [16]u8 = undefined;
            const line_tag = std.mem.print(&line_buf, ":{d}", .{line_zero + 1}) catch "";
            _ = try titan.label(ctx, @src(), line_tag, .{
                .role = .mono,
                .color = .accent_text,
                .ink_override = tokens.accent,
                .wrap = .none,
            });
        }
        folder_box.end(ctx);
        if (options.diff) |diff| if (diff.find_path(name)) |index| {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().at(@src()).w(.{ .fixed = 5 }).h(.{ .fixed = 5 })
                .rounded(.pill).bg(.tool).fill_override(tokens.tool));
            const status = diff.files[index].status;
            try tree.lower(ctx, status_pill.new(ctx, status).at(@src()).tag("preview_status"));
            const counts = diff.line_counts(index);
            try tree.lower(ctx, kit.TriStat.from_counts(counts, ctx.metrics.gap(.sm)));
        };
        if (try titan.IconButton.button(ctx, @src(), .search, .{
            .shape = .fixed,
            .side = btn_size,
            .tag = "file_find_toggle",
            .on = files.find.shown,
            .tooltip_text = "Find in file",
        })) {
            files.find.shown = !files.find.shown;
            if (files.find.shown) files.find.focus = true;
            ctx.refresh(@src());
        }
        if (try titan.IconButton.button(ctx, @src(), .copy, .{
            .shape = .fixed,
            .side = btn_size,
            .tag = "copy_path",
            .tooltip_text = "Copy path",
        })) {
            try ctx.copy(name);
            ctx.refresh(@src());
        }
        if (try titan.IconButton.button(ctx, @src(), .at_sign, .{
            .shape = .fixed,
            .side = btn_size,
            .tag = "file_cite",
            .tooltip_text = "Cite in prompt",
        })) {
            if (files.find_path_index(name)) |idx| {
                files.mention = idx;
                ctx.refresh(@src());
            }
        }
    } else if (std.fs.path.dirnamePosix(name)) |folder| {
        var bytes: [SourceTarget.PATH_BYTES_MAX]u8 = undefined;
        const prefix = std.mem.print(&bytes, "{s}/", .{folder}) catch unreachable;
        _ = try titan.label(ctx, @src(), prefix, .{ .color = .muted, .wrap = .none });
    }
    if (closed_viewer) return;
    switch (files.preview) {
        .loading => _ = try titan.label(ctx, @src(), "Loading file…", .{}),
        .unavailable => _ = try titan.label(ctx, @src(), "Cannot read file", .{}),
        .binary => |size| {
            if (try files.draw_image(gpa, ctx, width, options)) return;
            var size_buf: [32]u8 = undefined;
            var buffer: [64]u8 = undefined;
            const message = std.mem.print(
                &buffer,
                "Binary file, {s}",
                .{size_text(&size_buf, size)},
            ) catch unreachable;
            _ = try titan.label(ctx, @src(), message, .{});
        },
        .ready => |cut| {
            if (cut) _ = try titan.label(ctx, @src(), "Showing the start of this file", .{});
            if (ctx.metrics.unit == .pixel and MarkdownPreview.supports(name) and
                files.source.items.len <= MarkdownPreview.BYTES_MAX)
            {
                const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
                const inner = @max(1, width - 2 * padding);
                if (try files.markdown.draw(
                    gpa,
                    ctx,
                    name,
                    files.source.items,
                    files.spans.items,
                    inner,
                    .{
                        .focused = options.focused,
                        .diff = options.diff,
                        .paths = options.paths,
                        .session = options.session,
                        .root = options.root,
                        .wrap_lines = options.wrap_lines,
                        .has_dialog = options.has_dialog,
                    },
                )) return;
            }
            try files.draw_lines(ctx, font);
        },
    }
}

/// Draws the open file as a picture. False: it is not an image, or it cannot be decoded.
fn draw_image(
    files: *const Files,
    gpa: std.mem.Allocator,
    ctx: *titan.Context,
    width: f32,
    options: Options,
) Error!bool {
    const pipeline = options.images orelse return false;
    const name = files.open_path() orelse return false;
    if (ctx.metrics.unit != .pixel or !ImagePipeline.is_image_path(name)) return false;
    var src_buf: [ImagePipeline.SRC_BYTES_MAX]u8 = undefined;
    const src = std.mem.print(&src_buf, "{s}/{s}", .{ options.root, name }) catch return false;
    const entry = pipeline.get(gpa, src, ctx.now_ms) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    if (entry.source == null and !entry.loading) return false;
    const view = try ctx.make_id(@src(), .none);
    const room = if (ctx.box_of(view)) |box| box.height else room: {
        ctx.refresh(@src());
        break :room ctx.metrics.size.height / 2;
    };
    const box = try elements.open(ctx).begin_and_close(ctx, div().with_id(view)
        .size_full().overflow_hidden());
    defer box.end(ctx);
    const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
    _ = try titan.image(ctx, @src(), .{
        .tag = "file_image",
        .width = @max(1, width - 2 * padding),
        .height = @max(1, room),
        .source = entry.source,
        .source_size = if (entry.width > 0 and entry.height > 0) .{
            .width = @floatFromInt(entry.width),
            .height = @floatFromInt(entry.height),
        } else null,
        .loading = entry.loading,
        .alt = name,
    });
    return true;
}

fn draw_lines(files: *Files, ctx: *titan.Context, font: i32) Error!void {
    const list = try ctx.make_id(@src(), .none);
    const g: diff_body.Geometry = .of(ctx, font);
    const pixel = ctx.metrics.unit == .pixel;
    const vbar_gutter: f32 = if (pixel and files.has_vbar)
        titan.scroll.VerticalBar.gutter_width(ctx)
    else
        0;
    const list_open = elements.open(ctx);
    const list_box = div().with_id(list).tag("file_source").size_full().overflow_hidden().bg(.code);
    const column = try list_open.begin_and_close(ctx, if (vbar_gutter > 0)
        list_box.flex_row()
    else
        list_box.flex_col());
    const content: ?elements.Tree = if (vbar_gutter > 0)
        try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).overflow_hidden())
    else
        null;
    if (!ctx.previous_ids.contains(list)) ctx.refresh(@src());
    // Read after the list opens: its box is found by the layout id of this frame's element.
    const height = if (ctx.box_of(list)) |box| box.height else ctx.metrics.size.height;
    const count: u32 = if (files.lines.items.len > 1) @intCast(files.lines.items.len - 1) else 0;
    // The rows end above the sideways bar's band: the bar never covers row text.
    const rows_end = @max(g.pitch, height - kit.OverlayBar.band_height(ctx));
    const visible_rows: u32 = @intFromFloat(@min(
        VISIBLE_ROWS_MAX,
        @max(1, @floor(rows_end / g.pitch)),
    ));
    const has_vbar = pixel and count > visible_rows;
    if (has_vbar != files.has_vbar) {
        files.has_vbar = has_vbar;
        ctx.redo_frame(@src());
    }
    const digits: u8 = if (count > 0) @intCast(std.math.log10_int(count) + 1) else 1;
    const code_x = g.gutter(digits) + g.separator + g.text_pad;
    const bar_id = try ctx.make_id(@src(), .none);
    const vbar_id = try ctx.make_id(@src(), .none);
    const list_target = ctx.target_of(list);
    const visible: titan.metrics.Rect = if (list_target) |target|
        target.clip orelse target.box
    else
        .{};
    const hbar_box: titan.metrics.Rect = .{
        .x = visible.x,
        .y = visible.y,
        .width = @max(0, visible.width - vbar_gutter),
        .height = visible.height,
    };
    var bar: kit.OverlayBar = .{
        .offset = files.scroll_x,
        .view_width = @max(0, hbar_box.width - code_x),
        .content_width = @as(f32, @floatFromInt(files.widest)) * g.advance,
    };
    if (list_target) |target| {
        bar.wheel(ctx, target);
        kit.OverlayBar.drag(&files.bar_grab, ctx, bar_id, hbar_box, &bar);
    }
    bar.clamp_offset(bar.offset);
    files.scroll_x = bar.offset;
    // The end of the list: in pixels its last row ends at the bottom of the view, so the first
    // row can be cut.
    const last_first = count -| visible_rows;
    const spare = rows_end - @as(f32, @floatFromInt(visible_rows)) * g.pitch;
    const end: titan.scroll.Top = if (pixel and last_first > 0 and spare > 0 and spare < g.pitch)
        .{ .row = last_first - 1, .px = g.pitch - spare }
    else
        .{ .row = last_first };
    const source_rows: SourceRows = .{ .body = &files.body, .pitch = g.pitch };
    const heights: titan.scroll.RowHeights = .{
        .context = &source_rows,
        .height_of = SourceRows.height_of,
    };
    if (count > visible_rows) {
        files.body.set_top(files.body.top(), end);
        var vbar: titan.scroll.VerticalBar = .{
            .offset = heights.rows(ctx, files.body.top()),
            .view_height = @as(f32, @floatFromInt(count)) - heights.rows(ctx, end),
            .content_height = @floatFromInt(count),
        };
        if (titan.scroll.VerticalBar.drag(&files.vbar_grab, ctx, vbar_id, visible, &vbar)) {
            files.body.set_top(heights.at_rows(ctx, vbar.offset), end);
        }
    }
    try files.body.draw_selection(ctx, if (content) |c| c.id else list, g);
    if (files.body.wants_copy) {
        try files.copy_selection(ctx);
        files.body.wants_copy = false;
    }
    files.body.input_file(
        ctx,
        list,
        files.source.items,
        files.lines.items,
        g,
        &files.active_line,
        hbar_box,
    );
    files.body.apply_wheel(ctx, heights, end);
    if (files.body.sideways != 0) {
        bar.clamp_offset(bar.offset + files.body.sideways * 2 * ctx.metrics.line);
        files.scroll_x = bar.offset;
        files.body.sideways = 0;
        files.body.sideways_file = null;
    }
    files.body.count = 0;

    if (files.pulse_pending) {
        try titan.animation.animate(ctx, @src(), list, 0, .{
            .from = 32,
            .to = 0,
            .duration_ms = REVEAL_MS,
            .easing = .linear,
            .pacing = .decorative,
        });
        files.pulse_pending = false;
    }
    const pulse = try titan.animation.animation_value(ctx, @src(), list, 0) orelse 0;
    if (files.find.take()) |hit| {
        const above: u32 = @intFromFloat(@max(0, @floor(rows_end / (3 * g.pitch))));
        files.body.set_top(.{ .row = hit.row -| above }, end);
    }
    if (files.reveal_line) |line| {
        if (ctx.box_of(list) != null) {
            const target_row = if (count > 0) @min(line, count) - 1 else 0;
            const above: u32 = @intFromFloat(@max(0, @floor(rows_end / (3 * g.pitch))));
            files.body.set_top(.{ .row = target_row -| above }, end);
            files.reveal_line = null;
        } else ctx.refresh(@src());
    }
    files.body.set_top(files.body.top(), end);
    const indent_step: u32 = if (pixel)
        detect_indent_step(files.source.items, files.lines.items)
    else
        4;
    const match_ident = if (pixel) selected_identifier(files) else null;
    const code_left = visible.x + code_x;
    const code_right = hbar_box.x + hbar_box.width;
    const scale = ctx.metrics.line / 20;
    const guide_w = @max(1, @round(scale));
    var guide_rgba = ctx.options.theme.rgba(.border);
    guide_rgba.a = 72;
    var match_rgba = ctx.options.theme.rgba(.accent);
    match_rgba.a = 52;

    // Part of the first row can be above the view, and part of the last row below it.
    var y: f32 = -titan.scroll.snap_pixel(files.body.top().px, ctx.metrics.density);
    const rows_box: ?elements.Tree = if (pixel) rows: {
        var rows_tree = elements.open(ctx);
        break :rows try rows_tree.begin_free(ctx, div().at(@src()).flex_col()
            .w(.{ .percent = 1 }).h(.{ .fixed = rows_end }).overflow_y_hidden()
            .child_offset(0, y));
    } else null;
    var drawn: u32 = 0;
    for (files.body.first..count) |line| {
        if (drawn >= VISIBLE_ROWS_MAX) break;
        if (if (pixel) y >= rows_end else y + g.pitch > rows_end) break;
        const row: u32 = @intCast(line);
        const start = files.lines.items[row];
        const raw_line = titan.markdown.clip_utf8(
            sel.line_slice(files.source.items, files.lines.items, row),
            LINE_BYTES_MAX,
        );
        const percent: u8 = if (files.pulse_row == row) @intFromFloat(@round(pulse)) else 0;
        const active = files.active_line != null and files.active_line.? == row;
        try files.body.draw_file_line(
            ctx,
            g,
            row,
            digits,
            raw_line,
            start,
            files.spans.items,
            y,
            files.find.marks(row),
            files.scroll_x,
            active,
            percent,
        );
        if (pixel and list_target != null and code_right > code_left) {
            // These boxes are out of the list's flow: cut them at its edges here.
            const row_y = visible.y + @max(0, y);
            const row_height = @max(0, @min(y + g.pitch, rows_end) - @max(0, y));
            try draw_indent_guides(
                ctx,
                files.source.items,
                files.lines.items,
                row,
                raw_line,
                indent_step,
                code_left,
                code_right,
                row_y,
                row_height,
                g.advance,
                files.scroll_x,
                guide_w,
                guide_rgba,
            );
            if (match_ident) |ident| {
                try draw_ident_matches(
                    ctx,
                    row,
                    raw_line,
                    ident,
                    files.body.selection,
                    code_left,
                    code_right,
                    row_y,
                    row_height,
                    g.advance,
                    files.scroll_x,
                    match_rgba,
                );
            }
        }
        y += g.pitch;
        const box_height = try files.body.draw_comment_box(ctx, row);
        files.body.note_comment(row, box_height);
        y += box_height;
        drawn += 1;
    }
    if (rows_box) |rows| rows.end(ctx);
    try files.body.draw_hover_plus(ctx, list, g);
    if (content) |c| c.end(ctx);
    if (vbar_gutter > 0) {
        var gutter_tree = elements.open(ctx);
        defer gutter_tree.close();
        try gutter_tree.lower(ctx, div().at(@src()).w(.{ .fixed = vbar_gutter }).h(.grow));
    }
    if (list_target) |target| {
        try kit.OverlayBar.draw(ctx, bar_id, "file_hbar", hbar_box, ctx.hovered(target), bar);
        if (has_vbar) {
            try titan.scroll.VerticalBar.draw(ctx, vbar_id, "file_vbar", visible, .{
                .offset = heights.rows(ctx, files.body.top()),
                .view_height = @as(f32, @floatFromInt(count)) - heights.rows(ctx, end),
                .content_height = @floatFromInt(count),
            });
        }
    }
    column.end(ctx);
    if (ctx.box_of(list)) |area| {
        try files.find.bar_lines(ctx, files.source.items, files.lines.items, area);
    } else if (files.find.shown) ctx.refresh(@src());
}

/// The rows of a source file for a scroll by pixels.
const SourceRows = struct {
    body: *const diff_body.Body,
    pitch: f32,

    fn height_of(context: *const anyopaque, _: *const titan.Context, row: u32) f32 {
        const rows: *const SourceRows = @ptrCast(@alignCast(context));
        return rows.pitch + rows.body.comment_height(row);
    }
};
/// The x of the first drawn text command whose bytes are `bytes`, or null.
fn text_x(list: titan.command.Frame, bytes: []const u8) ?f32 {
    for (list.commands) |command| switch (command.kind) {
        .text => |text| {
            const slice = list.text[text.text.start..][0..text.text.len];
            if (std.mem.eql(u8, slice, bytes)) return command.box.x;
        },
        else => {},
    };
    return null;
}

const INDENT_GUIDES_MAX = 16;
const IDENT_MATCHES_PER_LINE_MAX = 24;
const IDENT_BYTES_MIN = 2;
const IDENT_BYTES_MAX = 64;

fn is_ident_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn is_ident_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn is_identifier(slice: []const u8) bool {
    if (slice.len < IDENT_BYTES_MIN or slice.len > IDENT_BYTES_MAX) return false;
    if (!is_ident_start(slice[0])) return false;
    for (slice[1..]) |byte| {
        if (!is_ident_byte(byte)) return false;
    }
    return true;
}

fn leading_indent_cols(raw_line: []const u8) struct { cols: u32, blank: bool } {
    var cols: u32 = 0;
    for (raw_line) |byte| {
        if (byte == ' ') {
            cols += 1;
        } else if (byte == '\t') {
            cols += 4 - (cols % 4);
        } else if (byte == '\r') {
            continue;
        } else {
            return .{ .cols = cols, .blank = false };
        }
    }
    return .{ .cols = cols, .blank = true };
}

fn detect_indent_step(source: []const u8, lines: []const u32) u32 {
    if (lines.len <= 1) return 4;
    const count: u32 = @intCast(lines.len - 1);
    const limit = @min(count, 64);
    var two_space: u32 = 0;
    var four_space: u32 = 0;
    for (0..limit) |i| {
        const line = sel.line_slice(source, lines, @intCast(i));
        const info = leading_indent_cols(line);
        if (info.blank or info.cols == 0) continue;
        if (info.cols % 4 == 0) {
            four_space += 1;
        } else if (info.cols % 2 == 0) {
            two_space += 1;
        }
    }
    return if (two_space > 0 and two_space * 2 >= four_space) 2 else 4;
}
fn effective_indent_cols(
    source: []const u8,
    lines: []const u32,
    row: u32,
    raw_line: []const u8,
) u32 {
    const info = leading_indent_cols(raw_line);
    if (!info.blank) return info.cols;
    const count: u32 = if (lines.len > 1) @intCast(lines.len - 1) else 0;
    var prev_cols: u32 = 0;
    var r = row;
    var scanned: u32 = 0;
    while (r > 0 and scanned < 16) : (scanned += 1) {
        r -= 1;
        const p = leading_indent_cols(sel.line_slice(source, lines, r));
        if (!p.blank) {
            prev_cols = p.cols;
            break;
        }
    }
    if (prev_cols == 0) return 0;
    var next_cols: u32 = 0;
    r = row + 1;
    scanned = 0;
    while (r < count and scanned < 16) : (scanned += 1) {
        const n = leading_indent_cols(sel.line_slice(source, lines, r));
        if (!n.blank) {
            next_cols = n.cols;
            break;
        }
        r += 1;
    }
    return @min(prev_cols, next_cols);
}

fn draw_indent_guides(
    ctx: *titan.Context,
    source: []const u8,
    lines: []const u32,
    row: u32,
    raw_line: []const u8,
    indent_step: u32,
    code_left: f32,
    code_right: f32,
    row_y: f32,
    pitch: f32,
    advance: f32,
    scroll_x: f32,
    guide_w: f32,
    rgba: titan.command.Rgba,
) Error!void {
    if (indent_step == 0 or advance <= 0) return;
    const indent_cols = effective_indent_cols(source, lines, row, raw_line);
    if (indent_cols < indent_step) return;
    var tree = elements.open(ctx);
    defer tree.close();
    var col: u32 = 0;
    var drawn: u32 = 0;
    while (col < indent_cols and drawn < INDENT_GUIDES_MAX) : (col += indent_step) {
        const x = code_left + @as(f32, @floatFromInt(col)) * advance - scroll_x;
        if (x >= code_left and x + guide_w <= code_right) {
            const key = (@as(u64, row) << 16) | col;
            try tree.lower(ctx, div().at(@src()).key(key).tag("file_indent_guide")
                .anchored().left(x).top(row_y)
                .w(.{ .fixed = guide_w }).h(.{ .fixed = pitch })
                .bg(.border).fill_override(rgba));
            drawn += 1;
        }
    }
}

fn selected_identifier(files: *const Files) ?[]const u8 {
    const s = files.body.selection orelse return null;
    if (s.lines) return null;
    const count: u32 = if (files.lines.items.len > 1) @intCast(files.lines.items.len - 1) else 0;
    if (s.end.row >= count) return null;
    const raw_line = titan.markdown.clip_utf8(
        sel.line_slice(files.source.items, files.lines.items, s.end.row),
        LINE_BYTES_MAX,
    );
    if (!s.is_empty()) {
        if (s.anchor.row != s.end.row) return null;
        const lo = @min(s.anchor.byte, s.end.byte);
        const hi = @min(@max(s.anchor.byte, s.end.byte), @as(u32, @intCast(raw_line.len)));
        if (hi <= lo) return null;
        const slice = std.mem.trim(u8, raw_line[lo..hi], " \t");
        return if (is_identifier(slice)) slice else null;
    }
    if (raw_line.len == 0) return null;
    var pos: usize = @min(s.end.byte, @as(u32, @intCast(raw_line.len)));
    if (pos == raw_line.len or !is_ident_byte(raw_line[pos])) {
        if (pos > 0 and is_ident_byte(raw_line[pos - 1])) {
            pos -= 1;
        } else {
            return null;
        }
    }
    var lo = pos;
    while (lo > 0 and is_ident_byte(raw_line[lo - 1])) lo -= 1;
    var hi = pos + 1;
    while (hi < raw_line.len and is_ident_byte(raw_line[hi])) hi += 1;
    const slice = raw_line[lo..hi];
    return if (is_identifier(slice)) slice else null;
}

fn draw_ident_matches(
    ctx: *titan.Context,
    row: u32,
    raw_line: []const u8,
    ident: []const u8,
    selection: ?sel.Selection,
    code_left: f32,
    code_right: f32,
    row_y: f32,
    pitch: f32,
    advance: f32,
    scroll_x: f32,
    rgba: titan.command.Rgba,
) Error!void {
    if (ident.len == 0 or raw_line.len < ident.len or advance <= 0) return;
    var tree = elements.open(ctx);
    defer tree.close();
    var at: usize = 0;
    var drawn: u32 = 0;
    while (at + ident.len <= raw_line.len and drawn < IDENT_MATCHES_PER_LINE_MAX) {
        const found = std.mem.find(u8, raw_line[at..], ident) orelse break;
        const start = at + found;
        const end = start + ident.len;
        at = end;
        if (start > 0 and is_ident_byte(raw_line[start - 1])) continue;
        if (end < raw_line.len and is_ident_byte(raw_line[end])) continue;
        if (selection) |s| {
            if (!s.is_empty() and !s.lines and s.anchor.row == row and s.end.row == row) {
                const slo = @min(s.anchor.byte, s.end.byte);
                const shi = @max(s.anchor.byte, s.end.byte);
                if (start >= slo and end <= shi) continue;
            }
        }
        const col_start = titan.markdown.tab_fwd(raw_line, start);
        const col_end = titan.markdown.tab_fwd(raw_line, end);
        const raw_x0 = code_left + @as(f32, @floatFromInt(col_start)) * advance - scroll_x;
        const raw_x1 = code_left + @as(f32, @floatFromInt(col_end)) * advance - scroll_x;
        const x0 = @max(raw_x0, code_left);
        const x1 = @min(raw_x1, code_right);
        if (x1 <= x0) continue;
        const key = (@as(u64, row) << 16) | @as(u64, @intCast(start));
        try tree.lower(ctx, div().at(@src()).key(key).tag("file_ident_match")
            .anchored().left(x0).top(row_y)
            .w(.{ .fixed = x1 - x0 }).h(.{ .fixed = pitch })
            .bg(.accent).fill_override(rgba));
        drawn += 1;
    }
}
// no reference test: user request 2026-12-04 (sideways scroll of the file preview)
test "files view: a sideways wheel scrolls the code and the line numbers stay" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"wide.txt"});
    try testing.expect(files.open(.{ .path = "wide.txt" }));
    const wide: [300]u8 = @splat('n');
    const src = "START" ++ wide ++ "\nshort\n";
    try files.receive_source(gpa, src, src.len, &.{});
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const before = try titan.renderer.run_frame(ctx, &t, &screen);
    const number = text_x(before, "1") orelse return error.TextNotFound;
    const code = text_x(before, "START" ++ wide) orelse return error.TextNotFound;
    // The list is as wide as its widest line: aim at the view's visible center.
    const pane = (ctx.box_of(ctx.find_tag("files_view") orelse return error.TagNotFound) orelse
        return error.TagNotFound).center();
    try t.push(.{ .wheel = .{ .position = pane, .delta = .{ .x = 2, .y = 0 } } });
    _ = try t.settle(ctx, &screen);
    try testing.expect(files.scroll_x > 0);
    try testing.expect(ctx.find_tag("file_hbar") != null);
    const after = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(number, text_x(after, "1") orelse return error.TextNotFound);
    try testing.expectEqual(null, text_x(after, "START" ++ wide));
    var cut = false;
    for (after.commands) |command| switch (command.kind) {
        .text => |text| {
            const shown = after.text[text.text.start..][0..text.text.len];
            if (shown.len > 100 and shown.len < wide.len and command.box.x == code) cut = true;
        },
        else => {},
    };
    try testing.expect(cut);
    // A Shift + wheel goes sideways as well.
    const first = files.scroll_x;
    try t.push(.{ .wheel = .{
        .position = pane,
        .mods = .{ .shift = true },
        .delta = .{ .x = 0, .y = 1 },
    } });
    _ = try t.settle(ctx, &screen);
    try testing.expect(files.scroll_x > first);
}

// reference: src/gui/app_files.odin:233
test "files view: size_text matches reference KB, MB, and GB formatting" {
    const testing = std.testing;
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0 KB", size_text(&buf, 0));
    try testing.expectEqualStrings("1 KB", size_text(&buf, 1));
    try testing.expectEqualStrings("3 KB", size_text(&buf, 2500));
    try testing.expectEqualStrings("3 KB", size_text(&buf, 3072));
    try testing.expectEqualStrings("1.0 MB", size_text(&buf, 1 << 20));
    try testing.expectEqualStrings("1.5 GB", size_text(&buf, (1 << 30) + (1 << 29)));
}

// reference: src/gui/app_files.odin:267
test "files view: pixel mode draws Refresh and Copy path icon buttons" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 600 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "README.md", "blob.bin" });

    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("files_refresh") != null);

    // Open a binary file and verify "Binary file, 3 KB" and the Copy path icon button.
    try testing.expect(files.open(.{ .path = "blob.bin" }));
    files.preview = .{ .binary = 2500 };
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("copy_path") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Binary file, 3 KB") != null);
}

test "files view: the preview header shows the status and the line counts of a changed file" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 600 }, 1));
    defer t.deinit();

    var diff: DiffView = .{ .gpa = gpa };
    defer diff.deinit();
    try diff.load(&.{.{
        .path = "a.zig",
        .add = 2,
        .del = 1,
        .patch = "@@ -1 +1,2 @@\n-old\n+new\n+more\n",
    }}, "feat", "main");
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "a.zig", "same.zig" });
    const Screen = struct {
        files: *Files,
        diff: *DiffView,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{
                .font = 0,
                .focused = true,
                .composer = .none,
                .diff = self.diff,
            });
        }
    };
    var screen: Screen = .{ .files = &files, .diff = &diff };
    try testing.expect(files.open(.{ .path = "a.zig" }));
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("preview_status") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"+1\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"~1\"") != null);

    try testing.expect(files.open(.{ .path = "same.zig" }));
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(null, ctx.find_tag("preview_status"));
}

// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:42)
test "files view: gutter line numbers and active line use Targino LineNr and CursorLineNr" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"init.lua"});
    try testing.expect(files.open(.{ .path = "init.lua" }));
    files.active_line = 1;
    const src = "local x = 1;\nlocal y = 2;\n";
    try files.receive_source(gpa, src, src.len, &.{});

    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const frame = try titan.renderer.run_frame(ctx, &t, &screen);

    const dim_nr = comptime titan.themes.hex("#493441");
    const active_nr = comptime titan.themes.hex("#a1495c");
    const active_bg = comptime titan.themes.hex("#291c28");
    var found_dim = false;
    var found_active = false;
    var found_bg = false;
    for (frame.commands) |cmd| {
        switch (cmd.kind) {
            .text => |t_cmd| {
                const bytes = frame.text[t_cmd.text.start..][0..t_cmd.text.len];
                if (std.mem.eql(u8, bytes, "1")) {
                    found_dim = true;
                    try testing.expectEqual(dim_nr, t_cmd.color);
                } else if (std.mem.eql(u8, bytes, "2")) {
                    found_active = true;
                    try testing.expectEqual(active_nr, t_cmd.color);
                }
            },
            .rectangle => |rect| {
                if (std.meta.eql(active_bg, rect.color)) found_bg = true;
            },
            else => {},
        }
    }
    try testing.expect(found_dim);
    try testing.expect(found_active);
    try testing.expect(found_bg);
}

// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:249)
test "files view: drawn colours of lua and zig operators, keyword.operator and delimiters" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    const Role = ymir_client.wire.HighlightRole;
    const op_color = comptime titan.themes.hex("#794966");
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };

    // Lua snippet: =, ==, not, ~=, ;
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "init.lua", "roles.zig" });
    try testing.expect(files.open(.{ .path = "init.lua" }));
    const lua = "a = not b ~= c == d;";
    const lua_spans = [_]HighlightSpan{
        .{ 2, 1, @backingInt(Role.operator) },
        .{ 4, 3, @backingInt(Role.keyword_operator) },
        .{ 10, 2, @backingInt(Role.operator) },
        .{ 15, 2, @backingInt(Role.operator) },
        .{ 19, 1, @backingInt(Role.punct_delimiter) },
    };
    try files.receive_source(gpa, lua, lua.len, &lua_spans);
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const lua_frame = try titan.renderer.run_frame(ctx, &t, &screen);
    for ([_][]const u8{ "=", "not", "~=", "==", ";" }) |tok| {
        var matched = false;
        for (lua_frame.commands) |cmd| {
            if (cmd.kind != .text) continue;
            const bytes = std.mem.trim(
                u8,
                lua_frame.text[cmd.kind.text.text.start..][0..cmd.kind.text.text.len],
                " ",
            );
            if (std.mem.eql(u8, bytes, tok)) {
                matched = true;
                try testing.expectEqual(op_color, cmd.kind.text.color);
            }
        }
        try testing.expect(matched);
    }

    // Zig snippet: = and ;
    try testing.expect(files.open(.{ .path = "roles.zig" }));
    const zig = "const x = 1;";
    const zig_spans = [_]HighlightSpan{
        .{ 8, 1, @backingInt(Role.operator) },
        .{ 11, 1, @backingInt(Role.punct_delimiter) },
    };
    try files.receive_source(gpa, zig, zig.len, &zig_spans);
    _ = try t.settle(ctx, &screen);
    const zig_frame = try titan.renderer.run_frame(ctx, &t, &screen);
    for ([_][]const u8{ "=", ";" }) |tok| {
        var matched = false;
        for (zig_frame.commands) |cmd| {
            if (cmd.kind != .text) continue;
            const bytes = std.mem.trim(
                u8,
                zig_frame.text[cmd.kind.text.text.start..][0..cmd.kind.text.text.len],
                " ",
            );
            if (std.mem.eql(u8, bytes, tok)) {
                matched = true;
                try testing.expectEqual(op_color, cmd.kind.text.color);
            }
        }
        try testing.expect(matched);
    }
}

test "files view: empty and loading states show action or spinner, never both" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const widths = [_]f32{ 320, 720 };
    for (widths) |w| {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = w, .height = 480 }, 1));
        defer t.deinit();

        var files: Files = .{};
        defer files.deinit(gpa);
        const Screen = struct {
            files: *Files,
            width: f32,
            pub fn run(self: *@This(), c: *titan.Context) Error!void {
                try self.files.draw(gpa, c, self.width, .{
                    .font = 0,
                    .focused = true,
                    .composer = .none,
                });
            }
        };
        var screen: Screen = .{ .files = &files, .width = w };

        // Loading state: shows spinner and loading text, never the empty state text.
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("files_loading") != null);
        for (kit.Spinner.GLYPHS) |glyph| {
            if (std.mem.find(u8, t.recorded(), glyph) != null) break;
        } else return error.NoSpinner;
        try testing.expect(ctx.find_tag("files_empty") == null);
        try testing.expect(std.mem.find(u8, t.recorded(), "Loading paths…") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "No project files found") == null);

        // Empty state: shows EmptyState with Refresh action; clicking starts loading.
        files.receive(&.{});
        _ = try t.settle(ctx, &screen);
        const empty_box = ctx.box_of(ctx.find_tag("files_empty").?).?;
        const refresh_box = ctx.box_of(ctx.find_tag("files_empty_refresh").?).?;
        try testing.expect(ctx.find_tag("files_loading") == null);
        try testing.expect(refresh_box.y >= empty_box.y);
        try testing.expect(std.mem.find(u8, t.recorded(), "No project files found") != null);
        try t.click_tag(ctx, "files_empty_refresh");
        _ = try t.settle(ctx, &screen);
        try testing.expectEqual(.loading, files.result);

        // Empty filter matches: shows compact EmptyState with Clear filter action.
        files.receive(&.{"src/main.zig"});
        const query = "zzz";
        @memcpy(files.filter.bytes[0..query.len], query);
        files.filter.len = query.len;
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("files_matches_empty") != null);
        try testing.expect(ctx.find_tag("files_clear_filter") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "No matching files") != null);
        try t.click_tag(ctx, "files_clear_filter");
        _ = try t.settle(ctx, &screen);
        try testing.expectEqual(0, files.filter.len);
    }
}

test "files view menu: Escape and a click outside close it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 480, .height = 480 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "main.zig", "other.zig" });

    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw_menu(c);
            try self.files.draw(gpa, c, 480, .{
                .font = 0,
                .focused = true,
                .composer = .none,
            });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);

    for ([_]bool{ false, true }) |outside| {
        const row = try titan.testing.Testing.center_of(ctx, "files_path");
        try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = row } });
        _ = try t.settle(ctx, &screen);
        try testing.expect(files.menu != null);
        try testing.expect(ctx.find_tag("files_menu") != null);

        if (outside) {
            const card = ctx.box_of(ctx.find_tag("files_menu").?).?;
            const point: titan.event.Point = .{ .x = card.x + card.width + 40, .y = card.y };
            try t.click(point);
        } else {
            try t.press_key(.escape, .{});
        }
        _ = try t.settle(ctx, &screen);
        try testing.expect(files.menu == null);
        try testing.expect(ctx.find_tag("files_menu") == null);
    }
}

test "files vbar: source lines and clip stay clear of the vertical scrollbar" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 240 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"tall.txt"});
    try testing.expect(files.open(.{ .path = "tall.txt" }));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const wide: [160]u8 = @splat('x');
    for (0..40) |_| {
        try buf.appendSlice(gpa, "LINE_");
        try buf.appendSlice(gpa, &wide);
        try buf.append(gpa, '\n');
    }
    try files.receive_source(gpa, buf.items, buf.items.len, &.{});
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const frame = try titan.renderer.run_frame(ctx, &t, &screen);
    const vbar = ctx.box_of(ctx.find_tag("file_vbar") orelse return error.MissingVbar).?;
    const line_box = ctx.box_of(ctx.find_tag("file_line_0") orelse return error.MissingLine).?;
    try testing.expect(line_box.x + line_box.width <= vbar.x);
    // Scissor active when drawing the code text must clip before the vertical bar.
    var active_clip: titan.metrics.Rect = .{};
    var saw_code = false;
    for (frame.commands) |cmd| switch (cmd.kind) {
        .scissor_start => active_clip = cmd.box,
        .text => |txt| {
            const shown = frame.text[txt.text.start..][0..txt.text.len];
            if (std.mem.startsWith(u8, shown, "LINE_")) {
                saw_code = true;
                const clipped_right = @min(
                    cmd.box.x + cmd.box.width,
                    active_clip.x + active_clip.width,
                );
                try testing.expect(clipped_right <= vbar.x);
            }
        },
        else => {},
    };
    try testing.expect(saw_code);
}

test "files view: vertical scrollbar drag and gutter press do not start text selection" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 320, .height = 220 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"tall.txt"});
    try testing.expect(files.open(.{ .path = "tall.txt" }));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..80) |i| {
        var line: [32]u8 = undefined;
        const text = std.mem.print(&line, "line {d} content\n", .{i + 1}) catch unreachable;
        try buf.appendSlice(gpa, text);
    }
    try files.receive_source(gpa, buf.items, buf.items.len, &.{});
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 320, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);

    const vbar = ctx.box_of(ctx.find_tag("file_vbar") orelse return error.MissingVbar).?;
    const press_pt: titan.metrics.Point = .{ .x = vbar.x + vbar.width * 0.5, .y = vbar.y + 4 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = press_pt } });
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(@as(?@TypeOf(files.body.selection.?), null), files.body.selection);

    const drag_pt: titan.metrics.Point = .{ .x = vbar.x - 40, .y = vbar.y + vbar.height * 0.6 };
    try t.push(.{ .motion = .{ .button = .left, .position = drag_pt } });
    _ = try t.settle(ctx, &screen);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = drag_pt } });
    _ = try t.settle(ctx, &screen);

    try testing.expect(files.body.first > 0);
    try testing.expectEqual(@as(?@TypeOf(files.body.selection.?), null), files.body.selection);
}

test "files view: small wheel steps move the lines by pixels, to an end flush with the list" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 320, .height = 220 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"tall.txt"});
    try testing.expect(files.open(.{ .path = "tall.txt" }));
    const text = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\nq\nr\ns\nt\n";
    try files.receive_source(gpa, text, text.len, &.{});
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 320, .{ .font = 0, .focused = true, .composer = .none });
        }

        fn line(c: *const titan.Context, tag: []const u8) !titan.metrics.Rect {
            return c.box_of(c.find_tag(tag) orelse return error.MissingLine) orelse
                error.MissingLine;
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const first = try Screen.line(ctx, "file_line_3");
    const at = first.center();
    var distance: f32 = 0;
    for ([_]f32{ 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1 }) |direction| {
        try t.push(.{ .wheel = .{
            .position = at,
            .delta = .{ .x = 0, .y = 0.25 * direction },
        } });
        _ = try t.settle(ctx, &screen);
        distance += 0.25 * first.height * direction;
        const now = try Screen.line(ctx, "file_line_3");
        try testing.expectApproxEqAbs(distance, first.y - now.y, 1);
    }

    try t.push(.{ .wheel = .{ .position = at, .delta = .{ .x = 0, .y = 50 } } });
    _ = try t.settle(ctx, &screen);
    const last = try Screen.line(ctx, "file_line_19");
    const end = last.y + last.height;
    // One more step finds no more content.
    try t.push(.{ .wheel = .{ .position = at, .delta = .{ .x = 0, .y = 1 } } });
    _ = try t.settle(ctx, &screen);
    const still = try Screen.line(ctx, "file_line_19");
    try testing.expectEqual(end, still.y + still.height);
    try testing.expect(files.body.top().px > 0);
}

test "files view: tree rows render file-type icons for zig and markdown files" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 400, .height = 240 }, 1));
    defer t.deinit();

    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "README.md", "main.zig" });
    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw_tree_view(c, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    const frame = try titan.renderer.run_frame(ctx, &t, &screen);
    var saw_zig = false;
    var saw_md = false;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = frame.user_data(cmd) orelse continue;
        if (data.file_icon == .zig) saw_zig = true;
        if (data.file_icon == .markdown) saw_md = true;
    }
    try testing.expect(saw_zig);
    try testing.expect(saw_md);
}

fn count_ident_match_cmds(frame: titan.command.Frame) u32 {
    var count: u32 = 0;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .rectangle) continue;
        const data = frame.user_data(cmd) orelse continue;
        const tag = frame.text[data.tag.start..][0..data.tag.len];
        if (std.mem.eql(u8, tag, "file_ident_match")) count += 1;
    }
    return count;
}

test "files view: matching identifiers highlight whole-word occurrences and skip active selection" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 360 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{"ident.zig"});
    try testing.expect(files.open(.{ .path = "ident.zig" }));
    const src =
        "const foo = 1; // foo\n" ++
        "const foobar = my_foo + _foo + foo_bar;\n" ++
        "return (foo) + foo;\n";
    try files.receive_source(gpa, src, src.len, &.{});

    const Screen = struct {
        files: *Files,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.files.draw(gpa, c, 500, .{ .font = 0, .focused = true, .composer = .none });
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);

    // Select exact "foo" on line 0 (bytes 6..9): skips active selection, skips partial words
    // (foobar, my_foo, _foo, foo_bar), highlights 1 match on line 0 and 2 matches on line 2.
    files.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 0, .byte = 6 },
        .end = .{ .row = 0, .byte = 9 },
        .lines = false,
        .dragging = false,
    };
    try testing.expectEqualStrings("foo", selected_identifier(&files).?);
    const frame_exact = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(ctx.find_tag("file_ident_match") != null);
    try testing.expectEqual(@as(u32, 3), count_ident_match_cmds(frame_exact));

    // Selection with surrounding spaces (" foo ", bytes 5..10) trims to "foo" and skips itself.
    files.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 0, .byte = 5 },
        .end = .{ .row = 0, .byte = 10 },
        .lines = false,
        .dragging = false,
    };
    try testing.expectEqualStrings("foo", selected_identifier(&files).?);
    const frame_trimmed = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(@as(u32, 3), count_ident_match_cmds(frame_trimmed));

    // Non-identifier selections (spaces/operators, digits, multi-line) produce no highlights.
    files.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 0, .byte = 6 },
        .end = .{ .row = 0, .byte = 13 },
        .lines = false,
        .dragging = false,
    };
    try testing.expectEqual(@as(?[]const u8, null), selected_identifier(&files));
    const frame_expr = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(@as(u32, 0), count_ident_match_cmds(frame_expr));

    files.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 0, .byte = 12 },
        .end = .{ .row = 0, .byte = 13 },
        .lines = false,
        .dragging = false,
    };
    try testing.expectEqual(@as(?[]const u8, null), selected_identifier(&files));

    files.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 0, .byte = 6 },
        .end = .{ .row = 1, .byte = 9 },
        .lines = false,
        .dragging = false,
    };
    try testing.expectEqual(@as(?[]const u8, null), selected_identifier(&files));
    const frame_multi = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(@as(u32, 0), count_ident_match_cmds(frame_multi));
}
test "files view: the finder gives the focus back to the control that had it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var files: Files = .{};
    defer files.deinit(gpa);
    files.receive(&.{ "README.md", "src/main.zig" });
    const Screen = struct {
        files: *Files,
        opener: titan.Id = .none,
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            _ = try titan.Button.draw(c, @src(), "Opener", .{ .tag = "opener" });
            self.opener = c.find_tag("opener") orelse .none;
            try self.files.draw_finder(c);
        }
    };
    var screen: Screen = .{ .files = &files };
    _ = try t.settle(ctx, &screen);
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try testing.expect(screen.opener != .none);
    ctx.focus = screen.opener;
    files.open_finder(ctx);
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.focus != screen.opener);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &screen);
    try testing.expect(!files.finder_shown);
    try testing.expectEqual(screen.opener, ctx.focus);
}
test {
    _ = @import("files_view_test.zig");
}
