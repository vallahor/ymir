//! Transcript image indexing, scoped inline expansion, retry backoff, cached textures,
//! bounded file/memory reads, inline thumbnail layout and multi-tab image panel state.
//! Reference: `a0301b53d:src/gui/app_images.odin` and `a0301b53d:src/gui/app_img_load.odin`.
const ImagePipeline = @This();
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const Images = @import("Images.zig");
const PathCache = @import("PathCache.zig");
const markdown = titan.markdown;

const Allocator = std.mem.Allocator;
const Timeline = ymir_client.timeline.Timeline;
const RowView = ymir_client.timeline.RowView;
const assert = std.debug.assert;
const elements = titan.elements;
const div = elements.div;
const Gap = titan.components.Gap;

/// Textures kept in cache before unused entries are evicted at the next frame start.
pub const CACHE_MAX: u32 = 24;
/// In-memory byte copies kept for `mem:` sources before clearing.
pub const MEM_MAX: u32 = 16;
/// Maximum file size read for viewing an image from disk.
pub const FILE_BYTES_MAX: u32 = 64 << 20;
/// Maximum inline thumbnail dimensions in logical pixels.
pub const THUMB_HEIGHT_MAX: f32 = 240;
pub const THUMB_WIDTH_MAX: f32 = 480;
/// Logical pixel gap above, below and between inline thumbnails.
pub const THUMB_GAP: f32 = 6;
/// Minimum zoom ratio relative to fit zoom and absolute lower bound.
pub const ZOOM_MIN_RATIO: f32 = 0.25;
pub const ZOOM_MIN_ABS: f32 = 0.01;
/// Maximum zoom in screen pixels per image pixel.
pub const ZOOM_MAX: f32 = 32;

pub const ZoomInput = enum(u8) {
    none,
    pinch,
    modifier_wheel,
};
/// Failed retries for a retryable source before marking it unreadable.
pub const RETRIES_MAX: u32 = 40;
/// Known dimensions kept before trimming uncached entries.
pub const DIMS_KEEP_MAX: u32 = 2048;
/// Bounded limits on tabs, indexed refs, expanded scopes and pending load requests.
pub const TABS_MAX: u32 = 64;
pub const REFS_MAX: u32 = 4096;
pub const OPEN_MAX: u32 = 4096;
pub const LOAD_QUEUE_MAX: u32 = 128;
pub const SRC_BYTES_MAX: u32 = 4096;
const PATH_TOKENS_MAX: u32 = 4096;

pub const Dims = union(enum) {
    ready: struct { width: u32, height: u32 },
    unreadable,

    pub fn eql(a: Dims, b: Dims) bool {
        return switch (a) {
            .unreadable => b == .unreadable,
            .ready => |ra| switch (b) {
                .unreadable => false,
                .ready => |rb| ra.width == rb.width and ra.height == rb.height,
            },
        };
    }
};

pub const CacheEntry = struct {
    source: ?titan.command.ImageId = null,
    width: u32 = 0,
    height: u32 = 0,
    loading: bool = false,
    used: u64 = 0,
    retry_at_ms: u64 = 0,
    tries: u32 = 0,
    failure: ?titan.images.Failure = null,

    pub fn failure_label(entry: CacheEntry) []const u8 {
        return if (entry.failure) |reason| reason.label() else "Image data unavailable";
    }
};

pub const LoadResult = union(enum) {
    ready: struct {
        source: titan.command.ImageId,
        width: u32,
        height: u32,
    },
    failed: struct {
        retryable: bool = false,
        reason: ?titan.images.Failure = null,
    },
};

pub const Ref = struct {
    src: []u8,
    file: []u8,
    item: u32,
};

pub const NamedRef = struct {
    name: []const u8,
    item: u32,
    index: u32,
};

pub const Tab = struct {
    src: []u8,
    zoom: f32 = 0,
    at_x: f32 = 0,
    at_y: f32 = 0,
    item: ?u32 = null,
    view_id: u64 = 0,
};

pub const ThumbSize = struct {
    width: f32,
    height: f32,
    known: bool,
};

pub const ViewTransform = struct {
    zoom: f32,
    at_x: f32,
    at_y: f32,
};

pub const RefsAt = struct {
    view_id: u64 = 0,
    epoch: u64 = 0,
    count: u32 = 0,
    last_size: usize = 0,
    exists_count: u32 = 0,
};

pub const ReadError = Allocator.Error || error{ TooLarge, Unreadable };
pub const DrawError = titan.context.Error || Allocator.Error;

/// Cached textures keyed by owned source string.
cache: std.StringHashMapUnmanaged(CacheEntry) = .empty,
/// Scoped inline toggle overrides (`scope_key(scope, src)` -> true).
open: std.StringHashMapUnmanaged(void) = .empty,
/// Scopes laid out with an image whose dimensions were not yet known.
wait: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// Bumped when `open` or `dims` changes so layouts re-measure.
ver: u64 = 0,
/// Open image tabs in the right panel, in open order.
tabs: std.ArrayList(Tab) = .empty,
/// Active image tab source (owned; empty means none).
panel: []u8 = &.{},
/// True when the image tab is currently shown in the right panel.
panel_on: bool = false,
/// When true, attached images keep original resolution within safe decode memory caps.
full_resolution: bool = false,
/// Current panel view state: `zoom == 0` means Fit.
zoom: f32 = 0,
at_x: f32 = 0,
at_y: f32 = 0,
dragging: bool = false,
drag_last_x: f32 = 0,
drag_last_y: f32 = 0,
panel_item: ?u32 = null,
panel_view_id: u64 = 0,
/// Distinct images in the current view in order of first appearance.
refs: std.ArrayList(Ref) = .empty,
refs_at: RefsAt = .{},
/// Byte copies for `mem:` sources (owned keys and byte slices).
mem: std.StringHashMapUnmanaged([]u8) = .empty,
/// Known dimensions keyed by owned source string.
dims: std.StringHashMapUnmanaged(Dims) = .empty,
dims_gen: u64 = 0,
/// Frame counter for cache aging.
frame: u64 = 0,
/// Earliest pending retry wake timestamp in ms (0 = none).
next_wake_ms: u64 = 0,
/// Pending asynchronous/deferred load requests (owned source strings).
load_queue: std.ArrayList([]u8) = .empty,
/// Pending timeline jump requested by a caption or panel source button.
pending_goto: ?u32 = null,
/// Pending panel open requested from an inline thumbnail right-click.
pending_panel_open: ?struct { src: [SRC_BYTES_MAX]u8, len: u16, item: ?u32 } = null,

