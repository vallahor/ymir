//! The open session's pending inputs. Wire ids survive reordering. An action keeps a
//! local key, not an index into a list that another client can change.
const std = @import("std");
const wire = @import("ymir_client").wire;
const ymui = @import("ymui");
const Images = @import("Images.zig");
const Allocator = std.mem.Allocator;
const Piece = ymui.text_wrap.Piece;
pub const ROWS_MAX: u32 = 64;
const GROUP_LIMIT = 3;
pub const Key = enum(u32) { none = 0, _ };
pub const Source = enum { local, remote };
pub const Action = struct {
    source: Source,
    key: Key,
    kind: enum { remove, send, back, edit, cancel_edit },
};
pub const Editor = union(enum) { none, queue: Key, steer: Key };
const Span = struct { at: u32, len: u32 };

/// A steered message accepted by the host while carrying image chips, so pulling it
/// back or stopping the turn can restore the chips into the composer.
/// reference: src/gui/app_attach.odin:135 (`steer_accepted`)
pub const Steered = struct {
    wire_text: Span,
    raw_text: Span,
    attachments: Images.AttachmentList = .empty,
};
pub const Error = Allocator.Error ||
    error{ InvalidQueue, QueueTooLarge, QueueSessionsFull, CheckDelivery };

/// When a mutation reply is lost the host may already have applied it. Keep the known
/// text outside the runnable list until the user checks the session. Never retry on timeout.
const Hold = struct {
    kind: enum { none, send, draft_send, cancel, clear, gap } = .none,
    bytes: std.ArrayList(u8) = .empty,
    request: [32]u8 = undefined,
    continuing: bool = false,

    pub fn begin(h: *Hold, io: std.Io, gpa: Allocator, bytes: usize) Error!void {
        if (h.kind != .none) return error.CheckDelivery;
        try h.bytes.ensureTotalCapacity(gpa, bytes);
        h.bytes.clearRetainingCapacity();
        h.continuing = false;
        var random: [16]u8 = undefined;
        io.random(&random);
        h.request = std.fmt.bytesToHex(random, .lower);
    }
};

