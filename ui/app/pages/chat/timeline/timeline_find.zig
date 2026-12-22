const std = @import("std");
const titan = @import("titan");
const timeline = @import("ymir_client").timeline;
const search = @import("timeline_find_index.zig");
const markdown = titan.markdown;
const Pane = @import("../../../app.zig").Pane;
const PathCache = @import("../../../state/PathCache.zig");
test {
    _ = @import("timeline_find_test.zig");
}
const View = @import("timeline_view.zig").View;
const elements = titan.elements;
const div = elements.div;
const Context = titan.Context;
const Bookmark = titan.scroll.ScrollBookmark;
const Error = titan.context.Error;

/// Borrow one row's matches during drawing. All positions refer to the original row body,
/// including when a match crosses a wrap or Markdown divides it into styled runs.
pub const Marks = struct {
    hits: []const search.Hit = &.{},
    current: ?u32 = null,
    body: []const u8 = "",
    /// A quoted range pulsing from an ask ref or related jump (`app_ask_refs.odin:74`).
    pulse: ?search.Hit = null,
    /// The part of the pointer selection in this row, as row body bytes.
    /// reference: src/gui/app_select.odin:145,219-227 (a band under the selected text)
    selected: ?Span = null,

    pub const Span = struct { start: u32, end: u32 };

    fn before_row(row: u32, hit: search.Hit) bool {
        return hit.row.get().? < row;
    }

    pub fn of(find: *const Find, item: timeline.RowView) Marks {
        if (!find.shown or find.index.count == 0) return .{};
        const hits = find.index.hits[0..find.index.count];
        const first = std.sort.partitionPoint(search.Hit, hits, item.index, before_row);
        const last = std.sort.partitionPoint(search.Hit, hits, item.index + 1, before_row);
        const current = @backingInt(find.index.current);
        return .{
            .body = item.body,
            .hits = hits[first..last],
            .current = if (current >= first and current < last) @intCast(current - first) else null,
        };
    }

    /// Bring a match beyond the normal clip of an unwrapped output line into the lane.
    /// The row offset and the syntax colors still refer to the complete output.
    pub fn output_start(marks: Marks, ctx: *Context, part: []const u8, width: f32) u32 {
        const i = marks.current orelse return 0;
        const hit = marks.hits[i];
        const base = part.ptr - marks.body.ptr;
        if (hit.start < base or hit.end > base + part.len) return 0;
        const end = hit.end - base;
        const max = @import("timeline_view.zig").LINE_BYTES_MAX;
        if (end <= max and ctx.text_advance(.mono, part[0..end]) <= width) return 0;
        return @intCast(hit.start - base);
    }

    fn before_text(offset: usize, hit: search.Hit) bool {
        return hit.end <= offset;
    }

    pub fn label(
        marks: Marks,
        ctx: *Context,
        src: std.lang.SourceLocation,
        bytes: []const u8,
        options: titan.element.LabelOptions,
    ) Error!void {
        _ = try marks.label_id(ctx, src, bytes, options);
    }

    /// The label's box, or the enclosing row when marks divide it into pieces.
    pub fn label_id(
        marks: Marks,
        ctx: *Context,
        src: std.lang.SourceLocation,
        bytes: []const u8,
        options: titan.element.LabelOptions,
    ) Error!titan.Id {
        var pulse_buf: [1]search.Hit = undefined;
        var hits = marks.hits;
        var current = marks.current;
        if (hits.len == 0) {
            if (marks.pulse) |hit| {
                pulse_buf[0] = hit;
                hits = &pulse_buf;
                current = 0;
            }
        }
        // Only text inside the row body has body positions.
        const body_start = @intFromPtr(marks.body.ptr);
        const inside = bytes.len > 0 and marks.body.len > 0 and
            @intFromPtr(bytes.ptr) >= body_start and
            @intFromPtr(bytes.ptr) + bytes.len <= body_start + marks.body.len;
        if (!inside or (hits.len == 0 and marks.selected == null)) {
            return titan.label(ctx, src, bytes, options);
        }
        const base = bytes.ptr - marks.body.ptr;
        // The selected bytes of this run, local to `bytes` (empty when none).
        var select_lo: usize = 0;
        var select_hi: usize = 0;
        if (marks.selected) |span| {
            if (span.start < base + bytes.len and span.end > base) {
                select_lo = @max(span.start, base) - base;
                select_hi = @min(span.end, base + bytes.len) - base;
            }
        }
        const first = std.sort.partitionPoint(search.Hit, hits, base, before_text);
        const hit_here = first < hits.len and hits[first].start < base + bytes.len;
        if (!hit_here and select_lo >= select_hi) {
            return titan.label(ctx, src, bytes, options);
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
            const mark = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(i)
                .tag(if (marks.hits.len == 0 and marks.pulse != null) "ask_pulse" else "")
                .bg(if (active) .text_selection else .selection));
            _ = try titan.label(ctx, @src(), bytes[lo..hi], style);
            mark.end(ctx);
            at = hi;
        }
        if (at < bytes.len) {
            try selected_label(ctx, bytes, at, bytes.len, select_lo, select_hi, options);
        }
        return id;
    }

    /// Draws `bytes[from..to]` as at most three runs: before, inside and after the selection
    /// `[select_lo, select_hi)`. The selected run has the text selection fill under it.
    fn selected_label(
        ctx: *Context,
        bytes: []const u8,
        from: usize,
        to: usize,
        select_lo: usize,
        select_hi: usize,
        options: titan.element.LabelOptions,
    ) Error!void {
        std.debug.assert(from < to);
        const cut_lo = std.math.clamp(select_lo, from, to);
        const cut_hi = std.math.clamp(select_hi, cut_lo, to);
        var style = options;
        if (from < cut_lo) {
            style.key = .{ .number = from };
            _ = try titan.label(ctx, @src(), bytes[from..cut_lo], style);
        }
        if (cut_lo < cut_hi) {
            const run = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(cut_lo)
                .bg(.text_selection));
            defer run.end(ctx);
            style.key = .{ .number = cut_lo };
            _ = try titan.label(ctx, @src(), bytes[cut_lo..cut_hi], style);
        }
        if (cut_hi < to) {
            style.key = .{ .number = cut_hi };
            _ = try titan.label(ctx, @src(), bytes[cut_hi..to], style);
        }
    }
};