pub const empty: ImagePipeline = .{};

/// Backoff in ms after `tries` failed reads: 250, 500, 1000, 2000, then every 4000 ms.
/// reference: src/gui/app_images.odin:51 (`img_retry_ms`)
pub fn retry_delay_ms(tries: u32) u64 {
    const shift: u6 = if (tries <= 1) 0 else @intCast(@min(tries - 1, 4));
    return @as(u64, 250) << shift;
}

/// Dispose of all cached entries, memory copies, dims, scopes, tabs, refs and queued loads.
/// reference: src/gui/app_images.odin:99 (`img_destroy`)
pub fn deinit(pipeline: *ImagePipeline, gpa: Allocator) void {
    pipeline.clear_cache(gpa);
    pipeline.cache.deinit(gpa);
    pipeline.mem_clear(gpa);
    pipeline.mem.deinit(gpa);
    var dit = pipeline.dims.keyIterator();
    while (dit.next()) |key| gpa.free(key.*);
    pipeline.dims.deinit(gpa);
    pipeline.close_all(gpa);
    pipeline.wait.deinit(gpa);
    pipeline.open.deinit(gpa);
    if (pipeline.panel.len > 0) gpa.free(pipeline.panel);
    for (pipeline.tabs.items) |tab| gpa.free(tab.src);
    pipeline.tabs.deinit(gpa);
    pipeline.refs_drop(gpa, 0);
    pipeline.refs.deinit(gpa);
    for (pipeline.load_queue.items) |src| gpa.free(src);
    pipeline.load_queue.deinit(gpa);
    pipeline.* = undefined;
}

/// Drop indexed image references at and after `from`.
/// reference: src/gui/app_images.odin:118 (`refs_drop`)
pub fn refs_drop(pipeline: *ImagePipeline, gpa: Allocator, from: u32) void {
    while (pipeline.refs.items.len > 0) {
        const last = pipeline.refs.items[pipeline.refs.items.len - 1];
        if (last.item < from) break;
        const removed = pipeline.refs.pop().?;
        gpa.free(removed.src);
        gpa.free(removed.file);
    }
}

/// Fingerprint row content size for incremental image indexing.
/// reference: src/gui/app_images.odin:127 (`item_size`)
pub fn item_size(row: RowView) usize {
    const markers = if (row.kind == .user_message) count_sent_markers(row.body) else 0;
    return row.body.len + row.title.len + row.subject.len + row.extra.len + markers +
        row.image_count;
}

fn count_sent_markers(body: []const u8) u32 {
    var from: u32 = 0;
    var highest: u32 = 0;
    for (0..Images.COUNT_MAX * 4) |_| {
        const marker = Images.sent_marker(body, from) orelse break;
        if (marker.number > highest) highest = marker.number;
        from = marker.end;
    }
    return highest;
}

/// Refresh and invalidate the visible transcript image index.
/// reference: src/gui/app_images.odin:133 (`img_refs_update`)
pub fn refs_update(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    view_id: u64,
    epoch: u64,
    timeline: *const Timeline,
    paths: *const PathCache,
) Allocator.Error!void {
    const count = timeline.row_count();
    const exists_count: u32 = @intCast(paths.entries.count());
    const at = &pipeline.refs_at;
    if (at.view_id != view_id or at.epoch != epoch or count < at.count or
        at.exists_count > exists_count)
    {
        pipeline.refs_drop(gpa, 0);
        at.* = .{ .view_id = view_id, .epoch = epoch };
    }
    const from: u32 = if (at.count > 0) at.count - 1 else 0;
    const same_last = at.count == 0 or item_size(timeline.row(at.count - 1)) == at.last_size;
    if (at.count == count and same_last and exists_count == at.exists_count) return;
    pipeline.refs_drop(gpa, from);
    var idx = from;
    while (idx < count) : (idx += 1) {
        try pipeline.refs_of(gpa, timeline.row(idx), idx, paths);
    }
    at.count = count;
    at.last_size = if (count > 0) item_size(timeline.row(count - 1)) else 0;
    at.exists_count = exists_count;
}

/// Add a distinct image source to the reference index.
/// reference: src/gui/app_images.odin:152 (`refs_of.add`)
pub fn refs_add(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    src: []const u8,
    file: []const u8,
    item: u32,
) Allocator.Error!void {
    if (src.len == 0 or src.len > SRC_BYTES_MAX) return;
    if (pipeline.refs.items.len >= REFS_MAX) return;
    for (pipeline.refs.items) |existing| {
        if (std.mem.eql(u8, existing.src, src)) return;
    }
    const src_copy = try gpa.dupe(u8, src);
    errdefer gpa.free(src_copy);
    const file_copy = try gpa.dupe(u8, file);
    errdefer gpa.free(file_copy);
    try pipeline.refs.append(gpa, .{
        .src = src_copy,
        .file = file_copy,
        .item = item,
    });
}

/// Index distinct image sources from user, tool and assistant items.
/// reference: src/gui/app_images.odin:151 (`refs_of`)
pub fn refs_of(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    row: RowView,
    item: u32,
    paths: *const PathCache,
) Allocator.Error!void {
    var src_buf: [SRC_BYTES_MAX]u8 = undefined;
    switch (row.kind) {
        .user_message => {
            const count = @max(row.image_count, count_sent_markers(row.body));
            const ts_ms: i64 = if (row.at_s) |sec| sec * 1000 else 0;
            var n: u32 = 1;
            while (n <= count) : (n += 1) {
                if (user_src(&src_buf, row.id, ts_ms, n)) |src| {
                    try pipeline.refs_add(gpa, src, "", item);
                }
            }
        },
        .tool_call => {
            if (tool_src(&src_buf, row, paths)) |src| {
                const base = std.fs.path.basenameWindows(row.subject);
                try pipeline.refs_add(gpa, src, base, item);
            }
        },
        .agent_message => {
            try pipeline.index_assistant_paths(gpa, row.body, item, paths);
        },
        else => {},
    }
}

fn index_assistant_paths(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    body: []const u8,
    item: u32,
    paths: *const PathCache,
) Allocator.Error!void {
    // Inline code spans can hold image paths; treat backticks and whitespace as delimiters.
    var pos: usize = 0;
    var scanned: u32 = 0;
    while (pos < body.len and scanned < PATH_TOKENS_MAX) : (scanned += 1) {
        while (pos < body.len and is_path_delim(body[pos])) pos += 1;
        if (pos >= body.len) break;
        const start = pos;
        while (pos < body.len and !is_path_delim(body[pos])) pos += 1;
        const raw = trim_token_punct(body[start..pos]);
        if (raw.len < 2) continue;
        const path = markdown.split_line(raw).path;
        if (!is_image_path(path)) continue;
        if (!markdown.looks_like_path(path)) continue;
        const resolved = paths.abs(path) orelse continue;
        try pipeline.refs_add(gpa, resolved, std.fs.path.basenameWindows(path), item);
    }
}