pub const Queue = struct {
    hold: Hold = .{},
    keys: [ROWS_MAX]Key = undefined,
    ids: [ROWS_MAX]Span = undefined,
    texts: [ROWS_MAX]Span = undefined,
    modes: [ROWS_MAX]wire.TurnMode = undefined,
    image_counts: [ROWS_MAX]u8 = undefined,
    expanded: [ROWS_MAX]bool = undefined,
    ranges: [ROWS_MAX]Span = undefined,
    bytes: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    recovered: std.ArrayList(u8) = .empty,
    steered: [ROWS_MAX]Steered = undefined,
    steered_count: u32 = 0,
    steered_bytes: std.ArrayList(u8) = .empty,
    awaiting_steer: bool = false,
    continuation: bool = false,
    count: u32 = 0,
    pulled: u32 = 0,
    needs_snapshot: bool = false,
    next: u32 = 1,
    due: bool = false,
    floor_seq: i64 = 0,
    all: bool = false,
    width: f32 = -1,
    line: f32 = 0,

    pub fn deinit(q: *Queue, gpa: Allocator) void {
        q.steered_clear();
        q.steered_bytes.deinit(gpa);
        q.hold.bytes.deinit(gpa);
        q.bytes.deinit(gpa);
        q.pieces.deinit(gpa);
        q.recovered.deinit(gpa);
    }

    /// Record an accepted steer's image attachments so withdrawal can restore its chips.
    /// reference: src/gui/app_attach.odin:135 (`steer_accepted`)
    pub fn steer_accepted(
        q: *Queue,
        gpa: Allocator,
        wire_text: []const u8,
        raw_text: []const u8,
        attachments: Images.AttachmentList,
    ) Allocator.Error!void {
        if (attachments.count == 0) return;
        if (q.steered_count >= ROWS_MAX) q.drop_steered(0);
        const need = wire_text.len + raw_text.len;
        try q.steered_bytes.ensureUnusedCapacity(gpa, need);
        const w_at: u32 = @intCast(q.steered_bytes.items.len);
        q.steered_bytes.appendSliceAssumeCapacity(wire_text);
        const r_at: u32 = @intCast(q.steered_bytes.items.len);
        q.steered_bytes.appendSliceAssumeCapacity(raw_text);
        q.steered[q.steered_count] = .{
            .wire_text = .{ .at = w_at, .len = @intCast(wire_text.len) },
            .raw_text = .{ .at = r_at, .len = @intCast(raw_text.len) },
            .attachments = attachments,
        };
        q.steered_count += 1;
    }

    /// Drop every retained steered-attachment entry.
    /// reference: src/gui/app_attach.odin:125 (`steered_clear`)
    pub fn steered_clear(q: *Queue) void {
        q.steered_count = 0;
        q.steered_bytes.clearRetainingCapacity();
    }

    /// Move unsent steering messages to the front of `q` in order, restoring each tracked
    /// steer's image chips into the inserted row.
    /// reference: src/gui/app_attach.odin:111 (`steering_to_rows`)
    pub fn steering_to_rows(
        q: *Queue,
        gpa: Allocator,
        images: *const Images,
        steering: []const []const u8,
    ) Error!void {
        for (steering) |wire_text| {
            const restored = try q.take_steered_raw(gpa, wire_text, images);
            defer if (restored) |r| gpa.free(r);
            const body = restored orelse wire_text;
            try q.reserve_prompt(gpa, body);
            _ = q.push_pulled(body);
        }
    }

    /// Length of the raw chip text for a steered wire entry, if tracked.
    pub fn steered_raw_len(q: *const Queue, wire_text: []const u8) ?usize {
        for (0..q.steered_count) |i| {
            const idx: u32 = @intCast(i);
            if (std.mem.eql(u8, q.steered_wire(idx), wire_text)) {
                return q.steered[idx].raw_text.len;
            }
        }
        return null;
    }

    /// Pop the tracked steered entry matching `wire_text` and rewrite `[Image #k]` markers
    /// back into atomic chip tokens allocated from `arena`.
    pub fn take_steered_raw(
        q: *Queue,
        arena: Allocator,
        wire_text: []const u8,
        images: *const Images,
    ) Allocator.Error!?[]const u8 {
        for (0..q.steered_count) |i| {
            const idx: u32 = @intCast(i);
            if (!std.mem.eql(u8, q.steered_wire(idx), wire_text)) continue;
            const entry = q.steered[idx];
            const restored = try images.restore_markers(arena, wire_text, &entry.attachments);
            q.drop_steered(idx);
            return restored;
        }
        return null;
    }

    /// Replace matching steered wire entries inside blank-line-joined `text_in` with restored
    /// image chips, dropping the matched steered records.
    /// reference: src/gui/app_attach.odin:142 (`restore_steered`)
    pub fn restore_steered(
        q: *Queue,
        gpa: Allocator,
        images: *const Images,
        text_in: []const u8,
    ) Allocator.Error![]u8 {
        var current = try gpa.dupe(u8, text_in);
        errdefer gpa.free(current);
        var idx: u32 = 0;
        while (idx < q.steered_count) {
            const w = q.steered_wire(idx);
            if (!Images.has_entry(current, w)) {
                idx += 1;
                continue;
            }
            const entry = q.steered[idx];
            const restored_entry = try images.restore_markers(gpa, w, &entry.attachments);
            defer gpa.free(restored_entry);
            const next = try Images.replace_entry(gpa, current, w, restored_entry);
            gpa.free(current);
            current = @constCast(next);
            q.drop_steered(idx);
        }
        return current;
    }

    fn steered_wire(q: *const Queue, i: u32) []const u8 {
        const s = q.steered[i].wire_text;
        return q.steered_bytes.items[s.at..][0..s.len];
    }

    fn drop_steered(q: *Queue, i: u32) void {
        const removed = q.steered[i];
        const start = removed.wire_text.at;
        const len = removed.wire_text.len + removed.raw_text.len;
        const tail = q.steered_bytes.items[start + len ..];
        @memmove(q.steered_bytes.items[start..][0..tail.len], tail);
        q.steered_bytes.items.len -= len;
        for (i + 1..q.steered_count) |j| {
            q.steered[j - 1] = q.steered[j];
            q.steered[j - 1].wire_text.at -= len;
            q.steered[j - 1].raw_text.at -= len;
        }
        q.steered_count -= 1;
    }

    pub fn reset(q: *Queue) void {
        q.count = 0;
        q.pulled = 0;
        q.all = false;
        q.width = -1;
        q.floor_seq = 0;
        q.due = false;
        q.awaiting_steer = false;
        q.bytes.clearRetainingCapacity();
        q.pieces.clearRetainingCapacity();
    }

    pub fn delivered(q: *Queue, item: []const u8) void {
        for (0..q.count) |i| {
            const at: u32 = @intCast(i);
            if (std.mem.eql(u8, q.id(at), item)) {
                q.remove(at, .remote);
                return;
            }
        }
    }

    pub fn find(q: *const Queue, key: Key) ?u32 {
        for (q.keys[0..q.count], 0..) |other, i| if (other == key) return @intCast(i);
        return null;
    }

    pub fn id(q: *const Queue, i: u32) []const u8 {
        const s = q.ids[i];
        return q.bytes.items[s.at..][0..s.len];
    }

    pub fn text(q: *const Queue, i: u32) []const u8 {
        const s = q.texts[i];
        return q.bytes.items[s.at..][0..s.len];
    }

    pub fn load(q: *Queue, gpa: Allocator, rows: []const wire.QueueEntry) Error!void {
        if (rows.len > ROWS_MAX) return error.QueueTooLarge;
        var keys: [ROWS_MAX]Key = undefined;
        var expanded: [ROWS_MAX]bool = @splat(false);
        var total: usize = 0;
        var next = q.next;
        for (rows, 0..) |row, i| {
            if (row.id.len == 0) return error.InvalidQueue;
            for (rows[0..i]) |prior| {
                if (std.mem.eql(u8, row.id, prior.id)) return error.InvalidQueue;
            }
            total += row.id.len + row.text.len;
            if (total > wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
            for (0..q.count) |j| {
                if (!std.mem.eql(u8, q.id(@intCast(j)), row.id)) continue;
                keys[i] = q.keys[j];
                expanded[i] = q.expanded[j];
                break;
            } else {
                if (next == std.math.maxInt(u32)) return error.QueueTooLarge;
                keys[i] = @fromBackingInt(@intCast(next));
                next += 1;
            }
        }
        try q.bytes.ensureTotalCapacity(gpa, total);
        errdefer comptime unreachable;
        q.bytes.clearRetainingCapacity();
        for (rows, 0..) |row, i| {
            q.ids[i] = q.append(row.id);
            q.texts[i] = q.append(row.text);
            q.modes[i] = row.mode;
            q.image_counts[i] = row.image_count;
        }
        q.count = @intCast(rows.len);
        q.next = next;
        q.keys = keys;
        q.expanded = expanded;
        q.width = -1;
        if (q.count <= GROUP_LIMIT) q.all = false;
    }

    fn append(q: *Queue, bytes: []const u8) Span {
        const at: u32 = @intCast(q.bytes.items.len);
        q.bytes.appendSliceAssumeCapacity(bytes);
        return .{ .at = at, .len = @intCast(bytes.len) };
    }

    pub fn reserve_prompt(q: *Queue, gpa: Allocator, body: []const u8) Error!void {
        if (q.count == ROWS_MAX or q.next == std.math.maxInt(u32)) return error.QueueTooLarge;
        if (q.bytes.items.len + body.len > wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
        try q.bytes.ensureUnusedCapacity(gpa, body.len);
    }

    pub fn push(q: *Queue, body: []const u8) Key {
        const i = q.count;
        const key: Key = @fromBackingInt(q.next);
        q.next += 1;
        q.keys[i] = key;
        q.ids[i] = .{ .at = 0, .len = 0 };
        q.texts[i] = q.append(body);
        q.modes[i] = .queue;
        q.image_counts[i] = 0;
        q.expanded[i] = false;
        q.count += 1;
        q.width = -1;
        return key;
    }

    /// Insert after prior withdrawals and before ordinary follow-ups. Move the byte suffix
    /// and row metadata together, so edits and removals can still use the same spans.
    pub fn push_pulled(q: *Queue, body: []const u8) Key {
        const at = q.pulled;
        const key = q.push(body);
        const last = q.count - 1;
        const size: u32 = @intCast(body.len);
        const start = q.texts[at].at;
        const end = q.texts[last].at;
        @memmove(q.bytes.items[start + size ..], q.bytes.items[start..end]);
        @memcpy(q.bytes.items[start..][0..size], body);
        for (q.texts[at..last]) |*span| span.at += size;
        inline for (.{ "keys", "ids", "texts", "modes", "expanded", "image_counts" }) |field| {
            const items = @field(q, field)[at..q.count];
            const inserted = items[items.len - 1];
            @memmove(items[1..], items[0 .. items.len - 1]);
            items[0] = inserted;
        }
        q.texts[at].at = start;
        q.pulled += 1;
        return key;
    }

    /// Local prompt bytes follow row order. Reserve before moving the suffix of the store.
    pub fn replace(q: *Queue, gpa: Allocator, i: u32, body: []const u8) Error!void {
        const old = q.texts[i];
        const n = q.bytes.items.len - old.len + body.len;
        if (n > wire.MESSAGE_BYTES_MAX) return error.QueueTooLarge;
        try q.bytes.ensureTotalCapacity(gpa, n);
        const bytes = q.bytes.allocatedSlice();
        const tail = q.bytes.items[old.at + old.len ..];
        @memmove(bytes[old.at + body.len ..][0..tail.len], tail);
        @memcpy(bytes[old.at..][0..body.len], body);
        q.bytes.items.len = n;
        q.texts[i].len = @intCast(body.len);
        for (q.texts[i + 1 .. q.count]) |*s| s.at = s.at - old.len + @as(u32, @intCast(body.len));
        q.width = -1;
    }

    pub fn remove(q: *Queue, i: u32, source: Source) void {
        if (source == .local) {
            if (i < q.pulled) q.pulled -= 1;
            const s = q.texts[i];
            const tail = q.bytes.items[s.at + s.len ..];
            @memmove(q.bytes.items[s.at..][0..tail.len], tail);
            q.bytes.items.len -= s.len;
            for (q.texts[i + 1 .. q.count]) |*later| later.at -= s.len;
        }
        inline for (.{ "keys", "ids", "texts", "modes", "expanded", "image_counts" }) |field| {
            const items = @field(q, field)[0..q.count];
            @memmove(items[i .. q.count - 1], items[i + 1 ..]);
        }
        q.count -= 1;
        q.width = -1;
    }

    fn shown(q: *const Queue) u32 {
        return if (q.count <= GROUP_LIMIT or q.all) q.count else GROUP_LIMIT - 1;
    }

    pub fn prepare(q: *Queue, gpa: Allocator, ctx: *ymui.Context, width: f32) Allocator.Error!u32 {
        if (q.count == 0) return 0;
        if (q.width != width or q.line != ctx.metrics.line) {
            q.width = -1;
            q.pieces.clearRetainingCapacity();
            for (0..q.count) |i| {
                const start: u32 = @intCast(q.pieces.items.len);
                const body = q.text(@intCast(i));
                var lines = std.mem.splitScalar(u8, body, '\n');
                while (lines.next()) |part| {
                    const before = q.pieces.items.len;
                    try ymui.text_wrap.wrap_plain(gpa, ctx.measure.?, part, width, &q.pieces);
                    const offset: u32 = @intCast(@intFromPtr(part.ptr) - @intFromPtr(body.ptr));
                    for (q.pieces.items[before..]) |*p| {
                        p.start += offset;
                        p.end += offset;
                    }
                }
                q.ranges[i] = .{ .at = start, .len = @intCast(q.pieces.items.len - start) };
            }
            q.width = width;
            q.line = ctx.metrics.line;
        }
        var lines: u32 = @intFromBool(q.count > GROUP_LIMIT);
        for (0..q.shown()) |i| lines += 1 + if (q.expanded[i]) q.ranges[i].len else @as(u32, 1);
        return lines;
    }

    /// A header and at least one text line separate successive gaps. Reserve room for the
    /// most gaps the line-based scroll window can show, even when a prompt is expanded.
    pub fn gap_room(q: *const Queue, budget: u16, gap: f32) f32 {
        if (budget < 2) return 0;
        const gaps: f32 = @floatFromInt(@min(q.shown() -| 1, budget / 2));
        return gaps * gap;
    }

    pub fn draw(
        q: *Queue,
        ctx: *ymui.Context,
        src: std.lang.SourceLocation,
        session: []const u8,
        source: Source,
        lines: u32,
        budget: u16,
        gap: f32,
        /// The row the composer edits: it shows that, not its actions.
        editing: Key,
        images: *const @import("Images.zig"),
        preview: *@import("ImagePreview.zig"),
    ) ymui.context.Error!?Action {
        if (budget == 0) return null;
        const window = try ymui.scroll.scroll_list_begin(ctx, src, lines, .{
            .tag = if (source == .local) "queue_list" else "pending_list",
            .key = .{ .text = session },
            .rows = budget,
            .row_height = ctx.metrics.line + q.gap_room(budget, gap) /
                @as(f32, @floatFromInt(budget)),
        });
        var action: ?Action = null;
        var cursor: u32 = 0;
        if (q.count > GROUP_LIMIT) {
            if (window.first == 0) {
                const title = if (q.all) "Show fewer queued messages" else "Show all messages";
                if (try control(ctx, @src(), title, "queue_group")) {
                    q.all = !q.all;
                    ctx.refresh(@src());
                }
            }
            cursor = 1;
        }
        for (0..q.shown()) |i| {
            if (cursor >= window.end) break;
            const key = q.keys[i];
            const range = q.ranges[i];
            const count = if (q.expanded[i]) range.len else 1;
            if (cursor >= window.first) {
                if (gap > 0 and i > 0 and cursor > window.first) {
                    _ = try ymui.row_begin(ctx, @src(), .{
                        .key = .{ .number = i },
                        .height = .{ .fixed = gap },
                    });
                    ymui.row_end(ctx);
                }
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = @backingInt(key) },
                    .height = .{ .fixed = ctx.metrics.line },
                    .width = .grow,
                    .gap = .sm,
                    .fill = .surface,
                    .clip_x = true,
                });
                const steer = q.modes[i] == .steer;
                _ = try ymui.label(ctx, @src(), if (steer) "Pending steer" else "Queued", .{
                    .role = .small,
                    .color = .accent,
                });
                const image_count = q.image_counts[i];
                if (image_count != 0) {
                    var label_buffer: [16]u8 = undefined;
                    const label = std.mem.print(&label_buffer, "{d} {s}", .{
                        image_count, if (image_count == 1) "image" else "images",
                    }) catch unreachable;
                    _ = try ymui.label(ctx, @src(), label, .{ .role = .small, .color = .accent });
                }
                const edited = key != .none and key == editing;
                if (edited) _ = try ymui.label(ctx, @src(), "Editing in the composer", .{
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
                if (!edited and try control(ctx, @src(), "Remove", "queue_remove"))
                    action = .{ .source = source, .key = key, .kind = .remove };
                if (edited) {
                    if (try control(ctx, @src(), "Cancel", "queue_cancel_edit"))
                        action = .{ .source = source, .key = key, .kind = .cancel_edit };
                } else if (steer) {
                    const tip = "Edit: takes it back from the agent; saving steers it again";
                    if (try icon_control(ctx, @src(), .pencil, tip, "steer_edit"))
                        action = .{ .source = source, .key = key, .kind = .edit };
                    const back_tip = "Takes it back from the agent: " ++
                        "it waits in the queue for the run to end";
                    if (try draw_control(ctx, @src(), .none, "Back to queue", .{
                        .tag = "steer_back",
                        .tip = back_tip,
                    })) action = .{ .source = source, .key = key, .kind = .back };
                } else if (source == .local) {
                    if (try icon_control(ctx, @src(), .pencil, "Edit", "queue_edit"))
                        action = .{ .source = source, .key = key, .kind = .edit };
                    if (try control(ctx, @src(), "Send now", "queue_send"))
                        action = .{ .source = source, .key = key, .kind = .send };
                }
                if (range.len > 1) {
                    const title = if (q.expanded[i]) "Show less" else "Show more";
                    if (try control(ctx, @src(), title, "queue_expand")) {
                        q.expanded[i] = !q.expanded[i];
                        ctx.refresh(@src());
                    }
                }
                ymui.row_end(ctx);
            }
            cursor += 1;
            const start = @min(count, window.first -| cursor);
            const end = @min(count, window.end -| cursor);
            for (start..end) |j| {
                const piece = q.pieces.items[range.at + j];
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = range.at + j },
                    .height = .{ .fixed = ctx.metrics.line },
                    .width = .grow,
                    .fill = .surface,
                });
                try preview.draw_queue(ctx, images, q.text(@intCast(i))[piece.start..piece.end]);
                ymui.row_end(ctx);
            }
            cursor += count;
        }
        ymui.scroll.scroll_list_end(ctx);
        return action;
    }
};