pub const Find = struct {
    shown: bool = false,
    closing: bool = false,
    query: [search.QUERY_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    index: search.Index = .{},
    distance: i32 = 0,
    go: bool = false,
    /// Enter confirmed a match: Escape closes at the match instead of restoring `saved_scroll`.
    /// reference: src/gui/app_find.odin:326-343
    committed: bool = false,
    saved_focus: titan.Id = .none,
    saved_pane: Pane = .composer,
    saved_scroll: ?Bookmark = null,
    saved_list: titan.Id = .none,
    saved_shift: u32 = 0,
    saved_fraction: f32 = 0,
    target_row: timeline.RowIndex = .none,
    opened_row: timeline.RowIndex = .none,
    opened_group: timeline.RowIndex = .none,

    pub fn keys(view: *View, ctx: *Context, pane: *Pane) Error!bool {
        const find = &view.find;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.code == .codepoint and key.codepoint == 'f' and key.mods.is_command()) {
                ctx.handle(event, @src());
                if (!find.shown and key.action == .press) {
                    var bookmark: ?Bookmark = null;
                    if (view.last_list != .none) bookmark = try Bookmark.save(ctx, view.last_list);
                    find.* = .{
                        .shown = true,
                        .saved_focus = ctx.focus,
                        .saved_pane = pane.*,
                        .saved_list = view.last_list,
                        .saved_shift = view.shift,
                        .saved_fraction = view.shift_remainder,
                        .saved_scroll = bookmark,
                    };
                    pane.* = .timeline;
                }
                continue;
            }
            if (!find.shown) continue;
            switch (key.code) {
                .escape => if (key.mods.is_none()) {
                    find.closing = true;
                } else continue,
                .up, .down => if (key.mods.is_none()) {
                    find.distance += if (key.code == .up) @as(i32, -1) else 1;
                } else continue,
                .enter => if (key.mods.is_none()) {
                    find.distance += 1;
                    find.committed = true;
                } else if (key.mods.eql(.{ .shift = true })) {
                    find.distance -= 1;
                    find.committed = true;
                } else continue,
                else => continue,
            }
            ctx.handle(event, @src());
        }
        return find.shown;
    }

    fn refold(find: *Find, view: *View) void {
        if (find.opened_row.get()) |row| view.set_open(row, false);
        if (find.opened_group.get()) |group| {
            view.groups_open.unset(group);
            view.starts_valid = @min(view.starts_valid, group);
        }
        find.opened_row = .none;
        find.opened_group = .none;
    }

    pub fn close(view: *View, ctx: *Context) Error!void {
        const find = &view.find;
        if (!find.committed) {
            find.refold(view);
            if (find.saved_scroll) |bookmark| try bookmark.restore(ctx, find.saved_list);
            view.shift = find.saved_shift;
            view.shift_remainder = find.saved_fraction;
        } else {
            view.away = true;
        }
        ctx.focus = find.saved_focus;
        find.shown = false;
        find.closing = false;
        find.committed = false;
        ctx.refresh(@src());
    }

    pub fn bar(
        view: *View,
        model: *const timeline.Timeline,
        ctx: *Context,
        paths: ?*const PathCache,
    ) Error!void {
        const find = &view.find;
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("timeline_find").w(.grow).h(.{ .fixed = ctx.metrics.line }).items_center()
            .gap(.sm).bg(.raised)
            .child(elements.text("Find").text_color(.muted).whitespace_nowrap()));
        defer row.end(ctx);
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &find.query, .len = find.len };
        const edited = try titan.TextField.new(.none).value(&buffer)
            .tag("find_query")
            .placeholder("Find in conversation")
            .placeholder_focused(true)
            .embedded(true)
            .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
            .height(.grow)
            .focus(true)
            .show(ctx, @src());
        find.len = buffer.len;
        if (edited.changed) find.index.revision = null;
        const changed = find.index.sync(model, buffer.text(), paths);
        if (edited.changed) find.index.current = first_match(view, model);
        const empty = find.index.count == 0;
        if (try titan.Button.wide(ctx, @src(), "↑", .{
            .tag = "find_previous",
            .disabled = empty,
        })) {
            find.distance -= 1;
        }
        if (try titan.Button.wide(ctx, @src(), "↓", .{ .tag = "find_next", .disabled = empty })) {
            find.distance += 1;
        }
        find.go = find.go or edited.changed or changed or find.distance != 0;
        find.index.step(find.distance);
        find.distance = 0;
        var bytes: [32]u8 = undefined; // Two u32 counts and their separators.
        const count = std.mem.print(&bytes, "{d}/{d}{s}", .{
            @backingInt(find.index.current) + 1,
            find.index.count,
            if (find.index.capped) "+" else "",
        }) catch unreachable;
        const label = if (find.len == 0) "" else if (empty) "No results" else count;
        {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, elements.text(label).at(@src()).tag("find_count")
                .whitespace_nowrap());
        }
        if (try titan.Button.wide(ctx, @src(), "×", .{ .tag = "find_close" })) find.closing = true;
    }

    /// A new query starts near the current reading position, not at the start of history.
    fn first_match(view: *const View, model: *const timeline.Timeline) search.HitIndex {
        const top = if (view.line_starts.items.len > 0 and view.last_first < view.line_count())
            view.line_at(view.last_first).row
        else
            0;
        const index = &view.find.index;
        var fallback: ?search.HitIndex = null;
        for (index.hits[0..index.count], 0..) |hit, offset| {
            const row = hit.row.get().?;
            if (row < top) continue;
            const found: search.HitIndex = @fromBackingInt(@as(u32, @intCast(offset)));
            if (fallback == null) fallback = found;
            if (row >= view.rows.items.len) continue;
            if (view.rows.items[row].group.get()) |head| {
                if (!view.groups_open.isSet(head)) continue;
            }
            switch (model.row(row).kind) {
                .tool_call, .command => if (!view.open.isSet(row)) continue,
                else => {},
            }
            return found;
        }
        return fallback orelse .first;
    }

    pub fn unfold(find: *Find, view: *View, model: *const timeline.Timeline) void {
        if (!find.go) return;
        const hit = find.index.selected();
        const target = if (hit) |h| h.row else timeline.RowIndex.none;
        if (find.target_row != target) find.refold(view);
        find.target_row = target;
        const row = target.get() orelse {
            find.go = false;
            return;
        };
        switch (model.row(row).kind) {
            .command, .tool_call => if (!view.open.isSet(row)) {
                view.set_open(row, true);
                find.opened_row = .of(row);
            },
            else => {},
        }
    }

    /// Resolve the source span after wrapping. A new group may only be known after layout.
    pub fn reveal(find: *Find, view: *View, ctx: *Context, model: *const timeline.Timeline) ?u32 {
        const hit = find.index.selected() orelse return null;
        const row = hit.row.get().?;
        if (view.rows.items[row].group.get()) |head| {
            if (!view.groups_open.isSet(head)) {
                if (find.go) {
                    view.groups_open.set(head);
                    view.starts_valid = @min(view.starts_valid, head);
                    find.opened_group = .of(head);
                    ctx.refresh(@src());
                }
                return null;
            }
        }
        const item = model.row(row);
        const header: u32 = @intFromBool(view.rows.items[row].group.get() == row);
        for (view.row_lines(row), 0..) |line, i| {
            const bytes = switch (line.kind) {
                .user,
                .text,
                .quote,
                .code,
                .list,
                .heading,
                .output,
                .table_head,
                .table_body,
                => item.body[line.start..][0..line.len],
                else => continue,
            };
            const part = switch (line.kind) {
                .heading => markdown.heading_of(bytes).?.content,
                .list => markdown.list_item_of(bytes).?.content,
                else => bytes,
            };
            const base = part.ptr - item.body.ptr;
            const start = base + line.piece_start;
            const end = base + (if (line.piece_end > 0) line.piece_end else part.len);
            if (start < hit.end and end > hit.start) {
                find.go = false;
                const at = view.line_starts.items[row] +| header +| @as(u32, @intCast(i));
                return if (at < view.line_count()) at else null;
            }
        }
        // A hit in the hidden start of a tall output: the whole output shows. The reference
        // scrolls the output's box to the hit (src/gui/app_tools.odin:733-738).
        if (find.go and !view.output_full.isSet(row)) {
            for (view.row_lines(row)) |line| {
                if (line.kind != .output_bar or line.len == 0) continue;
                view.output_full.set(row);
                view.check_from = @min(view.check_from, row);
                ctx.refresh(@src());
                break;
            }
        }
        return null;
    }
};