fn is_path_delim(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or
        byte == '`' or byte == '(' or byte == ')' or byte == '[' or byte == ']' or
        byte == '<' or byte == '>' or byte == '"' or byte == '\'' or byte == ',';
}

fn trim_token_punct(token: []const u8) []const u8 {
    var end = token.len;
    while (end > 0) {
        switch (token[end - 1]) {
            '.', ';', '!', '?', ':' => end -= 1,
            else => break,
        }
    }
    return token[0..end];
}

/// Name an image by first appearance and source filename: "Image N" or "Image N · file".
/// reference: src/gui/app_images.odin:172 (`img_name`)
pub fn image_name(pipeline: *const ImagePipeline, buf: []u8, src: []const u8) ?NamedRef {
    for (pipeline.refs.items, 0..) |ref, idx| {
        if (!std.mem.eql(u8, ref.src, src)) continue;
        const number: u32 = @intCast(idx + 1);
        const formatted = if (ref.file.len == 0)
            std.mem.print(buf, "Image {d}", .{number}) catch return null
        else
            std.mem.print(buf, "Image {d} · {s}", .{ number, ref.file }) catch return null;
        return .{ .name = formatted, .item = ref.item, .index = @intCast(idx) };
    }
    return null;
}

/// Request scrolling the timeline to `item`.
/// reference: src/gui/app_images.odin:183 (`img_goto`)
pub fn goto_item(pipeline: *ImagePipeline, item: u32) void {
    pipeline.pending_goto = item;
}

pub fn take_goto(pipeline: *ImagePipeline) ?u32 {
    const target = pipeline.pending_goto;
    pipeline.pending_goto = null;
    return target;
}

/// Clear all cached texture entries and owned source keys.
/// reference: src/gui/app_images.odin:189 (`img_clear_cache`)
pub fn clear_cache(pipeline: *ImagePipeline, gpa: Allocator) void {
    var it = pipeline.cache.keyIterator();
    while (it.next()) |key| gpa.free(key.*);
    pipeline.cache.clearRetainingCapacity();
}

/// Reset all expanded inline images and pending layout waits.
/// reference: src/gui/app_images.odin:198 (`img_close_all`)
pub fn close_all(pipeline: *ImagePipeline, gpa: Allocator) void {
    var it = pipeline.open.keyIterator();
    while (it.next()) |key| gpa.free(key.*);
    pipeline.open.clearRetainingCapacity();
    pipeline.wait.clearRetainingCapacity();
    pipeline.ver += 1;
}

/// Start of a frame: evict unused cached textures past `CACHE_MAX` and refresh refs.
/// reference: src/gui/app_images.odin:206 (`img_frame`)
pub fn begin_frame(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    view_id: u64,
    epoch: u64,
    timeline: *const Timeline,
    paths: *const PathCache,
) Allocator.Error!void {
    pipeline.frame += 1;
    pipeline.next_wake_ms = 0;
    if (pipeline.cache.count() > CACHE_MAX) {
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(gpa);
        var it = pipeline.cache.iterator();
        while (it.next()) |entry| {
            const val = entry.value_ptr.*;
            if (!val.loading and val.used + 1 < pipeline.frame) {
                try stale.append(gpa, entry.key_ptr.*);
            }
        }
        for (stale.items) |key| {
            if (pipeline.cache.fetchRemove(key)) |removed| {
                gpa.free(removed.key);
            }
        }
    }
    try pipeline.refs_update(gpa, view_id, epoch, timeline, paths);
}

/// Recognize an image path from its extension.
/// reference: src/gui/app_images.odin:220 (`img_is_path`)
pub fn is_image_path(path: []const u8) bool {
    const ext = std.fs.path.extension(std.fs.path.basenameWindows(path));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tga" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
    }
    return false;
}

/// Identify a user image by entry id or timestamp and 1-based ordinal.
/// reference: src/gui/app_images.odin:227 (`img_user_src`)
pub fn user_src(buf: []u8, entry: []const u8, ts_ms: i64, ordinal: u32) ?[]const u8 {
    assert(ordinal > 0);
    if (entry.len > 0) {
        return std.mem.print(buf, "entry:{s}#{d}", .{ entry, ordinal }) catch null;
    }
    return std.mem.print(buf, "ts:{d}#{d}", .{ ts_ms, ordinal }) catch null;
}

/// Identify a Read tool image from disk if known to exist, else `"tool:<id>"`.
/// reference: src/gui/app_images.odin:233 (`img_tool_src`)
pub fn tool_src(buf: []u8, row: RowView, paths: *const PathCache) ?[]const u8 {
    if (row.kind != .tool_call or row.detail != .tool) return null;
    if (row.detail.tool.verb != .read) return null;
    if (!is_image_path(row.subject)) return null;
    if (paths.abs(row.subject)) |abs_path| {
        if (abs_path.len > buf.len) return null;
        @memcpy(buf[0..abs_path.len], abs_path);
        return buf[0..abs_path.len];
    }
    return std.mem.print(buf, "tool:{s}", .{row.id}) catch null;
}

pub fn scope_of(item: u32, is_subagent: bool) u64 {
    return (@as(u64, @intFromBool(is_subagent)) << 32) | item;
}

pub fn scope_item(scope: u64) u32 {
    return @truncate(scope);
}

/// Key inline expansion by both scope and source string (`"<hex>|<src>"`).
/// reference: src/gui/app_images.odin:240 (`img_key`)
pub fn scope_key(buf: []u8, scope: u64, src: []const u8) ?[]const u8 {
    return std.mem.print(buf, "{x}|{s}", .{ scope, src }) catch null;
}

/// Whether any inline image may be shown in the chat.
/// reference: src/gui/app_images.odin:245 (`img_any`)
pub fn any_shown(pipeline: *const ImagePipeline, images_folded: bool) bool {
    return !images_folded or pipeline.open.count() > 0;
}

/// Whether `src` is expanded inline under `scope`.
/// reference: src/gui/app_images.odin:250 (`img_shown`)
pub fn is_shown(
    pipeline: *const ImagePipeline,
    images_folded: bool,
    scope: u64,
    src: []const u8,
) bool {
    var buf: [SRC_BYTES_MAX + 24]u8 = undefined;
    const key = scope_key(&buf, scope, src) orelse return !images_folded;
    return pipeline.open.contains(key) == images_folded;
}