/// A session keeps its prompts when another session opens. Empty slots are reused, never
/// evicted while they hold unsent text.
pub const Sessions = struct {
    pub const Slot = struct {
        id: [64]u8,
        len: u32,
        queue: Queue,
        pending: Queue = .{},
        watching: bool = false,
        last_seq: i64 = 0,
        shell: [@import("app.zig").ITEM_ID_BYTES_MAX]u8 = undefined,
        shell_len: u32 = 0,

        pub fn session(slot: *const Slot) []const u8 {
            return slot.id[0..slot.len];
        }
    };
    // The active session always has recovery space in addition to the parked owners.
    const SESSIONS_MAX = 50 + 1;
    slots: std.ArrayList(Slot) = .empty,

    pub fn deinit(s: *Sessions, gpa: Allocator) void {
        for (s.slots.items) |*slot| {
            slot.pending.deinit(gpa);
            slot.queue.deinit(gpa);
        }
        s.slots.deinit(gpa);
    }

    pub fn slot_for(s: *Sessions, id: []const u8) ?*Slot {
        for (s.slots.items) |*slot| {
            if (std.mem.eql(u8, id, slot.id[0..slot.len])) return slot;
        }
        return null;
    }

    pub fn slot_for_const(s: *const Sessions, id: []const u8) ?*const Slot {
        for (s.slots.items) |*slot| {
            if (std.mem.eql(u8, id, slot.id[0..slot.len])) return slot;
        }
        return null;
    }

    pub fn find(s: *Sessions, id: []const u8) ?*Queue {
        const slot = s.slot_for(id) orelse return null;
        return &slot.queue;
    }

    pub fn get(s: *Sessions, gpa: Allocator, id: []const u8) Error!*Queue {
        return s.reserve(gpa, id, null);
    }

    pub fn reserve(
        s: *Sessions,
        gpa: Allocator,
        id: []const u8,
        protect: ?[]const u8,
    ) Error!*Queue {
        if (s.find(id)) |q| return q;
        const slot = for (s.slots.items) |*slot| {
            if (protect) |owner| if (std.mem.eql(u8, owner, slot.session())) continue;
            if (!slot.watching and !slot.queue.awaiting_steer and slot.pending.count == 0 and
                slot.queue.count == 0 and slot.queue.recovered.items.len == 0 and
                slot.queue.hold.kind == .none)
            {
                slot.queue.reset();
                slot.queue.needs_snapshot = false;
                slot.shell_len = 0;
                slot.last_seq = 0;
                break slot;
            }
        } else blk: {
            if (s.slots.items.len == SESSIONS_MAX) return error.QueueSessionsFull;
            const fresh = try s.slots.addOne(gpa);
            fresh.* = .{ .id = undefined, .len = 0, .queue = .{} };
            break :blk fresh;
        };
        std.debug.assert(id.len <= slot.id.len);
        slot.len = @intCast(id.len);
        @memcpy(slot.id[0..id.len], id);
        return &slot.queue;
    }
};