/// Toggle a scoped inline image and bump layout version. Returns new shown state.
/// reference: src/gui/app_images.odin:254 (`img_toggle`)
pub fn toggle(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    images_folded: bool,
    scope: u64,
    src: []const u8,
) Allocator.Error!bool {
    var buf: [SRC_BYTES_MAX + 24]u8 = undefined;
    const key = scope_key(&buf, scope, src) orelse return !images_folded;
    if (pipeline.open.fetchRemove(key)) |removed| {
        gpa.free(removed.key);
    } else if (pipeline.open.count() < OPEN_MAX) {
        const owned = try gpa.dupe(u8, key);
        errdefer gpa.free(owned);
        try pipeline.open.put(gpa, owned, {});
    }
    pipeline.ver += 1;
    return pipeline.is_shown(images_folded, scope, src);
}

/// Find an existing image panel tab by source.
/// reference: src/gui/app_images.odin:288 (`img_tab_find`)
pub fn tab_find(pipeline: *const ImagePipeline, src: []const u8) ?usize {
    for (pipeline.tabs.items, 0..) |tab, idx| {
        if (std.mem.eql(u8, tab.src, src)) return idx;
    }
    return null;
}

/// Open `src` in an image panel tab (reusing existing tab if present) and remember its origin.
/// reference: src/gui/app_images.odin:277 (`img_panel_open`)
pub fn panel_open(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    src: []const u8,
    item: ?u32,
    view_id: u64,
) Allocator.Error!void {
    if (src.len == 0 or src.len > SRC_BYTES_MAX) return;
    const idx = pipeline.tab_find(src) orelse blk: {
        if (pipeline.tabs.items.len >= TABS_MAX) {
            const oldest = pipeline.tabs.orderedRemove(0);
            gpa.free(oldest.src);
        }
        const copy = try gpa.dupe(u8, src);
        errdefer gpa.free(copy);
        try pipeline.tabs.append(gpa, .{ .src = copy });
        break :blk pipeline.tabs.items.len - 1;
    };
    pipeline.tabs.items[idx].item = item;
    pipeline.tabs.items[idx].view_id = view_id;
    try pipeline.tab_show(gpa, idx);
}

/// Switch to image tab `index`, saving current zoom/pan and restoring the selected tab's state.
/// reference: src/gui/app_images.odin:294 (`img_tab_show`)
pub fn tab_show(pipeline: *ImagePipeline, gpa: Allocator, index: usize) Allocator.Error!void {
    assert(index < pipeline.tabs.items.len);
    if (pipeline.tab_find(pipeline.panel)) |prev| {
        pipeline.tabs.items[prev].zoom = pipeline.zoom;
        pipeline.tabs.items[prev].at_x = pipeline.at_x;
        pipeline.tabs.items[prev].at_y = pipeline.at_y;
    }
    const target = pipeline.tabs.items[index];
    if (!std.mem.eql(u8, pipeline.panel, target.src)) {
        const copy = try gpa.dupe(u8, target.src);
        if (pipeline.panel.len > 0) gpa.free(pipeline.panel);
        pipeline.panel = copy;
    }
    pipeline.panel_item = target.item;
    pipeline.panel_view_id = target.view_id;
    pipeline.panel_on = true;
    pipeline.zoom = target.zoom;
    pipeline.at_x = target.at_x;
    pipeline.at_y = target.at_y;
    pipeline.dragging = false;
}

/// Close `src`'s image tab and select its neighbour (or close the image panel when last).
/// reference: src/gui/app_images.odin:307 (`img_tab_close`)
pub fn tab_close(pipeline: *ImagePipeline, gpa: Allocator, src: []const u8) Allocator.Error!void {
    const idx = pipeline.tab_find(src) orelse return;
    const shown = std.mem.eql(u8, pipeline.panel, src);
    const removed = pipeline.tabs.orderedRemove(idx);
    gpa.free(removed.src);
    if (!shown) return;
    if (pipeline.tabs.items.len > 0) {
        const was_on = pipeline.panel_on;
        try pipeline.tab_show(gpa, @min(idx, pipeline.tabs.items.len - 1));
        pipeline.panel_on = was_on;
        return;
    }
    if (pipeline.panel.len > 0) gpa.free(pipeline.panel);
    pipeline.panel = &.{};
    pipeline.panel_on = false;
    pipeline.panel_item = null;
    pipeline.dragging = false;
}

/// Name an image panel tab from filename, transcript index or fallback `"Image"`.
/// reference: src/gui/app_images.odin:327 (`img_tab_name`)
pub fn tab_name(pipeline: *const ImagePipeline, buf: []u8, src: []const u8) []const u8 {
    if (std.mem.startsWith(u8, src, "/")) {
        const base = std.fs.path.basenameWindows(src);
        const kept = markdown.clip_utf8(base, buf.len);
        @memcpy(buf[0..kept.len], kept);
        return buf[0..kept.len];
    }
    if (pipeline.image_name(buf, src)) |named| return named.name;
    return "Image";
}

/// Resolve a cached texture or queue a deferred/async load (with backoff retry).
/// reference: src/gui/app_images.odin:335 (`img_get`)
pub fn get(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    src: []const u8,
    now_ms: u64,
) Allocator.Error!CacheEntry {
    if (pipeline.cache.getPtr(src)) |entry| {
        entry.used = pipeline.frame;
        if (entry.retry_at_ms != 0) {
            if (now_ms < entry.retry_at_ms) {
                pipeline.record_wake(entry.retry_at_ms);
            } else {
                entry.retry_at_ms = 0;
                entry.loading = true;
                try pipeline.enqueue_load(gpa, src);
            }
        }
        return entry.*;
    }
    const entry: CacheEntry = .{ .loading = true, .used = pipeline.frame };
    if (src.len > 0 and src.len <= SRC_BYTES_MAX) {
        const key = try gpa.dupe(u8, src);
        errdefer gpa.free(key);
        try pipeline.cache.put(gpa, key, entry);
        try pipeline.enqueue_load(gpa, src);
    }
    return entry;
}

fn enqueue_load(pipeline: *ImagePipeline, gpa: Allocator, src: []const u8) Allocator.Error!void {
    if (pipeline.load_queue.items.len >= LOAD_QUEUE_MAX) return;
    for (pipeline.load_queue.items) |queued| {
        if (std.mem.eql(u8, queued, src)) return;
    }
    const copy = try gpa.dupe(u8, src);
    errdefer gpa.free(copy);
    try pipeline.load_queue.append(gpa, copy);
}

pub fn take_load_request(pipeline: *ImagePipeline) ?[]u8 {
    if (pipeline.load_queue.items.len == 0) return null;
    return pipeline.load_queue.orderedRemove(0);
}

/// Record a completed decode/upload result into cache and dims (or schedule backoff retry).
/// reference: src/gui/app_img_load.odin:131 (`img_pump`)
pub fn complete_load(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    src: []const u8,
    result: LoadResult,
    now_ms: u64,
) Allocator.Error!void {
    var entry: CacheEntry = .{ .used = pipeline.frame };
    switch (result) {
        .ready => |ready| {
            entry.source = ready.source;
            entry.width = ready.width;
            entry.height = ready.height;
        },
        .failed => |fail| {
            entry.failure = fail.reason;
            if (fail.retryable) {
                if (pipeline.cache.get(src)) |old| entry.tries = old.tries;
                entry.tries += 1;
                if (entry.tries < RETRIES_MAX) {
                    entry.retry_at_ms = now_ms + retry_delay_ms(entry.tries);
                    pipeline.record_wake(entry.retry_at_ms);
                }
            }
        },
    }
    if (pipeline.cache.getPtr(src)) |slot| {
        slot.* = entry;
    } else if (src.len > 0 and src.len <= SRC_BYTES_MAX) {
        const key = try gpa.dupe(u8, src);
        errdefer gpa.free(key);
        try pipeline.cache.put(gpa, key, entry);
    }
    if (entry.retry_at_ms != 0) return;
    const next_dims: Dims = if (entry.source != null and entry.width > 0 and entry.height > 0)
        .{ .ready = .{ .width = entry.width, .height = entry.height } }
    else
        .unreadable;
    const existing = pipeline.dims.get(src);
    if (existing == null or !existing.?.eql(next_dims)) {
        if (existing == null and pipeline.dims.count() >= DIMS_KEEP_MAX) {
            pipeline.dims_trim(gpa);
        }
        if (pipeline.dims.getPtr(src)) |slot| {
            slot.* = next_dims;
        } else {
            const key = try gpa.dupe(u8, src);
            errdefer gpa.free(key);
            try pipeline.dims.put(gpa, key, next_dims);
        }
        pipeline.dims_gen += 1;
        pipeline.ver += 1;
    }
}

fn record_wake(pipeline: *ImagePipeline, at_ms: u64) void {
    if (at_ms == 0) return;
    if (pipeline.next_wake_ms == 0 or at_ms < pipeline.next_wake_ms) {
        pipeline.next_wake_ms = at_ms;
    }
}

/// Content-hashed source `"mem:<hex>"` for an in-memory image, keeping a bounded byte copy.
/// reference: src/gui/app_images.odin:360 (`img_mem_src`)
pub fn mem_src(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    data: []const u8,
    hash_slot: ?*u64,
    buf: *[24]u8,
) Allocator.Error![]const u8 {
    var digest = if (hash_slot) |slot| slot.* else 0;
    if (digest == 0) {
        digest = std.hash.Fnv1a_64.hash(data);
        if (hash_slot) |slot| slot.* = digest;
    }
    const src = std.mem.print(buf, "mem:{x}", .{digest}) catch unreachable;
    if (!pipeline.mem.contains(src)) {
        if (pipeline.mem.count() >= MEM_MAX) pipeline.mem_clear(gpa);
        const key = try gpa.dupe(u8, src);
        errdefer gpa.free(key);
        const copy = try gpa.dupe(u8, data);
        errdefer gpa.free(copy);
        try pipeline.mem.put(gpa, key, copy);
    }
    return src;
}

/// Release copied bytes for all `mem:` sources.
/// reference: src/gui/app_images.odin:374 (`img_mem_clear`)
pub fn mem_clear(pipeline: *ImagePipeline, gpa: Allocator) void {
    var it = pipeline.mem.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    pipeline.mem.clearRetainingCapacity();
}

/// Remove cached dimensions for sources no longer in the texture cache.
/// reference: src/gui/app_images.odin:386 (`img_dims_trim`)
pub fn dims_trim(pipeline: *ImagePipeline, gpa: Allocator) void {
    var stale: std.ArrayList([]const u8) = .empty;
    defer stale.deinit(gpa);
    var it = pipeline.dims.keyIterator();
    while (it.next()) |key| {
        if (!pipeline.cache.contains(key.*)) {
            stale.append(gpa, key.*) catch break;
        }
    }
    for (stale.items) |key| {
        if (pipeline.dims.fetchRemove(key)) |removed| {
            gpa.free(removed.key);
        }
    }
}

/// Look up known dimensions for `src` (null: not yet loaded).
/// reference: src/gui/app_images.odin:396 (`img_dims`)
pub fn dims_of(pipeline: *const ImagePipeline, src: []const u8) ?Dims {
    return pipeline.dims.get(src);
}

/// The result of `read_next`.
pub const Read = union(enum) {
    /// The bytes of `src`, both owned by the caller: it decodes them and calls `complete_load`.
    ready: Loaded,
    /// A local file `src` (owned by the caller): it reads the file with `read_file` off the UI
    /// thread, decodes it and calls `complete_load`.
    file: []u8,
    /// The load ended in the pipeline: the source cannot be read, or its message is not in a
    /// timeline yet and the pipeline asks for it again later.
    completed,

    pub const Loaded = struct { src: []u8, bytes: []u8 };
};