pub fn control(
    ctx: *ymui.Context,
    src: std.lang.SourceLocation,
    label: []const u8,
    tag: []const u8,
) ymui.context.Error!bool {
    return keyed_control(ctx, src, .none, label, tag);
}

/// An icon button with its name as a tooltip.
fn icon_control(
    ctx: *ymui.Context,
    src: std.lang.SourceLocation,
    icon: ymui.command.Icon,
    tip: []const u8,
    tag: []const u8,
) ymui.context.Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{});
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .accessible_label = tip,
        .width = .{ .fixed = ctx.metrics.line },
        .height = .{ .fixed = ctx.metrics.line },
        .align_x = .center,
        .align_y = .center,
        .fill = if (hit.hovered or hit.focused) .hover else .none,
    });
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    try ymui.tooltip(ctx, id, tip, .above);
    return hit.fired();
}

pub fn keyed_control(
    ctx: *ymui.Context,
    src: std.lang.SourceLocation,
    key: ymui.id.Key,
    label: []const u8,
    tag: []const u8,
) ymui.context.Error!bool {
    return draw_control(ctx, src, key, label, .{ .tag = tag });
}

fn draw_control(
    ctx: *ymui.Context,
    src: std.lang.SourceLocation,
    key: ymui.id.Key,
    label: []const u8,
    options: struct { tag: []const u8, tip: ?[]const u8 = null },
) ymui.context.Error!bool {
    const id = try ctx.make_id(src, key);
    const hit = try ymui.element.interact(ctx, src, id, .{});
    try ymui.element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .button,
        .height = .{ .fixed = ctx.metrics.line },
        .fill = if (hit.hovered or hit.focused) .hover else .none,
    });
    _ = try ymui.label(ctx, @src(), label, .{ .role = .small, .color = .muted, .wrap = .none });
    ymui.box_end(ctx);
    if (options.tip) |tip| try ymui.tooltip(ctx, id, tip, .above);
    return hit.fired();
}