/// Take the next queued load and read its bytes: a `mem:` copy, or a sent image of a user
/// message in `timelines` ("entry:<id>#<n>"); a local file goes to the caller (`.file`). A
/// sent image whose message is not there yet is read again with backoff, as the message comes
/// after the send.
/// reference: src/gui/app_img_load.odin:131 (`img_pump`), src/gui/app_images.odin:401 (`img_read`)
pub fn read_next(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    timelines: []const *const Timeline,
    now_ms: u64,
) Allocator.Error!?Read {
    const src = pipeline.take_load_request() orelse return null;
    var taken = false;
    defer if (!taken) gpa.free(src);
    const sent = std.mem.startsWith(u8, src, "entry:") or std.mem.startsWith(u8, src, "ts:");
    if (!sent and std.mem.startsWith(u8, src, "/")) {
        taken = true;
        return .{ .file = src };
    }
    const found = if (sent) read_sent(gpa, src, timelines) else pipeline.read_memory(gpa, src);
    const maybe_bytes = found catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.Unreadable => {
            try pipeline.complete_load(gpa, src, .{ .failed = .{ .retryable = false } }, now_ms);
            return .completed;
        },
    };
    const bytes = maybe_bytes orelse {
        try pipeline.complete_load(gpa, src, .{ .failed = .{ .retryable = sent } }, now_ms);
        return .completed;
    };
    switch (Images.check_decode_caps(bytes)) {
        .exceeds_memory_cap => {
            gpa.free(bytes);
            try pipeline.complete_load(
                gpa,
                src,
                .{ .failed = .{ .retryable = false, .reason = .decoded_limit } },
                now_ms,
            );
            return .completed;
        },
        .ok, .unprobed => {},
    }
    taken = true;
    return .{ .ready = .{ .src = src, .bytes = bytes } };
}
/// The decoded bytes of sent image "entry:<id>#<n>" from the user row `<id>` of `timelines`;
/// null: no such row or image yet. A "ts:" source names no row: the timeline rows have ids.
fn read_sent(
    gpa: Allocator,
    src: []const u8,
    timelines: []const *const Timeline,
) ReadError!?[]u8 {
    const rest = if (std.mem.startsWith(u8, src, "entry:")) src["entry:".len..] else return null;
    const hash = std.mem.findScalarLast(u8, rest, '#') orelse return null;
    const ordinal = std.fmt.parseInt(u32, rest[hash + 1 ..], 10) catch return null;
    if (ordinal == 0) return null;
    const id = rest[0..hash];
    for (timelines) |timeline| {
        const index = timeline.find(id) orelse continue;
        const row = timeline.row(index);
        if (row.kind != .user_message) continue;
        const data = ymir_client.timeline.user_image(row.images, ordinal) orelse continue;
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(data) catch return error.Unreadable;
        if (size == 0) return error.Unreadable;
        if (size > FILE_BYTES_MAX) return error.TooLarge;
        const bytes = try gpa.alloc(u8, size);
        errdefer gpa.free(bytes);
        decoder.decode(bytes, data) catch return error.Unreadable;
        return bytes;
    }
    return null;
}

/// A copy of the bytes of the `mem:` source `src`; null: no such source.
fn read_memory(pipeline: *const ImagePipeline, gpa: Allocator, src: []const u8) ReadError!?[]u8 {
    if (!std.mem.startsWith(u8, src, "mem:")) return null;
    const bytes = pipeline.mem.get(src) orelse return null;
    return try gpa.dupe(u8, bytes);
}

/// Read the regular local file `src` up to `FILE_BYTES_MAX`. It touches no pipeline: a worker
/// thread calls it.
/// reference: src/gui/app_images.odin:401 (`img_read`)
pub fn read_file(io: std.Io, gpa: Allocator, src: []const u8) ReadError![]u8 {
    if (!std.mem.startsWith(u8, src, "/")) return error.Unreadable;
    if (src.len > SRC_BYTES_MAX) return error.Unreadable;
    if (std.mem.findScalar(u8, src, 0) != null) return error.Unreadable;
    const file = Images.open_regular_file(io, src) catch return error.Unreadable;
    defer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.size == 0) return error.Unreadable;
    if (stat.size > FILE_BYTES_MAX) return error.TooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(gpa, .limited(FILE_BYTES_MAX + 1)) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.Unreadable,
            error.StreamTooLong => error.TooLarge,
        };
    switch (Images.check_decode_caps(bytes)) {
        .exceeds_memory_cap => {
            gpa.free(bytes);
            return error.TooLarge;
        },
        .ok, .unprobed => return bytes,
    }
}

/// Compute bounded inline thumbnail dimensions or placeholder dimensions.
/// reference: src/gui/app_images.odin:518 (`img_thumb_size`)
pub fn thumb_size(
    pipeline: *const ImagePipeline,
    src: []const u8,
    max_width: f32,
    max_height: f32,
    scale: f32,
    small_line_h: f32,
) ThumbSize {
    assert(scale > 0);
    const known = pipeline.dims_of(src) orelse return .{
        .width = @min(max_width, @min(THUMB_WIDTH_MAX * scale, 320 * scale)),
        .height = max_height * scale,
        .known = false,
    };
    return switch (known) {
        .unreadable => .{
            .width = @min(max_width, 220 * scale),
            .height = small_line_h + 12 * scale,
            .known = true,
        },
        .ready => |dims| blk: {
            const w: f32 = @floatFromInt(dims.width);
            const h: f32 = @floatFromInt(dims.height);
            const k = @min(
                @min(max_width, THUMB_WIDTH_MAX * scale) / w,
                @min(max_height * scale / h, scale),
            );
            break :blk .{
                .width = @max(@round(w * k), 1),
                .height = @max(@round(h * k), 1),
                .known = true,
            };
        },
    };
}

/// Pack visible inline thumbnails into rows right-aligned under a prompt, wrapping at 80% of
/// `text_width`. Returns total height.
/// reference: src/gui/app_images.odin:530 (`img_row`)
pub fn draw_row(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    ctx: *titan.Context,
    scope: u64,
    srcs: []const []const u8,
    emit: bool,
    text_width: f32,
    max_height: f32,
) DrawError!f32 {
    const scale = ctx.metrics.line / 20;
    const gap = THUMB_GAP * scale;
    const max_w = @max(1, text_width * 0.8);
    const small_h = ctx.text_size(.small, " ").height;
    var total_h: f32 = 0;
    var i: usize = 0;
    while (i < srcs.len) {
        var j = i;
        var row_w: f32 = 0;
        while (j < srcs.len) : (j += 1) {
            const sz = pipeline.thumb_size(srcs[j], max_w, max_height, scale, small_h);
            const w = sz.width + 2 * thumb_border(ctx) + if (j > i) gap else 0;
            if (j > i and row_w + w > max_w) break;
            row_w += w;
        }
        var row: ?elements.Tree = null;
        if (emit) row = try elements.open(ctx).begin_and_close(ctx, div().key(i)
            .w(.{ .fixed = text_width }).justify_end().gap(.sm));
        var row_h: f32 = 0;
        for (i..j) |k| {
            const h = try pipeline.draw_thumb(
                gpa,
                ctx,
                scope,
                srcs[k],
                emit,
                max_w,
                true,
                max_height,
            );
            row_h = @max(row_h, h);
        }
        if (row) |open| open.end(ctx);
        total_h += row_h - gap;
        i = j;
    }
    return total_h;
}

/// Draw or measure one inline thumbnail, loading state, unreadable box, caption and Hide action.
/// reference: src/gui/app_images.odin:556 (`img_thumb`)
pub fn draw_thumb(
    pipeline: *ImagePipeline,
    gpa: Allocator,
    ctx: *titan.Context,
    scope: u64,
    src: []const u8,
    emit: bool,
    max_width: f32,
    right_aligned: bool,
    max_height: f32,
) DrawError!f32 {
    const scale = ctx.metrics.line / 20;
    const small_h = ctx.text_size(.small, " ").height;
    const sz = pipeline.thumb_size(src, max_width, max_height, scale, small_h);
    if (!sz.known) try pipeline.wait.put(gpa, scope, {});
    var name_buf: [256]u8 = undefined;
    const named = pipeline.image_name(&name_buf, src);
    const cap_h: f32 = if (named != null) small_h + 2 * scale else 0;
    // The border goes around the image, not over it: the native paint draws a filled box's
    // border under its children, so an image of the whole box hid it (one side showed where
    // the row pushed the image right by the border width).
    const border = thumb_border(ctx);
    const box_w = sz.width + 2 * border;
    const box_h = sz.height + 2 * border;
    const total_h = box_h + 2 * THUMB_GAP * scale + cap_h;
    if (!emit) return total_h;

    const entry = try pipeline.get(gpa, src, ctx.now_ms);
    const shown = !entry.loading and sz.known and entry.source != null;
    const key_hash = std.hash.Wyhash.hash(scope, src);
    var tree = elements.open(ctx);
    defer tree.close();
    const col_w = if (named != null) @max(box_w, 220 * scale) else box_w;
    const column_look = div().key(key_hash).flex_col().tag("img_thumb").w(.{ .fixed = col_w });
    var column = try tree.begin(ctx, if (right_aligned) column_look.items_end() else column_look);
    defer column.end(ctx);

    try Gap.put_h(ctx, @src(), THUMB_GAP * scale);

    // reference: a0301b53d:src/gui/app_images.odin:567-590 (hover thumbnail or hide button
    // reveals the top-right × overlay; unreadable images keep it visible; "Hide from chat"
    // tooltip opens above the top-right button so it does not overlap the thumbnail).
    const frame_id = try ctx.make_id(@src(), .{ .number = key_hash ^ 1 });
    const hide_id = try ctx.make_id(@src(), .{ .number = key_hash ^ 2 });
    const hide_hit = try titan.element.interact(ctx, @src(), hide_id, .{ .tab = null });
    const frame_hot = if (ctx.target_of(frame_id)) |target| ctx.hovered(target) else false;
    const hot = frame_hot or hide_hit.hovered;
    const show_hide = !entry.loading and sz.known and (hot or entry.source == null);

    var frame = try column.begin(ctx, div().with_id(frame_id).tag("img_thumb_box")
        .w(.{ .fixed = box_w }).h(.{ .fixed = box_h }).bg(.code)
        // A shown image is square: a rounded outline would leave its corners outside.
        .rounded(if (shown) .none else .card).border_1()
        .border_color(if (shown and hot) .border_focus else .border)
        .justify_center().items_center());
    if (entry.loading or !sz.known) {
        _ = try titan.label(ctx, @src(), "Loading image", .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    } else if (entry.source) |img_id| {
        _ = try titan.image(ctx, @src(), .{
            .width = sz.width,
            .height = sz.height,
            .source = img_id,
            .source_size = .{
                .width = @floatFromInt(entry.width),
                .height = @floatFromInt(entry.height),
            },
            .fit = .contain,
            .alt = "Can't open this image",
        });
    } else {
        _ = try titan.label(ctx, @src(), entry.failure_label(), .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    if (show_hide) {
        const xs = 20 * scale;
        const hide_x = box_w - xs - 4 * scale;
        const hide_y = if (shown) 4 * scale else (box_h - xs) / 2;
        const base = div().with_id(hide_id).tag("img_hide").semantic(.button)
            .accessible_label("Hide from chat").attached().left(hide_x).top(hide_y).layer(.page)
            .w(.{ .fixed = xs }).h(.{ .fixed = xs }).rounded(.round)
            .justify_center().items_center();
        const styled = if (shown)
            base.bg(.background).fill_alpha_max(if (hide_hit.hovered) 200 else 140)
        else
            base.bg(if (hide_hit.hovered) .hover else .none);
        const icon_color: titan.command.ColorToken = if (hide_hit.hovered or shown)
            .strong
        else
            .muted;
        try frame.lower(ctx, styled.child(elements.text(titan.command.Icon.close.glyph())
            .icon(.close).icon_size(.small).text_color(icon_color).whitespace_nowrap()));
        try titan.Tooltip.new(hide_id).text("Hide from chat").side(.above).show(ctx);
        if (hide_hit.fired()) {
            _ = try pipeline.toggle(gpa, false, scope, src);
            ctx.refresh(@src());
        }
    }
    frame.end(ctx);

    try pipeline.draw_caption(
        ctx,
        src,
        scope_item(scope),
        @max(box_w, 220 * scale),
        right_aligned,
    );
    return total_h;
}

/// The width of the thumbnail border on each side of the image.
fn thumb_border(ctx: *const titan.Context) f32 {
    return @floatFromInt(ctx.metrics.border(.thin));
}

/// Draw an image caption and link to its original message.
/// reference: src/gui/app_images.odin:596 (`img_caption`)
pub fn draw_caption(
    pipeline: *ImagePipeline,
    ctx: *titan.Context,
    src: []const u8,
    item: u32,
    width: f32,
    right_aligned: bool,
) titan.context.Error!void {
    var name_buf: [256]u8 = undefined;
    const named = pipeline.image_name(&name_buf, src) orelse return;
    const elsewhere = named.item != item;
    const id = try ctx.make_id(@src(), .{ .number = std.hash.Wyhash.hash(item, src) });
    const hit = try titan.element.interact(ctx, @src(), id, .{
        .tab = null,
        .disabled = !elsewhere,
    });
    const look = div().with_id(id).tag("img_caption").semantic(if (elsewhere) .button else .none)
        .w(.{ .fixed = width })
        .child(elements.text(named.name).text_role(.small)
        .text_color(if (elsewhere and hit.hovered) .text else .faint_text).whitespace_nowrap());
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, if (right_aligned) look.justify_end() else look);
    const tip = if (elsewhere)
        "Go to the message where it first appears"
    else
        "First appears in this message";
    try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
    if (elsewhere and hit.fired()) {
        pipeline.goto_item(named.item);
        ctx.refresh(@src());
    }
}

/// Compute the initial Fit zoom for `draw_image_view` (at most `2 * scale` for small images).
/// reference: src/gui/app_images.odin:625
pub fn fit_zoom(
    view_width: f32,
    view_height: f32,
    img_width: f32,
    img_height: f32,
    scale: f32,
) f32 {
    assert(img_width > 0 and img_height > 0 and scale > 0);
    const pad = 16 * scale;
    const avail_w = @max(view_width - 2 * pad, 1);
    const avail_h = @max(view_height - 2 * pad, 1);
    return @min(@min(avail_w / img_width, avail_h / img_height), 2 * scale);
}

/// Clamp a preview zoom value into `[min_zoom, ZOOM_MAX * scale]`, recovering cleanly from
/// non-finite values.
pub fn clamp_zoom(zoom: f32, fit: f32, scale: f32) f32 {
    assert(scale > 0);
    const min_zoom = @max(@min(fit, 1) * ZOOM_MIN_RATIO, ZOOM_MIN_ABS);
    const max_zoom = @max(ZOOM_MAX * scale, min_zoom);
    if (!std.math.isFinite(zoom)) return std.math.clamp(fit, min_zoom, max_zoom);
    return std.math.clamp(zoom, min_zoom, max_zoom);
}

/// Apply a multiplicative zoom `factor` around the pointer while keeping the image point under
/// the pointer fixed and clamping to `[min_zoom, max_zoom]`.
pub fn zoom_by_factor(
    current: ViewTransform,
    mouse_x: f32,
    mouse_y: f32,
    center_x: f32,
    center_y: f32,
    factor: f32,
    fit: f32,
    scale: f32,
) ViewTransform {
    assert(current.zoom > 0 and scale > 0);
    if (!std.math.isFinite(factor) or factor <= 0) return current;
    const img_x = current.at_x + (mouse_x - center_x) / current.zoom;
    const img_y = current.at_y + (mouse_y - center_y) / current.zoom;
    const next_zoom = clamp_zoom(current.zoom * factor, fit, scale);
    return .{
        .zoom = next_zoom,
        .at_x = img_x - (mouse_x - center_x) / next_zoom,
        .at_y = img_y - (mouse_y - center_y) / next_zoom,
    };
}

/// Apply wheel zoom around the pointer while keeping the image point under the pointer fixed.
/// reference: src/gui/app_images.odin:640-644
pub fn zoom_around_pointer(
    current: ViewTransform,
    mouse_x: f32,
    mouse_y: f32,
    center_x: f32,
    center_y: f32,
    wheel_y: f32,
    fit: f32,
    scale: f32,
) ViewTransform {
    assert(current.zoom > 0 and scale > 0);
    const factor = std.math.pow(f32, 1.0025, wheel_y / scale);
    return zoom_by_factor(current, mouse_x, mouse_y, center_x, center_y, factor, fit, scale);
}

/// Handle trackpad pinch-to-zoom and Cmd/Ctrl + wheel zoom inside the image preview viewport.
pub fn take_preview_zoom(
    pipeline: *ImagePipeline,
    ctx: *titan.Context,
    box: titan.metrics.Rect,
    img_w: f32,
    img_h: f32,
    fit: f32,
    scale: f32,
) ZoomInput {
    assert(img_w > 0 and img_h > 0 and scale > 0);
    var handled_kind: ZoomInput = .none;
    const center_x = box.x + box.width / 2;
    const center_y = box.y + box.height / 2;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .pinch => |pinch| {
                if (!box.contains(pinch.position)) continue;
                const cur_zoom = if (pipeline.zoom > 0) pipeline.zoom else fit;
                const cur_x = if (pipeline.zoom > 0) pipeline.at_x else img_w / 2;
                const cur_y = if (pipeline.zoom > 0) pipeline.at_y else img_h / 2;
                const next = zoom_by_factor(
                    .{ .zoom = cur_zoom, .at_x = cur_x, .at_y = cur_y },
                    pinch.position.x,
                    pinch.position.y,
                    center_x,
                    center_y,
                    pinch.scale,
                    fit,
                    scale,
                );
                pipeline.zoom = next.zoom;
                pipeline.at_x = next.at_x;
                pipeline.at_y = next.at_y;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                handled_kind = .pinch;
            },
            .wheel => |wheel| {
                if (!wheel.mods.ctrl and !wheel.mods.super) continue;
                if (!box.contains(wheel.position)) continue;
                const cur_zoom = if (pipeline.zoom > 0) pipeline.zoom else fit;
                const cur_x = if (pipeline.zoom > 0) pipeline.at_x else img_w / 2;
                const cur_y = if (pipeline.zoom > 0) pipeline.at_y else img_h / 2;
                const wheel_factor = std.math.pow(f32, 1.0025, -wheel.delta.y * 40);
                const next = zoom_by_factor(
                    .{ .zoom = cur_zoom, .at_x = cur_x, .at_y = cur_y },
                    wheel.position.x,
                    wheel.position.y,
                    center_x,
                    center_y,
                    wheel_factor,
                    fit,
                    scale,
                );
                pipeline.zoom = next.zoom;
                pipeline.at_x = next.at_x;
                pipeline.at_y = next.at_y;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                handled_kind = .modifier_wheel;
            },
            else => {},
        }
    }
    return handled_kind;
}

/// Compute clipped destination box and normalized UV coordinates for a zoomed/panned image.
pub fn viewport_placement(
    view_width: f32,
    view_height: f32,
    img_width: f32,
    img_height: f32,
    zoom: f32,
    at_x: f32,
    at_y: f32,
) ?titan.images.Placement {
    if (view_width <= 0 or view_height <= 0 or img_width <= 0 or img_height <= 0 or zoom <= 0) {
        return null;
    }
    const dst_x = @round(view_width / 2 - at_x * zoom);
    const dst_y = @round(view_height / 2 - at_y * zoom);
    const dst_w = img_width * zoom;
    const dst_h = img_height * zoom;
    const clip_x0 = @max(dst_x, 0);
    const clip_y0 = @max(dst_y, 0);
    const clip_x1 = @min(dst_x + dst_w, view_width);
    const clip_y1 = @min(dst_y + dst_h, view_height);
    if (clip_x1 <= clip_x0 or clip_y1 <= clip_y0) return null;
    return .{
        .box = .{
            .x = clip_x0,
            .y = clip_y0,
            .width = clip_x1 - clip_x0,
            .height = clip_y1 - clip_y0,
        },
        .uv = .{
            .x = (clip_x0 - dst_x) / dst_w,
            .y = (clip_y0 - dst_y) / dst_h,
            .width = (clip_x1 - clip_x0) / dst_w,
            .height = (clip_y1 - clip_y0) / dst_h,
        },
    };
}
